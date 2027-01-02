package proxy

import (
	"fmt"
	"net"
	"net/http"
	"sync"
	"sync/atomic"
	"testing"

	"github.com/iRavenIO/aviary/gateway/internal/openai"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

func (h *harness) limits() (out []wire.ModelCallLimit) {
	for _, m := range h.recordList() {
		if l, ok := m.(wire.ModelCallLimit); ok {
			out = append(out, l)
		}
	}
	return out
}

func TestTheFourthCallOfThreeIsRefused(t *testing.T) {
	r := schemaRule("openai-chatgpt", "chatgpt.com", openai.ChatGPTSchema, "POST", chatgptPath)
	r.Credential, r.MaxRequestBytes = "openai-chatgpt", openai.MaxRequestBytes
	start := allowlist(r)
	start.MaxModelCalls = 3
	h := newHarness(t, start)
	call := func() int {
		t.Helper()
		resp, _, _ := h.call("chatgpt.com", post("chatgpt.com", chatgptPath, chatgptHead, openaiTestdata(t, "turn1_request.json")))
		return resp.StatusCode
	}
	// An answer with an error is a call like any other.
	var calls atomic.Int64
	h.script(func(c net.Conn, _ *http.Request, _ []byte) {
		status := "200 OK"
		if calls.Add(1) == 1 {
			status = "500 Internal Server Error"
		}
		_, _ = fmt.Fprintf(c, "HTTP/1.1 %s\r\nContent-Length: 0\r\n\r\n", status)
	})
	got := []int{call(), call(), call()}
	// A body that the check refuses never leaves, so it does not count, before the limit and after it.
	if r, _, _ := h.call("chatgpt.com", post("chatgpt.com", chatgptPath, chatgptHead, []byte("{}"))); r.StatusCode != 403 || h.srv.calls.used.Load() != 3 {
		t.Errorf("a refused body: %d, %d calls", r.StatusCode, h.srv.calls.used.Load())
	}
	if len(h.limits()) != 0 {
		t.Error("the limit is told before it is reached")
	}
	got = append(got, call(), call())
	if got[0] != 500 || got[1] != 200 || got[2] != 200 || got[3] != 403 || got[4] != 403 || len(h.inj.requests()) != 3 {
		t.Errorf("answers %v, %d calls left", got, len(h.inj.requests()))
	}
	if l := h.limits(); len(l) != 1 || l[0].Limit != 3 {
		t.Errorf("told %+v", l)
	}
	xs := exchangeByPath(h, chatgptPath)
	if last := xs[len(xs)-1]; last.Decision != wire.DecisionBlocked || last.Reason != "run.maxModelCalls: the limit of 3 model calls is reached" {
		t.Errorf("%+v", last)
	}
}

// A rule of the person's own names no schema, and the host of the model is known all the same.
func TestWhatCountsAsACallToAModel(t *testing.T) {
	start := allowlist(rule("a", "api.anthropic.com"), rule("o", "api.openai.com"), rule("e", "example.com"))
	start.MaxModelCalls = 1000
	h := newHarness(t, start)
	want := int64(0)
	for _, one := range []struct {
		host, path string
		counts     bool
	}{
		{"api.anthropic.com", "/v1/messages", true}, {"api.anthropic.com", "/v1%2Fmessages", true}, {"api.anthropic.com", "/v1/messages/", true},
		{"api.anthropic.com", "/v1/messages/count_tokens", false}, {"api.openai.com", "/v1/chat/completions", true},
		{"api.openai.com", "/v1/responses", true}, {"api.openai.com", "/v1/files", false}, {"example.com", "/v1/messages", false},
	} {
		if r, _, _ := h.call(one.host, post(one.host, one.path, "", []byte("{}"))); r.StatusCode != 200 {
			t.Fatalf("%s%s: %d", one.host, one.path, r.StatusCode)
		}
		if one.counts {
			want++
		}
		if got := h.srv.calls.used.Load(); got != want {
			t.Errorf("%s%s: %d calls and not %d", one.host, one.path, got, want)
		}
	}
}

// The built-in rule checks a count of tokens as well, and it is still no call to a model.
func TestACheckedCountOfTokensDoesNotCount(t *testing.T) {
	const path = "/v1/messages/count_tokens"
	start := allowlist(schemaRule("c", "api.anthropic.com", "anthropic-count-tokens", "POST", path))
	start.MaxModelCalls = 1
	h := newHarness(t, start)
	body := []byte(`{"model":"claude-sonnet-4-5","messages":[{"role":"user","content":"hi"}]}`)
	for range 2 {
		if r, _, _ := h.call("api.anthropic.com", post("api.anthropic.com", path, "", body)); r.StatusCode != 200 {
			t.Errorf("answered %d", r.StatusCode)
		}
	}
	if got := h.srv.calls.used.Load(); got != 0 {
		t.Errorf("%d calls counted", got)
	}
}

func TestCallsAtTheSameTimeCountOnce(t *testing.T) {
	var c modelCalls
	c.limit.Store(50)
	var passed atomic.Int64
	var all sync.WaitGroup
	for range 200 {
		all.Go(func() {
			if c.take() {
				passed.Add(1)
			}
		})
	}
	all.Wait()
	if passed.Load() != 50 || c.used.Load() != 50 {
		t.Errorf("%d passed, %d counted", passed.Load(), c.used.Load())
	}
}

func TestAWebSocketToAModelIsRefusedOnlyUnderALimit(t *testing.T) {
	const head = "Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
	for limit, left := range map[int]int{0: 1, 5: 0} {
		socket := rule("o", "api.openai.com")
		socket.WebSocket = true
		start := allowlist(socket)
		start.MaxModelCalls = limit
		h := newHarness(t, start)
		h.script(func(c net.Conn, _ *http.Request, _ []byte) {
			_, _ = c.Write([]byte("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n"))
		})
		r, _, _ := h.call("api.openai.com", "GET /v1/responses HTTP/1.1\r\nHost: api.openai.com\r\n"+head+"\r\n")
		if got := len(h.inj.requests()); got != left || (r.StatusCode == 403) != (limit > 0) {
			t.Errorf("limit %d: %d, %d requests left", limit, r.StatusCode, got)
		}
	}
}
