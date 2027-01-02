package client

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const resources = "../../apps/Aviary/Resources"

type provider func(*http.Request) (*http.Response, error)

func (p provider) RoundTrip(r *http.Request) (*http.Response, error) { return p(r) }

// both is one call and its answer.
type both struct {
	io.Reader
	bytes.Buffer
}

func (b *both) Read(p []byte) (int, error) { return b.Reader.Read(p) }

func said(status int, body string) *http.Response {
	return &http.Response{StatusCode: status, ProtoMajor: 1, ProtoMinor: 1, ContentLength: -1,
		Header: http.Header{"Content-Type": {"text/event-stream"}, "Set-Cookie": {"a=b"}, "Connection": {"close"}}, Body: io.NopCloser(strings.NewReader(body))}
}

func askModel(t *testing.T, m *ModelCaller, call string) (int, string, error) {
	t.Helper()
	b := &both{Reader: strings.NewReader(call)}
	err := m.answer(t.Context(), b, &ModelCall{})
	r, rerr := http.ReadResponse(bufio.NewReader(&b.Buffer), nil)
	if rerr != nil {
		t.Fatal(rerr, err)
	}
	body, rerr := io.ReadAll(r.Body)
	if r.Header.Get("Set-Cookie") != "" {
		t.Error("a cookie of the provider went to the run")
	}
	return r.StatusCode, string(body), errors.Join(err, rerr)
}

func token(end time.Time) string {
	return "eyJhbGciOiJub25lIn0." + base64.RawURLEncoding.EncodeToString(fmt.Appendf(nil, `{"exp":%d}`, end.Unix())) + ".made-up"
}

func TestACallToTheModel(t *testing.T) {
	way, err := ReadSignInWay(resources, "codex", "openai-chatgpt", "chatgpt-mac")
	if err != nil {
		t.Fatal(err)
	}
	now := SignIn{Token: "first", Account: "made-up-account"}
	var got []*http.Request
	m := &ModelCaller{Way: way, SignIn: func(context.Context) (SignIn, error) { return now, nil }}
	m.Transport = provider(func(r *http.Request) (*http.Response, error) {
		got = append(got, r)
		if r.Header.Get("Authorization") == "Bearer first" {
			now.Token = "renewed" // by the program that owns it
			return said(http.StatusUnauthorized, ""), nil
		}
		return said(http.StatusOK, "data: one\n\n"), nil
	})
	call := "POST /backend-api/codex/responses?a=b HTTP/1.1\r\nhost: chatgpt.com\r\nx-api-key: of-the-box\r\ncookie: c=d\r\nChatgpt-Account-Id: placeholder\r\naccept-encoding: identity\r\ncontent-length: 2\r\n\r\n{}"
	status, body, err := askModel(t, m, call)
	if err != nil || status != http.StatusOK || body != "data: one\n\n" {
		t.Fatalf("%d %q %v", status, body, err)
	}
	if len(got) != 2 {
		t.Fatalf("%d calls: a sign-in that was renewed meanwhile is used", len(got))
	}
	h := got[1].Header
	if got[1].URL.String() != "https://chatgpt.com/backend-api/codex/responses?a=b" || h.Get("Authorization") != "Bearer renewed" ||
		h.Get("Chatgpt-Account-Id") != "made-up-account" || h.Get("X-Api-Key")+h.Get("Cookie") != "" || h.Get("Accept-Encoding") != "identity" {
		t.Errorf("%s %v", got[1].URL, h)
	}
	if sent, _ := io.ReadAll(got[1].Body); string(sent) != "{}" {
		t.Errorf("the body is %q", sent)
	}

	got = nil
	for name, bad := range map[string]string{
		"another host":   strings.Replace(call, "host: chatgpt.com", "host: example.com", 1),
		"a whole URL":    strings.Replace(call, "/backend-api", "https://example.com/backend-api", 1),
		"another path":   strings.Replace(call, "codex/responses", "me", 1),
		"a hidden path":  strings.Replace(call, "codex/responses", "codex%2Fresponses", 1),
		"another method": strings.Replace(call, "POST", "DELETE", 1),
		"its own key":    strings.Replace(call, "cookie: c=d", "authorization: Bearer x", 1),
		"an upgrade":     strings.Replace(call, "cookie: c=d", "connection: upgrade\r\nupgrade: websocket", 1),
		"a long body":    strings.Replace(call, "content-length: 2", "content-length: 33554433", 1),
		"half a body":    strings.Replace(call, "content-length: 2", "content-length: 3", 1),
		"no call":        "hello\r\n\r\n",
		"a long head":    strings.Replace(call, "c=d", strings.Repeat("x", mostCallHead), 1),
	} {
		if status, _, _ := askModel(t, m, bad); status != http.StatusForbidden || len(got) != 0 {
			t.Errorf("%s: %d, %d calls", name, status, len(got))
		}
	}
}

