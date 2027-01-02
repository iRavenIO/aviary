package client

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime"
	"net/http"
	"slices"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/go/line"
)

// A ModelCaller makes the calls of a run to its model with the sign-in of this machine. The run and its gateway never see the
// sign-in. It believes them nothing: the host, the header, the methods and the paths come from the files of the app on this
// machine, and what does not fit them is not sent.
type ModelCaller struct {
	Way SignInWay
	// SignIn reads the sign-in. It is asked for each call, so that a renewed one is used.
	SignIn func(context.Context) (SignIn, error)
	// Told hears of each call when it is over. It may be nil.
	Told func(ModelCall)
	// Transport sends the calls. nil: that of Go.
	Transport http.RoundTripper

	wait time.Duration // for the tests
}

// SignIn is a sign-in of this machine. It is a secret: print it never.
type SignIn struct {
	Token string
	// Account goes beside the token, for a provider that wants it.
	Account string
}

// String and GoString keep the sign-in out of every text.
func (SignIn) String() string   { return "a sign-in" }
func (SignIn) GoString() string { return "a sign-in" }

// ModelCall is one call, for the person. Status is 0 when nothing was sent, and Why says the reason.
type ModelCall struct {
	Method, Path string
	Status       int
	Why          string
}

const (
	mostCallHead = 64 << 10
	mostCallBody = 32 << 20
	mostAccounts = 1 << 20
	// signInWait is how long a call waits for a person who signs in again.
	signInWait  = 5 * time.Minute
	signInPause = 5 * time.Second
)

// notForward are the fields that belong to one connection, and those that could carry another sign-in.
var notForward = []string{
	"Connection", "Keep-Alive", "Proxy-Connection", "Proxy-Authenticate", "Proxy-Authorization", "Te", "Trailer", "Transfer-Encoding",
	"Upgrade", "Expect", "Cookie", "Authorization", "X-Api-Key", "Content-Length", "X-Forwarded-For", "Forwarded",
}

// fromProvider are the fields of an answer that stay here.
var fromProvider = []string{"Connection", "Keep-Alive", "Proxy-Authenticate", "Trailer", "Transfer-Encoding", "Upgrade", "Set-Cookie", "Alt-Svc"}

var errCall = errors.New("the call is not one of this agent")

// Answer makes one call. It is an answer of LineAnswers, for the channel line.Model.
func (m *ModelCaller) Answer(ctx context.Context, r *line.Request) error {
	call := ModelCall{}
	err := m.answer(ctx, r, &call)
	if err != nil && call.Why == "" {
		call.Why = "the call broke off"
	}
	if m.Told != nil {
		m.Told(call)
	}
	return err
}

func (m *ModelCaller) answer(ctx context.Context, r io.ReadWriter, call *ModelCall) error {
	req, body, err := m.read(r)
	if req != nil {
		call.Method, call.Path = req.Method, req.URL.Path
	}
	if err != nil {
		call.Why = "refused: " + err.Error()
		return refuseCall(r, http.StatusForbidden, "The Mac of the person does not make this call.")
	}
	in, err := m.signIn(ctx)
	if err != nil {
		call.Why = err.Error()
		return refuseCall(r, http.StatusServiceUnavailable, "The Mac of the person has no sign-in now.")
	}
	got, err := m.send(ctx, req, body, in)
	if err == nil && got.StatusCode == http.StatusUnauthorized {
		// It was renewed while the call was on its way.
		if again, aerr := m.SignIn(ctx); aerr == nil && again != in {
			_ = got.Body.Close()
			got, err = m.send(ctx, req, body, again)
		}
	}
	if err != nil {
		call.Why = "the provider cannot be reached"
		return refuseCall(r, http.StatusBadGateway, "The Mac of the person cannot reach the provider.")
	}
	defer func() { _ = got.Body.Close() }()
	call.Status = got.StatusCode
	return giveAnswer(r, got)
}

// read takes a call and holds it against what the agent may ask for.
func (m *ModelCaller) read(r io.Reader) (*http.Request, []byte, error) {
	limited := &io.LimitedReader{R: r, N: mostCallHead}
	req, err := http.ReadRequest(bufio.NewReaderSize(limited, 4<<10))
	if err != nil {
		return nil, nil, errors.New("it is no call, or too long")
	}
	limited.N = mostCallBody + 1<<20 // the body is counted below; this is for the marks of its parts
	u := req.URL
	switch {
	case req.Host != m.Way.Host || u.Host != "" || u.Scheme != "":
		return req, nil, errors.New("another host")
	case req.ProtoMajor != 1 || req.Header.Get("Upgrade") != "" || req.ContentLength > mostCallBody:
		return req, nil, errCall
	case u.RawPath != "" || !slices.ContainsFunc(m.Way.Calls, func(c modelCalls) bool {
		return slices.Contains(c.Methods, req.Method) && slices.Contains(c.Paths, u.Path)
	}):
		return req, nil, errors.New("another path")
	case req.Header.Get(m.Way.Header) != "":
		return req, nil, errors.New("it has a sign-in already")
	}
	body, err := io.ReadAll(io.LimitReader(req.Body, mostCallBody+1))
	if err != nil || len(body) > mostCallBody {
		return req, nil, errors.New("its body is not whole, or too long")
	}
	return req, body, nil
}

