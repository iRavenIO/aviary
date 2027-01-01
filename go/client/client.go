package client

import (
	"bufio"
	"bytes"
	"cmp"
	"context"
	"crypto/rand"
	"crypto/sha512"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/record"
)

const (
	mostJSON   = 8 << 20
	mostExport = 1 << 30
	mostPart   = 2 << 30 // what a run gives back at most
	// partBytes is one part of an upload. A place takes at least this much at once.
	partBytes = 8 << 20
	tries     = 5
)

// Client speaks to one place.
type Client struct {
	// caller is the name under which the place knows this client, from the file of the place.
	caller string
	base   string
	http   *http.Client
	token  func() (string, error)
	core   *Core
	// pause is the wait before the second try. The next ones wait longer. For tests.
	pause time.Duration
	// cluster is there for a place that is a cluster: there this client writes its runs itself.
	cluster *cluster
}

func (c *Client) request(ctx context.Context, method, path string, query url.Values, body []byte, kind string) (*http.Request, error) {
	address := c.base + path
	if len(query) > 0 {
		address += "?" + query.Encode()
	}
	var from io.Reader
	if body != nil {
		from = bytes.NewReader(body)
	}
	r, err := http.NewRequestWithContext(ctx, method, address, from)
	if err != nil {
		return nil, err
	}
	if body != nil {
		r.Header.Set("Content-Type", kind)
	}
	if c.token != nil {
		token, err := c.token()
		if err != nil {
			return nil, err
		}
		r.Header.Set("Authorization", "Bearer "+token)
	}
	return r, nil
}

// send gives an answer of success, whose body the caller closes, or an error.
func (c *Client) send(r *http.Request, want int) (*http.Response, error) {
	w, err := c.http.Do(r)
	if err != nil {
		return nil, err
	}
	if w.StatusCode == want {
		if want != http.StatusSwitchingProtocols {
			w.Body = newLively(w.Body)
		}
		return w, nil
	}
	defer func() { _ = w.Body.Close() }()
	var form struct {
		Error Error `json:"error"`
	}
	text, _ := io.ReadAll(io.LimitReader(w.Body, 64<<10))
	if json.Unmarshal(text, &form) != nil || form.Error.Code == "" {
		form.Error = Error{Code: "no_answer", Message: "This is not the run API: " + w.Status}
	}
	form.Error.Status = w.StatusCode
	return nil, &form.Error
}

func (c *Client) json(r *http.Request, want int, into any) (json.RawMessage, error) {
	w, err := c.send(r, want)
	if err != nil {
		return nil, err
	}
	defer func() { _ = w.Body.Close() }()
	text, err := io.ReadAll(io.LimitReader(w.Body, mostJSON+1))
	if err != nil {
		return nil, err
	}
	if len(text) > mostJSON {
		return nil, errors.New("the answer of the place is too long")
	}
	if err := json.Unmarshal(text, into); err != nil {
		return nil, errors.New("the answer of the place cannot be read")
	}
	return text, nil
}

// passing is true for a trouble that may be over at the next try: no answer, or an answer that says so. A certificate
// that is not good stays so.
func passing(err error) bool {
	var said *Error
	if errors.As(err, &said) {
		return said.Status == http.StatusTooManyRequests && said.Code == "rate_limited" || said.Status >= 500 || said.later
	}
	var cert *tls.CertificateVerificationError
	var asked *url.Error
	var line net.Error
	switch {
	case errors.As(err, &cert), errors.Is(err, session.ErrProof), errors.Is(err, context.Canceled), errors.Is(err, context.DeadlineExceeded):
		return false
	}
	return errors.As(err, &asked) || errors.As(err, &line) || errors.Is(err, io.ErrUnexpectedEOF)
}

// again calls until it succeeds, the trouble is one that stays, or there were enough tries.
func (c *Client) again(ctx context.Context, call func() error) error {
	wait := c.pause
	if wait == 0 {
		wait = time.Second
	}
	for i := 1; ; i++ {
		err := call()
		if !passing(err) || i == tries || ctx.Err() != nil {
			return err
		}
		select {
		case <-ctx.Done():
			return err
		case <-time.After(wait):
		}
		wait *= 2
	}
}

// beginFor is the longest that a run is prepared.
const beginFor = 10 * time.Minute

