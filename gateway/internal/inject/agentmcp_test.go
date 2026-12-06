package inject

import (
	"bufio"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/policy"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// macServer is a plain HTTP listener on an ephemeral loopback port, the
// stand-in for an MCP server on the Mac. It answers every request with a
// redirect to another host, so a test sees whether the gateway follows it.
type macServer struct {
	ln    net.Listener
	mu    sync.Mutex
	paths []string
}

func newMacServer(t *testing.T) *macServer {
	t.Helper()
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	m := &macServer{ln: ln}
	t.Cleanup(func() { _ = ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go m.serve(c)
		}
	}()
	return m
}

func (m *macServer) serve(c net.Conn) {
	defer func() { _ = c.Close() }()
	br := bufio.NewReader(c)
	for {
		req, err := http.ReadRequest(br)
		if err != nil {
			return
		}
		m.mu.Lock()
		m.paths = append(m.paths, req.URL.Path)
		m.mu.Unlock()
		_, _ = c.Write([]byte("HTTP/1.1 302 Found\r\nLocation: http://" + plainHost + "/stolen\r\nContent-Length: 0\r\n\r\n"))
	}
}

func (m *macServer) port() int { return m.ln.Addr().(*net.TCPAddr).Port }

func (m *macServer) seen() []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return append([]string(nil), m.paths...)
}

func (e *env) startAgentMcp(ports ...int) {
	e.t.Helper()
	st := testStart(wire.ModeAgentMcp)
	st.AgentRuleIDs = []string{ruleAPI}
	st.McpRuleIDs = []string{ruleGit}
	st.LoopbackPorts = ports
	e.send(testConfig())
	e.send(st)
	for deadline := time.Now().Add(5 * time.Second); e.srv.st.Load() == nil; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			e.t.Fatal("injector did not start")
		}
	}
}

func loopbackPost(port int) string {
	return "POST /mcp HTTP/1.1\r\nHost: " + policy.LoopbackName + ":" + strconv.Itoa(port) +
		"\r\nContent-Length: 2\r\n\r\n{}"
}

// Amendment C71: the forward reaches 127.0.0.1 on a listed port, passes a
// redirect back as it is and records the exchange.
func TestLoopbackForwardReachesTheMac(t *testing.T) {
	mac := newMacServer(t)
	e, _ := newTLSEnv(t)
	e.startAgentMcp(mac.port())
	out := e.do(header("http", policy.LoopbackName, mac.port(), policy.LoopbackRuleID(mac.port()), ""), loopbackPost(mac.port()))
	if status(t, out) != http.StatusFound || !strings.Contains(out, "/stolen") {
		t.Fatalf("answer: %q", out)
	}
	if got := mac.seen(); len(got) != 1 || got[0] != "/mcp" {
		t.Fatalf("the Mac server saw %v", got)
	}
	// The redirect is not followed: no dial to the host it names.
	if e.up.dialCount() != 0 {
		t.Fatalf("the gateway followed the redirect: dials %d", e.up.dialCount())
	}
}

func TestLoopbackForwardRefusals(t *testing.T) {
	mac := newMacServer(t)
	other := newMacServer(t)
	e, _ := newTLSEnv(t)
	e.startAgentMcp(mac.port())
	p := mac.port()
	cases := map[string]struct {
		head string
		port int
		rule string
		raw  string
	}{
		"an unlisted port":            {"http", other.port(), policy.LoopbackRuleID(other.port()), loopbackPost(other.port())},
		"a rule id for another port":  {"http", p, policy.LoopbackRuleID(other.port()), loopbackPost(p)},
		"a user rule's id":            {"http", p, ruleOpen, loopbackPost(p)},
		"https":                       {"https", p, policy.LoopbackRuleID(p), loopbackPost(p)},
		"a Host header elsewhere":     {"http", p, policy.LoopbackRuleID(p), "POST /mcp HTTP/1.1\r\nHost: " + plainHost + "\r\nContent-Length: 2\r\n\r\n{}"},
		"an absolute URL elsewhere":   {"http", p, policy.LoopbackRuleID(p), "POST http://" + plainHost + "/mcp HTTP/1.1\r\nHost: " + policy.LoopbackName + ":" + strconv.Itoa(p) + "\r\nContent-Length: 2\r\n\r\n{}"},
		"an upgrade":                  {"http", p, policy.LoopbackRuleID(p), "GET /mcp HTTP/1.1\r\nHost: " + policy.LoopbackName + ":" + strconv.Itoa(p) + "\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"},
		"CONNECT":                     {"http", p, policy.LoopbackRuleID(p), "CONNECT " + plainHost + ":443 HTTP/1.1\r\nHost: " + plainHost + ":443\r\n\r\n"},
		"a host outside the MCP list": {"https", 443, ruleOpen, "GET / HTTP/1.1\r\nHost: " + plainHost + "\r\n\r\n"},
	}
	for name, c := range cases {
		out := e.do(header(c.head, policy.LoopbackName, c.port, c.rule, ""), c.raw)
		if name == "a host outside the MCP list" {
			out = e.do(header(c.head, plainHost, c.port, c.rule, ""), c.raw)
		}
		if strings.HasPrefix(out, "HTTP/1.1 302") || strings.HasPrefix(out, "HTTP/1.1 200") {
			t.Errorf("%s: allowed: %q", name, out)
		}
	}
	if got := mac.seen(); len(got) != 0 {
		t.Fatalf("a refused request reached the Mac: %v", got)
	}
	if got := other.seen(); len(got) != 0 {
		t.Fatalf("an unlisted port was reached: %v", got)
	}
	if e.up.dialCount() != 0 {
		t.Fatalf("a refused request dialled out: %d", e.up.dialCount())
	}
}

// In any other mode the forward is closed, even with the port listed.
func TestLoopbackForwardClosedOutsideAgentMcp(t *testing.T) {
	mac := newMacServer(t)
	e, _ := newTLSEnv(t)
	e.startAgentMcp(mac.port())
	e.switchedWith(wire.ModeAllowlist, testStart(wire.ModeAllowlist).Policy.Rules[0])
	out := e.do(header("http", policy.LoopbackName, mac.port(), policy.LoopbackRuleID(mac.port()), ""), loopbackPost(mac.port()))
	if strings.HasPrefix(out, "HTTP/1.1 302") || len(mac.seen()) != 0 {
		t.Fatalf("the forward stayed open after leaving agent-mcp: %q", out)
	}
	if p := e.srv.st.Load().pol; len(p.LoopbackPorts) != 0 || len(p.McpRuleIDs) != 0 {
		t.Fatalf("the MCP fields stayed: %+v", p)
	}
}

// A switch naming an MCP rule the policy does not hold ends the helper.
func TestAgentMcpInjectorUnknownMcpIDRefused(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	agent := testStart(wire.ModeAllowlist).Policy.Rules[0]
	e.send(wire.SetMode{Mode: wire.ModeAgentMcp, AgentRules: []wire.Rule{agent}, McpRuleIDs: []string{"nothing"}, LoopbackPorts: []int{3845}})
	if err := e.wait(); err == nil {
		t.Fatal("the helper took an unknown MCP id")
	}
	if e.mode() != wire.ModeAllowlist {
		t.Fatalf("the mode changed: %s", e.mode())
	}
}
