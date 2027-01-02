package standin

import (
	"context"
	"crypto/tls"
	"io"
	"log/slog"
	"maps"
	"net"
	"net/http"
	"strings"
	"sync"
	"testing"
)

func client(t *testing.T) *http.Client {
	t.Helper()
	return loggedClient(t, io.Discard)
}

func loggedClient(t *testing.T, w io.Writer) *http.Client {
	t.Helper()
	s, err := New(slog.New(slog.NewTextHandler(w, nil)))
	if err != nil {
		t.Fatal(err)
	}
	return &http.Client{Transport: &http.Transport{
		TLSClientConfig: &tls.Config{RootCAs: s.Roots, MinVersion: tls.VersionTLS12},
		DialContext: func(ctx context.Context, network, address string) (net.Conn, error) {
			return s.Dial(ctx, nil, network, address)
		},
	}}
}

func post(t *testing.T, c *http.Client, url, body string) (int, string) {
	t.Helper()
	req, err := http.NewRequest(http.MethodPost, url, strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("X-Api-Key", Key)
	req.Header.Set("Authorization", "Bearer "+Key)
	res, err := c.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = res.Body.Close() }()
	out, err := io.ReadAll(res.Body)
	if err != nil {
		t.Fatal(err)
	}
	return res.StatusCode, string(out)
}

func TestAnswers(t *testing.T) {
	c := client(t)
	const messages = "https://api.anthropic.com/v1/messages"
	const responses = "https://api.openai.com/v1/responses"
	for _, tc := range []struct {
		name, url, body string
		status          int
		want            string
	}{
		{"text", messages, `{"stream":true,"messages":"SPIKE-TEXT"}`, 200, Answer},
		{"an earlier answer", messages, `{"messages":"SPIKE-TEXT ` + Answer + ` SPIKE-AGAIN"}`, 200, "SPIKE-HISTORY known=true"},
		{"no earlier answer", responses, `{"input":"SPIKE-AGAIN"}`, 200, "SPIKE-HISTORY known=false"},
		{"text at once", messages, `{"messages":"SPIKE-TEXT"}`, 200, Answer},
		{"tool", messages, `{"stream":true,"tools":[{}],"messages":"SPIKE-TOOL"}`, 200, "touch spike-marker"},
		{"tool result", messages, `{"tools":[{}],"messages":["SPIKE-TOOL",{"type":"tool_result","content":"seen"}]}`, 200, "seen"},
		{"host", messages, `{"tools":[{}],"messages":"SPIKE-HOST"}`, 200, AskedHost},
		{"error", messages, `{"messages":"SPIKE-ERROR"}`, 401, "authentication_error"},
		{"codex text", responses, `{"input":"SPIKE-TEXT"}`, 200, Answer},
		{"codex tool", responses, `{"input":"SPIKE-TOOL","tools":[{"name":"exec_command"}]}`, 200, "touch spike-marker"},
		{"codex tool in an item", responses, `{"input":[{"type":"message","content":"SPIKE-TOOL"},{"type":"additional_tools","tools":[{"type":"namespace","name":"functions","tools":[{"type":"custom","name":"exec"}]}]}]}`, 200, "tools.exec_command({cmd: \\\"touch spike-marker"},
		{"codex script result", responses, `{"input":["SPIKE-TOOL",{"type":"custom_tool_call_output","output":"seen"}]}`, 200, "seen"},
		{"codex tool search first", responses, `{"input":"SPIKE-TOOL","tools":[{"type":"function","name":"exec_command"},{"type":"tool_search"}]}`, 200, "tool_search_call"},
		{"codex tool after the search", responses, `{"input":["SPIKE-TOOL",{"type":"tool_search_output","tools":[]}],"tools":[{"type":"function","name":"exec_command"},{"type":"tool_search"}]}`, 200, "touch spike-marker"},
		{"codex error", responses, `{"input":"SPIKE-ERROR"}`, 401, "invalid_api_key"},
		{"other path", "https://api.anthropic.com/v1/files", `{}`, 404, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			status, body := post(t, c, tc.url, tc.body)
			if status != tc.status || !strings.Contains(body, tc.want) {
				t.Fatalf("status %d, body %s", status, body)
			}
		})
	}
}

// Codex asks for the workspace of its account before its first call.
func TestTheAccountsOfASignIn(t *testing.T) {
	c := client(t)
	for key, want := range map[string]int{Key: http.StatusOK, "another": http.StatusUnauthorized} {
		req, err := http.NewRequest(http.MethodGet, "https://chatgpt.com/backend-api/wham/accounts/check", nil)
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Authorization", "Bearer "+key)
		req.Header.Set("Chatgpt-Account-Id", "acc-1")
		res, err := c.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		body, _ := io.ReadAll(res.Body)
		_ = res.Body.Close()
		if res.StatusCode != want || (want == http.StatusOK) != strings.Contains(string(body), `"id":"acc-1"`) {
			t.Errorf("status %d, body %s", res.StatusCode, body)
		}
	}
}