// supply is again for what a run waits for. A cluster shows a run as waiting a little before its keeper takes anything, because
// the machine is not ready yet. The keeper then says that the run is preparing, and the client asks once more.
func (c *Client) supply(ctx context.Context, call func() error) error {
	late := time.Now().Add(beginFor)
	for {
		err := c.again(ctx, call)
		var said *Error
		var is struct {
			State string `json:"state"`
		}
		if !errors.As(err, &said) || said.Code != "wrong_state" || json.Unmarshal(said.Details, &is) != nil || is.State != "preparing" || time.Now().After(late) {
			return err
		}
		select {
		case <-ctx.Done():
			return err
		case <-time.After(cmp.Or(c.pause, time.Second)):
		}
	}
}

var keyForm = regexp.MustCompile(`^[A-Za-z0-9_-]{16,128}$`)

// Create creates a run. key is the idempotency key: with the same one a second call finds the first run. Empty is
// a new one by chance, and then only the tries of this call find each other.
func (c *Client) Create(ctx context.Context, request Request, key string) (Run, error) {
	if key == "" {
		key = "aviary-run-" + rand.Text()
	}
	if !keyForm.MatchString(key) {
		return Run{}, errors.New("an idempotency key has 16 to 128 letters, digits, - and _")
	}
	sealed := len(toSeal(request.Secrets)) > 0
	if sealed && c.core == nil {
		return Run{}, errors.New("a run with a secret needs a place with a fingerprint: without it nobody can tell whose key the secret is sealed to")
	}
	if sealed && c.caller == "" && c.cluster == nil {
		return Run{}, errors.New("a run with a secret needs created_by in the file of the place, the name under which you create runs: without it nobody can tell whose run it is")
	}
	body, err := json.Marshal(request)
	if err != nil {
		return Run{}, err
	}
	if c.cluster != nil {
		return c.createOnCluster(ctx, key, body)
	}
	var run Run
	err = c.again(ctx, func() error {
		r, err := c.request(ctx, http.MethodPost, "/runs", nil, body, "application/json")
		if err != nil {
			return err
		}
		r.Header.Set("Idempotency-Key", key)
		run = Run{}
		run.Raw, err = c.json(r, http.StatusCreated, &run)
		return err
	})
	if err == nil && !record.IsRunID(run.ID) {
		err = errors.New("the place gave no id of a run")
	}
	run.asked = Digest(body)
	return run, err
}

var errRun = errors.New("this is not the id of a run: run_ and 26 letters and digits")

// Get reads a run.
func (c *Client) Get(ctx context.Context, id string) (Run, error) {
	if !record.IsRunID(id) {
		return Run{}, errRun
	}
	var run Run
	err := c.again(ctx, func() error {
		r, err := c.request(ctx, http.MethodGet, "/runs/"+id, nil, nil, "")
		if err != nil {
			return err
		}
		run = Run{}
		run.Raw, err = c.json(r, http.StatusOK, &run)
		return err
	})
	if err == nil && run.ID != id {
		err = errors.New("the place answered about another run")
	}
	return run, err
}

// Stop ends a run.
func (c *Client) Stop(ctx context.Context, id string) (Run, error) {
	if !record.IsRunID(id) {
		return Run{}, errRun
	}
	if c.cluster != nil {
		if run, done, err := c.withdraw(ctx, id); done {
			return run, err
		}
	}
	var run Run
	err := c.again(ctx, func() error {
		r, err := c.request(ctx, http.MethodPost, "/runs/"+id+"/stop", nil, nil, "")
		if err != nil {
			return err
		}
		run = Run{}
		run.Raw, err = c.json(r, http.StatusOK, &run)
		return err
	})
	return run, err
}

// Input is something to send: a file of this machine, or a text in memory.
type Input struct {
	Content io.ReaderAt
	Bytes   int64
}

type inputStatus struct {
	State    string `json:"state"`
	Received int64  `json:"received_bytes"`
}