// signIn reads the sign-in. When it has run out, the call waits for the person to renew it.
func (m *ModelCaller) signIn(ctx context.Context) (SignIn, error) {
	told := false
	for end := time.Now().Add(signInWait); ; {
		in, err := m.SignIn(ctx)
		if !errors.Is(err, ErrSignInOver) || time.Now().After(end) {
			return in, err
		}
		if !told && m.Told != nil {
			m.Told(ModelCall{Why: err.Error() + "; the call waits"})
		}
		told = true
		select {
		case <-ctx.Done():
			return SignIn{}, ctx.Err()
		case <-time.After(m.pause()):
		}
	}
}

func (m *ModelCaller) pause() time.Duration {
	if m.wait > 0 {
		return m.wait
	}
	return signInPause
}

func (m *ModelCaller) send(ctx context.Context, from *http.Request, body []byte, in SignIn) (*http.Response, error) {
	to, err := http.NewRequestWithContext(ctx, from.Method, "https://"+m.Way.Host+from.URL.RequestURI(), bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	to.Header = from.Header.Clone()
	for _, name := range notForward {
		to.Header.Del(name)
	}
	to.Header.Set(m.Way.Header, strings.Replace(m.Way.Format, "{secret}", in.Token, 1))
	if in.Account != "" && m.Way.AccountHeader != "" {
		to.Header.Set(m.Way.AccountHeader, in.Account)
	}
	if _, has := to.Header["User-Agent"]; !has {
		to.Header["User-Agent"] = nil // not the name of this program
	}
	transport := m.Transport
	if transport == nil {
		transport = modelTransport
	}
	box := from.Header.Get(m.Way.AccountHeader)
	ask := from.Method == http.MethodGet && in.Account != "" && accountID.MatchString(box)
	if ask {
		to.Header.Set("Accept-Encoding", "identity")
	}
	got, err := transport.RoundTrip(to) // it follows no redirect
	if err != nil || !ask {
		return got, err
	}
	return got, nameAccount(got, in.Account, box)
}

// nameAccount puts the account that the box knows in the place of the real one in an answer that lists the accounts. The agent looks
// for its own there, and makes no call when it is missing.
func nameAccount(got *http.Response, is, box string) error {
	if kind, _, _ := mime.ParseMediaType(got.Header.Get("Content-Type")); kind != "application/json" || got.Header.Get("Content-Encoding") != "" {
		return nil
	}
	rest := got.Body
	start, err := io.ReadAll(io.LimitReader(rest, mostAccounts+1))
	if err != nil {
		return errors.Join(err, rest.Close())
	}
	if len(start) <= mostAccounts {
		start = bytes.ReplaceAll(start, []byte(`"`+is+`"`), []byte(`"`+box+`"`))
	}
	got.Body = struct {
		io.Reader
		io.Closer
	}{io.MultiReader(bytes.NewReader(start), rest), rest}
	return nil
}

// modelTransport asks for nothing of its own: what the agent did not say about a compressed answer is not said here.
var modelTransport = func() http.RoundTripper {
	t := http.DefaultTransport.(*http.Transport).Clone()
	t.DisableCompression = true
	t.ResponseHeaderTimeout = 10 * time.Minute
	return t
}()

// giveAnswer sends the answer on as it comes, each part at once.
func giveAnswer(to io.Writer, got *http.Response) error {
	for _, name := range fromProvider {
		got.Header.Del(name)
	}
	got.Header.Del("Content-Length")
	var head bytes.Buffer
	_, _ = fmt.Fprintf(&head, "HTTP/1.1 %03d %s\r\n", got.StatusCode, http.StatusText(got.StatusCode))
	_ = got.Header.Write(&head)
	if got.StatusCode == http.StatusNoContent || got.StatusCode == http.StatusNotModified {
		head.WriteString("\r\n")
		_, err := to.Write(head.Bytes())
		return err
	}
	head.WriteString("Transfer-Encoding: chunked\r\n\r\n")
	if _, err := to.Write(head.Bytes()); err != nil {
		return err
	}
	buf, part := make([]byte, 32<<10), make([]byte, 0, 33<<10)
	for {
		n, err := got.Body.Read(buf)
		if n > 0 {
			part = append(fmt.Appendf(part[:0], "%x\r\n", n), buf[:n]...)
			if _, err := to.Write(append(part, '\r', '\n')); err != nil {
				return err
			}
		}
		if errors.Is(err, io.EOF) {
			_, err = io.WriteString(to, "0\r\n\r\n")
			return err
		}
		if err != nil {
			return err // without the end mark, so that nobody takes the answer for whole
		}
	}
}

// refuseCall answers in the place of the provider, in the form of an error that the agents of both providers show.
func refuseCall(to io.Writer, status int, why string) error {
	body, _ := json.Marshal(map[string]any{"type": "error", "error": map[string]string{"type": "aviary_mac", "message": why}})
	_, err := fmt.Fprintf(to, "HTTP/1.1 %d %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s", status, http.StatusText(status), len(body), body)
	return err
}
