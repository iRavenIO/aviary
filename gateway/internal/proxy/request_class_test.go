package proxy

import (
	"io"
	"net"
	"net/http"
	"reflect"
	"sync"
	"testing"

	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// The request class header reaches the upstream unchanged, one value or
// two, and only one exact value reaches the context event.
func TestRequestClassHeaderPassesThrough(t *testing.T) {
	answer := []byte(`{"type":"message","model":"m","content":[],"usage":{"input_tokens":1,"output_tokens":1}}`)
	body := []byte(`{"model":"m","tools":[{"name":"mcp__srv__x"}],"messages":[{"role":"user","content":"hi"}]}`)
	cases := []struct {
		name, extra string
		upstream    []string
		class       string
	}{
		{"one value", "X-Claude-Code-Request-Class: subagent\r\n", []string{"subagent"}, "subagent"},
		{"two values", "X-Claude-Code-Request-Class: main\r\nX-Claude-Code-Request-Class: main\r\n", []string{"main", "main"}, ""},
		{"unknown", "X-Claude-Code-Request-Class: Main\r\n", []string{"Main"}, ""},
		{"absent", "", nil, ""},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			h := anthropicHarness(t)
			var mu sync.Mutex
			var got []string
			h.script(func(c net.Conn, req *http.Request, _ []byte) {
				mu.Lock()
				got = req.Header.Values("X-Claude-Code-Request-Class")
				mu.Unlock()
				_, _ = io.WriteString(c, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: "+itoa(len(answer))+"\r\n\r\n")
				_, _ = c.Write(answer)
			})
			h.call("api.anthropic.com", post("api.anthropic.com", "/v1/messages", tc.extra, body))
			mu.Lock()
			defer mu.Unlock()
			if !reflect.DeepEqual(got, tc.upstream) {
				t.Errorf("upstream got %q, want %q", got, tc.upstream)
			}
			var ctx *wire.Event
			for _, e := range h.events() {
				if e.Kind == wire.EventKindContext {
					ctx = &e
				}
			}
			if ctx == nil {
				t.Fatal("no context event")
			}
			if c := ctx.Attrs.Strings[wire.AttrRequestClass]; c != tc.class {
				t.Errorf("class %q, want %q", c, tc.class)
			}
			if len(ctx.MCPServers) != 1 || ctx.MCPServers[0].Server != "srv" {
				t.Errorf("groups %+v", ctx.MCPServers)
			}
		})
	}
}