// SendInput sends files, prompt or environment. After a break it asks how much arrived and goes on there.
func (c *Client) SendInput(ctx context.Context, id, name string, input Input) error {
	if !record.IsRunID(id) {
		return errRun
	}
	path := "/runs/" + id + "/inputs/" + url.PathEscape(name)
	part := make([]byte, min(partBytes, input.Bytes))
	status := func(r *http.Request, err error) (now inputStatus, _ error) {
		if err == nil {
			_, err = c.json(r, http.StatusOK, &now)
		}
		return now, err
	}
	for rounds := int64(0); ; rounds++ {
		// Each round moves on by a part or ends. A place that takes less has fewer rounds than this.
		if rounds > 100_000 {
			return errors.New("the place takes the bytes in too small parts")
		}
		var now inputStatus
		var at int64
		err := c.supply(ctx, func() (err error) {
			if now, err = status(c.request(ctx, http.MethodGet, path, nil, nil, "")); err != nil || now.State == "complete" {
				return err
			}
			if at = now.Received; at < 0 || at >= input.Bytes {
				return errors.New("the place counts other bytes than this client")
			}
			n, err := input.Content.ReadAt(part[:min(int64(len(part)), input.Bytes-at)], at)
			if n == 0 {
				return fmt.Errorf("cannot read what to send: %v", err)
			}
			now, err = status(c.request(ctx, http.MethodPut, path, url.Values{"position": {strconv.FormatInt(at, 10)}}, part[:n], "application/octet-stream"))
			return err
		})
		switch {
		case err != nil:
			return err
		case now.State == "complete":
			return nil
		case now.Received <= at:
			return errors.New("the place does not take the bytes")
		}
	}
}

// SendSecrets seals each value to a run that Create gave, and sends it. It checks first that the core of the place
// signed the key, for this run, for the very request that this client sent, and for the name under which it sent it:
// the id alone could be that of a run of somebody else. values has the name of each secret of the request that has no
// source; a secret with a source is on the cluster, and nothing is sent for it.
func (c *Client) SendSecrets(ctx context.Context, run Run, secrets []Secret, values map[string][]byte) error {
	id := run.ID
	if !record.IsRunID(id) {
		return errRun
	}
	if secrets = toSeal(secrets); len(secrets) == 0 {
		return nil
	}
	var key signedKey
	err := c.supply(ctx, func() error {
		r, err := c.request(ctx, http.MethodGet, "/runs/"+id+"/sealing-key", nil, nil, "")
		if err != nil {
			return err
		}
		key = signedKey{}
		_, err = c.json(r, http.StatusOK, &key)
		return err
	})
	if err != nil {
		return err
	}
	if c.caller == "" && c.cluster != nil {
		// A later call with a new client: the cluster says who this is.
		if c.caller, err = c.cluster.front.Who(ctx); err != nil {
			return err
		}
	}
	public, err := key.open(c.core, id, run.asked, c.caller, time.Now())
	if err != nil {
		return err
	}
	for _, s := range secrets {
		text, err := seal(public, id, s, values[s.Name])
		if err != nil {
			return fmt.Errorf("the secret %s: %w", s.Name, err)
		}
		body, err := json.Marshal(text)
		if err != nil {
			return err
		}
		err = c.supply(ctx, func() error {
			r, err := c.request(ctx, http.MethodPut, "/runs/"+id+"/secrets/"+url.PathEscape(s.Name), nil, body, "application/json")
			if err != nil {
				return err
			}
			_, err = c.json(r, http.StatusOK, &struct{}{})
			return err
		})
		if err != nil {
			return fmt.Errorf("the secret %s: %w", s.Name, err)
		}
	}
	return nil
}

// toSeal gives the secrets whose values this client sends.
func toSeal(secrets []Secret) (out []Secret) {
	for _, s := range secrets {
		if s.Source == nil {
			out = append(out, s)
		}
	}
	return out
}