// TestOtherKeyAndOtherHost: a request without the injected key gets 401, and
// a host other than the two model APIs gets no connection.
func TestOtherKeyAndOtherHost(t *testing.T) {
	c := client(t)
	res, err := c.Post("https://api.anthropic.com/v1/messages", "application/json", strings.NewReader(`{}`))
	if err != nil {
		t.Fatal(err)
	}
	_ = res.Body.Close()
	if res.StatusCode != http.StatusUnauthorized {
		t.Fatalf("status %d without the key", res.StatusCode)
	}
	if res, err := c.Get("https://example.com/"); err == nil {
		_ = res.Body.Close()
		t.Fatal("another host was answered")
	}
}

// TestEveryAskIsLogged: a lookup, a dial, a TLS name and a request each leave
// a line, also for a host the stand-in refuses. The runner counts on it to
// show that a host was never asked for.
func TestEveryAskIsLogged(t *testing.T) {
	var log lockedBuffer
	s, err := New(slog.New(slog.NewTextHandler(&log, nil)))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.LookupNetIP(context.Background(), "ip", "looked.example"); err != nil {
		t.Fatal(err)
	}
	c := loggedClient(t, &log)
	if res, err := c.Get("https://refused.example/"); err == nil {
		_ = res.Body.Close()
		t.Fatal("another host was answered")
	}
	_, _ = post(t, c, "https://api.anthropic.com/v1/messages", `{"messages":"SPIKE-TEXT"}`)
	for _, want := range []string{
		"asked=lookup host=looked.example", "asked=dial host=refused.example:443",
		"asked=tls host=refused.example", "asked=request host=api.anthropic.com path=/v1/messages",
	} {
		if !strings.Contains(log.String(), want) {
			t.Errorf("no line %q in:\n%s", want, log.String())
		}
	}
}

type lockedBuffer struct {
	mu sync.Mutex
	b  strings.Builder
}

func (l *lockedBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}

func (l *lockedBuffer) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.String()
}

func TestHasBrowserTools(t *testing.T) {
	for body, want := range map[string]bool{
		`{"input":[{"type":"tool_search_output","tools":[{"type":"namespace","name":"mcp__aviary_browser","tools":[{"type":"function","name":"click"}]}]}]}`: true,
		`{"input":"x","tools":[{"type":"namespace","name":"mcp__aviary_browser","tools":[{"type":"function","name":"click"}]}]}`:                             true,
		`{"input":[{"type":"custom_tool_call_output","output":"exec_command mcp__aviary_browser__click"}]}`:                                                  true,
		`{"input":[{"type":"message","content":"Deferred tool namespaces: mcp__aviary_browser"}]}`:                                                           false,
		`{"input":[{"type":"tool_search_output","tools":[{"type":"namespace","name":"mcp__aviary_browser","tools":[]}]}]}`:                                   false,
	} {
		if got := hasBrowserTools([]byte(body)); got != want {
			t.Errorf("%s: %v", body, got)
		}
	}
}

// The model gateway answers as the provider does, and takes no call without the key, the run and its ceiling.
func TestTheModelGateway(t *testing.T) {
	c := client(t)
	ask := func(path, body string, head map[string]string) (int, string) {
		t.Helper()
		req, err := http.NewRequest(http.MethodPost, GatewayAddress+path, strings.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		for name, value := range head {
			req.Header.Set(name, value)
		}
		res, err := c.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer func() { _ = res.Body.Close() }()
		out, _ := io.ReadAll(res.Body)
		return res.StatusCode, string(out)
	}
	whole := map[string]string{"Authorization": "Bearer " + Key, "Odin-Tag-Run": "run_1", "Odin-Run-Ceiling": GatewayCeiling}
	for _, path := range []string{"/v1/messages", "/v1/responses"} {
		if status, out := ask(path, `{"input":"SPIKE-TEXT","messages":"SPIKE-TEXT"}`, whole); status != 200 || !strings.Contains(out, Answer) {
			t.Errorf("%s: %d %s", path, status, out)
		}
		if status, out := ask(path, `{"input":"SPIKE-CEILING"}`, whole); status != 429 || !strings.Contains(out, "ceiling_reached") {
			t.Errorf("%s over the ceiling: %d %s", path, status, out)
		}
		for name := range whole {
			less := maps.Clone(whole)
			delete(less, name)
			if status, _ := ask(path, `{"input":"SPIKE-TEXT"}`, less); status != 401 && status != 403 {
				t.Errorf("%s without %s: %d", path, name, status)
			}
		}
	}
}