// An answer that breaks off is not given as a whole one.
// The agent looks for its own account in the list, and makes no call when it is not there.
func TestTheAccountThatTheBoxKnows(t *testing.T) {
	way, err := ReadSignInWay(resources, "codex", "openai-chatgpt", "chatgpt-mac")
	if err != nil {
		t.Fatal(err)
	}
	const list = `{"accounts":[{"id":"acc-1","name":"acc-1 of mine"},{"id":"acc-2"}]}`
	kind, asked := "", ""
	m := &ModelCaller{Way: way, SignIn: func(context.Context) (SignIn, error) { return SignIn{Token: "a", Account: "acc-1"}, nil }}
	answer := list
	m.Transport = provider(func(r *http.Request) (*http.Response, error) {
		if r.Header.Get("Chatgpt-Account-Id") != "acc-1" {
			t.Errorf("%v", r.Header)
		}
		asked = r.Header.Get("Accept-Encoding")
		got := said(http.StatusOK, answer)
		got.Header.Set("Content-Type", kind)
		return got, nil
	})
	const get = "GET /backend-api/wham/accounts/check HTTP/1.1\r\nhost: chatgpt.com\r\naccept-encoding: gzip\r\n"
	const post = "POST /backend-api/codex/responses HTTP/1.1\r\nhost: chatgpt.com\r\nchatgpt-account-id: in-the-box\r\ncontent-length: 2\r\n\r\n{}"
	long := `"acc-1"` + strings.Repeat(" ", mostAccounts)
	for name, c := range map[string]struct{ call, kind, answer, want string }{
		"the list":            {get + "chatgpt-account-id: in-the-box\r\n\r\n", "application/json; charset=utf-8", list, strings.Replace(list, `"acc-1"`, `"in-the-box"`, 1)},
		"a name that is none": {get + "chatgpt-account-id: in\"the\r\n\r\n", "application/json", list, list},
		"no JSON":             {get + "chatgpt-account-id: in-the-box\r\n\r\n", "text/plain", list, list},
		"too long":            {get + "chatgpt-account-id: in-the-box\r\n\r\n", "application/json", long, long},
		"a call of the model": {post, "application/json", list, list},
	} {
		kind, answer = c.kind, c.answer
		if status, body, err := askModel(t, m, c.call); err != nil || status != http.StatusOK || body != c.want {
			t.Errorf("%s: %d %.200q %v", name, status, body, err)
		}
		if name == "the list" && asked != "identity" {
			t.Errorf("a list that is packed as %q cannot be read", asked)
		}
	}
}

func TestAnAnswerThatBreaksOff(t *testing.T) {
	way, err := ReadSignInWay(resources, "claude-code", "anthropic", "claude-code-mac")
	if err != nil {
		t.Fatal(err)
	}
	m := &ModelCaller{Way: way, SignIn: func(context.Context) (SignIn, error) { return SignIn{Token: "x"}, nil }}
	m.Transport = provider(func(*http.Request) (*http.Response, error) {
		r := said(http.StatusOK, "")
		r.Body = io.NopCloser(io.MultiReader(strings.NewReader("half"), &broken{}))
		return r, nil
	})
	if status, body, err := askModel(t, m, "GET /api/claude_code/settings HTTP/1.1\r\nhost: api.anthropic.com\r\n\r\n"); status != http.StatusOK || body != "half" || err == nil {
		t.Errorf("%d %q %v", status, body, err)
	}
}

type broken struct{}

func (*broken) Read([]byte) (int, error) { return 0, io.ErrUnexpectedEOF }

// A call waits for a person who signs in again, and says so once.
func TestASignInThatHasRunOut(t *testing.T) {
	way, err := ReadSignInWay(resources, "claude-code", "anthropic", "claude-code-mac")
	if err != nil {
		t.Fatal(err)
	}
	reads, told := 0, 0
	m := &ModelCaller{Way: way, wait: time.Millisecond, Told: func(ModelCall) { told++ }, SignIn: func(context.Context) (SignIn, error) {
		if reads++; reads < 4 {
			return SignIn{}, ErrSignInOver
		}
		return SignIn{Token: "x"}, nil
	}, Transport: provider(func(*http.Request) (*http.Response, error) { return said(http.StatusOK, "{}"), nil })}
	if status, _, err := askModel(t, m, "GET /api/claude_code/settings HTTP/1.1\r\nhost: api.anthropic.com\r\n\r\n"); status != http.StatusOK || err != nil || told != 1 {
		t.Errorf("%d, told %d times, %v", status, told, err)
	}
	m.SignIn = func(context.Context) (SignIn, error) { return SignIn{}, errors.New("none") }
	if status, _, _ := askModel(t, m, "GET /api/claude_code/settings HTTP/1.1\r\nhost: api.anthropic.com\r\n\r\n"); status != http.StatusServiceUnavailable {
		t.Errorf("without a sign-in: %d", status)
	}
}