// States calls saw with each state of the run, the present one first, until it returns true or the run has ended. It
// gives the last state.
func (c *Client) States(ctx context.Context, id string, saw func(state string) bool) (string, error) {
	if !record.IsRunID(id) {
		return "", errRun
	}
	last, after := "", int64(0)
	for {
		done := false
		err := c.again(ctx, func() error {
			before, began := after, time.Now()
			r, err := c.request(ctx, http.MethodGet, "/runs/"+id+"/events/follow", url.Values{"after": {strconv.FormatInt(after, 10)}}, nil, "")
			if err != nil {
				return err
			}
			r.Header.Set("Accept", "text/event-stream")
			w, err := c.send(r, http.StatusOK)
			if err != nil {
				return err
			}
			defer func() { _ = w.Body.Close() }()
			err = events(w.Body, func(kind, number, data string) error {
				switch kind {
				case "record":
					if n, err := strconv.ParseInt(number, 10, 64); err == nil && n > after {
						after = n
					}
				case "state":
					var e struct {
						State string `json:"state"`
					}
					if err := json.Unmarshal([]byte(data), &e); err != nil {
						return errStream
					}
					if e.State != last {
						last = e.State
						done = saw(last)
					}
				case "end":
					done = true
				}
				if done || ended(last) {
					done = true
					return io.EOF
				}
				return nil
			})
			if done || after > before || time.Since(began) > time.Minute {
				return nil // something came, so the tries begin again
			}
			if errors.Is(err, errStream) {
				return err
			}
			return io.ErrUnexpectedEOF
		})
		if err != nil || done {
			return last, err
		}
	}
}

// lively is the body of an answer that breaks off when nothing comes for some time. A connection that died says nothing.
type lively struct {
	io.ReadCloser
	timer *time.Timer
}

// mostQuiet is longer than any silence of a good place: its events have a line every 15 seconds, and a terminal without
// a byte gets a ping after 60.
const mostQuiet = 2 * time.Minute

func newLively(from io.ReadCloser) *lively {
	return &lively{from, time.AfterFunc(mostQuiet, func() { _ = from.Close() })}
}

func (l *lively) Read(p []byte) (int, error) {
	n, err := l.ReadCloser.Read(p)
	if !l.timer.Reset(mostQuiet) && err != nil && !errors.Is(err, io.EOF) {
		err = io.ErrUnexpectedEOF
	}
	return n, err
}

func (l *lively) Close() error {
	l.timer.Stop()
	return l.ReadCloser.Close()
}

var errStream = errors.New("the events of the run cannot be read")

// events reads server-sent events of the one form that streams.md allows. take ends it with io.EOF.
func events(from io.Reader, take func(kind, id, data string) error) error {
	in := bufio.NewReaderSize(from, 256<<10)
	var kind, id, data string
	for {
		line, err := in.ReadSlice('\n')
		if err != nil {
			if errors.Is(err, bufio.ErrBufferFull) {
				return errStream
			}
			return err
		}
		text := strings.TrimSuffix(string(line), "\n")
		name, value, _ := strings.Cut(text, ": ")
		switch {
		case text == "":
			if kind != "" {
				if err := take(kind, id, data); errors.Is(err, io.EOF) {
					return nil
				} else if err != nil {
					return err
				}
			}
			kind, id, data = "", "", ""
		case name == "event":
			kind = value
		case name == "id":
			id = value
		case name == "data":
			data = value
		}
	}
}

// Result reads what came out of a run.
func (c *Client) Result(ctx context.Context, id string) (Result, error) {
	if !record.IsRunID(id) {
		return Result{}, errRun
	}
	var out Result
	err := c.again(ctx, func() error {
		r, err := c.request(ctx, http.MethodGet, "/runs/"+id+"/result", nil, nil, "")
		if err != nil {
			return err
		}
		out = Result{}
		out.Raw, err = c.json(r, http.StatusOK, &out)
		return err
	})
	if err == nil && out.RunID != id {
		err = errors.New("the place answered about another run")
	}
	return out, err
}

var partNames = map[string]bool{"patch": true, "changes": true, "outputs": true}

// FetchPart writes one part of a result to a new file. A file is only there when it has the size and the digest that
// the result names. Nothing is unpacked or applied.
func (c *Client) FetchPart(ctx context.Context, id string, part Part, to string) error {
	if !record.IsRunID(id) {
		return errRun
	}
	if !partNames[part.Part] || part.Bytes < 0 {
		return errors.New("the place names a part of a result that this client does not know")
	}
	if part.Bytes > mostPart {
		return errors.New("the part of the result is larger than this client takes")
	}
	return newFile(to, func(f *os.File) error {
		sum, at := sha512.New384(), int64(0)
		for at < part.Bytes {
			before := at
			err := c.again(ctx, func() error {
				r, err := c.request(ctx, http.MethodGet, "/runs/"+id+"/result/"+part.Part, url.Values{"position": {strconv.FormatInt(at, 10)}}, nil, "")
				if err != nil {
					return err
				}
				w, err := c.send(r, http.StatusOK)
				if err != nil {
					return err
				}
				defer func() { _ = w.Body.Close() }()
				n, err := io.Copy(io.MultiWriter(f, sum), io.LimitReader(w.Body, part.Bytes-at+1))
				at += n
				if n > 0 {
					return nil // the rest in the next round, from where it broke
				}
				return err // without one the place has no more, and the size is wrong
			})
			if err != nil {
				return err
			}
			if at == before {
				break
			}
		}
		if at != part.Bytes || "sha384:"+hex.EncodeToString(sum.Sum(nil)) != part.Digest {
			return fmt.Errorf("the part %s does not have the size and the digest that the result names", part.Part)
		}
		return nil
	})
}

// newFile makes a file that was not there, for its owner alone. When fill fails, nothing is left of it.
func newFile(path string, fill func(*os.File) error) error {
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	if err := errors.Join(fill(f), f.Close()); err != nil {
		return errors.Join(err, os.Remove(path))
	}
	return nil
}

// NewFile writes data to a file that was not there, for its owner alone.
func NewFile(path string, data []byte) error {
	return newFile(path, func(f *os.File) error {
		_, err := f.Write(data)
		return err
	})
}

// Measure gives the size and the digest of an ordinary file.
func Measure(f *os.File) (int64, string, error) {
	info, err := f.Stat()
	if err != nil {
		return 0, "", err
	}
	if !info.Mode().IsRegular() || info.Size() == 0 {
		return 0, "", errors.New("the archive is empty, or it is no ordinary file")
	}
	sum := sha512.New384()
	n, err := io.Copy(sum, io.NewSectionReader(f, 0, info.Size()))
	return n, "sha384:" + hex.EncodeToString(sum.Sum(nil)), err
}

// Export takes the log of a run as one file, in memory.
func (c *Client) Export(ctx context.Context, id string, force bool) ([]byte, error) {
	var out bytes.Buffer
	err := c.export(ctx, id, force, func() (io.Writer, error) { out.Reset(); return &out, nil })
	return out.Bytes(), err
}

// ExportTo writes the log of a run to a new file, and gives its size and digest.
func (c *Client) ExportTo(ctx context.Context, id string, force bool, path string) (size int64, digest string, err error) {
	err = newFile(path, func(f *os.File) error {
		sum := sha512.New384()
		err := c.export(ctx, id, force, func() (io.Writer, error) {
			sum.Reset()
			_, err := f.Seek(0, io.SeekStart)
			return io.MultiWriter(f, sum), errors.Join(err, f.Truncate(0))
		})
		if err != nil {
			return err
		}
		size, err = f.Seek(0, io.SeekCurrent)
		digest = "sha384:" + hex.EncodeToString(sum.Sum(nil))
		return err
	})
	return size, digest, err
}

// export writes the log to what begin gives, which begins anew for each try.
func (c *Client) export(ctx context.Context, id string, force bool, begin func() (io.Writer, error)) error {
	if !record.IsRunID(id) {
		return errRun
	}
	query := url.Values{}
	if force {
		query.Set("force", "true")
	}
	size := int64(0)
	err := c.again(ctx, func() error {
		to, err := begin()
		if err != nil {
			return err
		}
		r, err := c.request(ctx, http.MethodGet, "/runs/"+id+"/export", query, nil, "")
		if err != nil {
			return err
		}
		w, err := c.send(r, http.StatusOK)
		if err != nil {
			return err
		}
		defer func() { _ = w.Body.Close() }()
		size, err = io.Copy(to, io.LimitReader(w.Body, mostExport+1))
		return err
	})
	if err == nil && size > mostExport {
		err = errors.New("the log is larger than this client reads")
	}
	return err
}

// Verify checks an export on this machine, with the keys of the core that were pinned. The place has no say in it.
func (c *Client) Verify(data []byte, id string) (record.Verdict, bool, error) {
	if c.core == nil {
		return record.Verdict{}, false, errors.New("the place has no fingerprint, so nobody can tell whose log this is")
	}
	export, err := record.ReadExport(data)
	if err != nil {
		return record.Verdict{}, false, err
	}
	verdict, good := export.Trusted(record.PolicyHybrid, id, c.core.ids...)
	return verdict, good, nil
}