func TestTheSignInOfThisMachine(t *testing.T) {
	now := time.Now()
	claude, err := ReadSignInWay(resources, "claude-code", "anthropic", "claude-code-mac")
	if err != nil {
		t.Fatal(err)
	}
	codex, err := ReadSignInWay(resources, "codex", "openai-chatgpt", "chatgpt-mac")
	if err != nil {
		t.Fatal(err)
	}
	kept := func(token string, end time.Time) string {
		return fmt.Sprintf(`{"claudeAiOauth":{"accessToken":"%s","refreshToken":"made-up-too","expiresAt":%d}}`, token, end.UnixMilli())
	}
	file := func(token, account string) string {
		return fmt.Sprintf(`{"tokens":{"access_token":"%s","account_id":"%s"}}`, token, account)
	}
	for name, c := range map[string]struct {
		way  SignInWay
		text string
		want SignIn
		err  error
	}{
		"the keychain":             {claude, kept("sk-ant-oat01-made-up", now.Add(time.Hour)), SignIn{Token: "sk-ant-oat01-made-up"}, nil},
		"the keychain, run out":    {claude, kept("sk-ant-oat01-made-up", now.Add(-time.Hour)), SignIn{}, ErrSignInOver},
		"the keychain, a key":      {claude, kept("sk-ant-api03-made-up", now.Add(time.Hour)), SignIn{}, nil},
		"the keychain, a new line": {claude, kept(`sk-ant-oat01-made\r\nup`, now.Add(time.Hour)), SignIn{}, nil},
		"the file":                 {codex, file(token(now.Add(time.Hour)), "acc-1"), SignIn{Token: token(now.Add(time.Hour)), Account: "acc-1"}, nil},
		"the file, run out":        {codex, file(token(now.Add(-time.Hour)), "acc-1"), SignIn{}, ErrSignInOver},
		"the file, no account":     {codex, file(token(now.Add(time.Hour)), ""), SignIn{}, nil},
		"the file, no token":       {codex, file("eyJhbGciOiJub25lIn0", "acc-1"), SignIn{}, nil},
		"no JSON":                  {codex, "x", SignIn{}, nil},
	} {
		got, err := c.way.parse([]byte(c.text), now)
		if got != c.want || (err == nil) != (c.want != SignIn{}) || c.err != nil && !errors.Is(err, c.err) {
			t.Errorf("%s: %v", name, err)
		}
	}
	if s := fmt.Sprintf("%v %+v %#v %s", SignIn{"secret", "a"}, SignIn{"secret", "a"}, SignIn{"secret", "a"}, SignIn{"secret", "a"}); strings.Contains(s, "secret") {
		t.Error("a sign-in prints itself")
	}
	for _, other := range [][3]string{{"claude-code", "anthropic", "api-key"}, {"claude-code", "anthropic", "subscription"}, {"../x", "a", "b"}, {"codex", "openai", "chatgpt-mac"}} {
		if _, err := ReadSignInWay(resources, other[0], other[1], other[2]); err == nil {
			t.Errorf("%v is a sign-in of this machine", other)
		}
	}

	home := t.TempDir()
	t.Setenv("HOME", home)
	at := filepath.Join(home, ".codex", "auth.json")
	if err := os.MkdirAll(filepath.Dir(at), 0o700); err != nil {
		t.Fatal(err)
	}
	if _, err := codex.Read(t.Context()); err == nil {
		t.Error("no file, and a sign-in")
	}
	if err := os.WriteFile(at, []byte(file(token(now.Add(time.Hour)), "acc-1")), 0o600); err != nil {
		t.Fatal(err)
	}
	if in, err := codex.Read(t.Context()); err != nil || in.Account != "acc-1" {
		t.Error(err)
	}
	if err := os.Chmod(at, 0o644); err != nil { //nolint:gosec // that is what is refused
		t.Fatal(err)
	}
	if _, err := codex.Read(t.Context()); err == nil {
		t.Error("a file that others can read was taken")
	}
	if err := errors.Join(os.Rename(at, at+".real"), os.Chmod(at+".real", 0o600), os.Symlink(at+".real", at)); err != nil {
		t.Fatal(err)
	}
	if _, err := codex.Read(t.Context()); err == nil {
		t.Error("a link was followed")
	}
}
