package proxy

import (
	"bufio"
	"errors"
	"io"
	"net/http"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/policy"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// Mode agent-mcp is blocked plus the MCP hosts and the Mac
// loopback forwards of the run.

const mcpPort = 3845

func agentMcpStart() *wire.Start {
	st := allowlist(rule("agent", "api.example.com"), rule("mcp", "mcp.example.com"), rule("docs", "docs.example.com"))
	st.Mode = wire.ModeAgentMcp
	st.AgentRuleIDs = []string{"agent"}
	st.McpRuleIDs = []string{"mcp"}
	st.LoopbackPorts = []int{mcpPort}
	return st
}

// forward sends raw on a new stream to the loopback name and port and
// returns the status, or 0 when the stream closed with no answer.
func (h *harness) forward(port uint16, raw string) int {
	h.t.Helper()
	c, _ := h.dial(policy.LoopbackName, port)
	br := bufio.NewReader(c)
	_ = c.SetDeadline(time.Now().Add(10 * time.Second))
	go func() { _, _ = io.WriteString(c, raw) }()
	resp, err := http.ReadResponse(br, nil)
	if err != nil {
		return 0
	}
	_ = resp.Body.Close()
	return resp.StatusCode
}

func mcpPost(host string) string {
	return "POST /mcp HTTP/1.1\r\nHost: " + host + "\r\nContent-Length: 2\r\n\r\n{}"
}

func TestAgentMcpAllowsTheAgentTheMcpHostsAndTheForward(t *testing.T) {
	h := newHarness(t, agentMcpStart())
	for host, want := range map[string]int{
		"api.example.com": 200, "mcp.example.com": 200, "docs.example.com": http.StatusForbidden,
		"elsewhere.example.com": http.StatusForbidden,
	} {
		if got := h.status(host); got != want {
			t.Fatalf("%s: %d, want %d", host, got, want)
		}
	}
	host := policy.LoopbackName + ":" + itoa(mcpPort)
	if got := h.forward(mcpPort, mcpPost(host)); got != 200 {
		t.Fatalf("the forward: %d", got)
	}
	reqs := h.inj.requests()
	last := reqs[len(reqs)-1].head
	if last.Host != policy.LoopbackName || last.Port != mcpPort || last.Scheme != "http" ||
		last.RuleID != policy.LoopbackRuleID(mcpPort) {
		t.Fatalf("the injector header: %+v", last)
	}
	// Each exchange to the forward is recorded.
	deadline := time.Now().Add(10 * time.Second)
	for !slices.ContainsFunc(h.exchanges(), func(e wire.Exchange) bool { return e.RuleID == policy.LoopbackRuleID(mcpPort) }) {
		if time.Now().After(deadline) {
			t.Fatal("no exchange record for the forward")
		}
		time.Sleep(time.Millisecond)
	}
}

// Every request that does not fit the forward is refused before the injector.
func TestTheLoopbackForwardRefusals(t *testing.T) {
	h := newHarness(t, agentMcpStart())
	good := policy.LoopbackName + ":" + itoa(mcpPort)
	cases := map[string]struct {
		port uint16
		raw  string
	}{
		"an unlisted port":         {mcpPort + 1, mcpPost(policy.LoopbackName + ":" + itoa(mcpPort+1))},
		"port 80":                  {80, mcpPost(policy.LoopbackName)},
		"CONNECT":                  {mcpPort, "CONNECT docs.example.com:443 HTTP/1.1\r\nHost: docs.example.com:443\r\n\r\n"},
		"an upgrade to websocket":  {mcpPort, "GET /mcp HTTP/1.1\r\nHost: " + good + "\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"},
		"an upgrade to h2c":        {mcpPort, "GET /mcp HTTP/1.1\r\nHost: " + good + "\r\nConnection: Upgrade, HTTP2-Settings\r\nUpgrade: h2c\r\nHTTP2-Settings: AAMAAABkAARAAAAAAAIAAAAA\r\n\r\n"},
		"a Host header elsewhere":  {mcpPort, mcpPost("docs.example.com")},
		"a Host header to the MCP": {mcpPort, mcpPost("mcp.example.com")},
		"an absolute URL elsewhere": {mcpPort, "POST http://docs.example.com/mcp HTTP/1.1\r\nHost: " + good +
			"\r\nContent-Length: 2\r\n\r\n{}"},
		"not HTTP": {mcpPort, "SSH-2.0-OpenSSH_9.6\r\n\r\n"},
	}
	before := len(h.inj.requests())
	for name, c := range cases {
		if got := h.forward(c.port, c.raw); got == 200 {
			t.Errorf("%s: allowed", name)
		}
	}
	if n := len(h.inj.requests()); n != before {
		t.Fatalf("a refused request reached the injector (%d -> %d)", before, n)
	}
	// TLS to the loopback name is reset: the forward takes plain HTTP only.
	c, _ := h.dial(policy.LoopbackName, mcpPort)
	if _, err := h.tlsClient(c, policy.LoopbackName); err == nil {
		t.Fatal("a TLS handshake to the forward succeeded")
	}
	if n := len(h.inj.requests()); n != before {
		t.Fatalf("TLS reached the injector")
	}
}

// The forward is closed in every other mode, even with a rule naming it.
func TestTheLoopbackForwardIsClosedOutsideAgentMcp(t *testing.T) {
	st := agentMcpStart()
	st.Mode = wire.ModeOpen
	st.AgentRuleIDs, st.McpRuleIDs, st.LoopbackPorts = nil, nil, nil
	st.Policy.Rules = append(st.Policy.Rules, wire.Rule{ID: "mac", Protocol: "http", Host: policy.LoopbackName,
		Port: mcpPort, Methods: []string{"POST"}, MaxRequestBytes: 1 << 20})
	h := newHarness(t, st)
	if got := h.forward(mcpPort, mcpPost(policy.LoopbackName+":"+itoa(mcpPort))); got == 200 {
		t.Fatal("open mode reached the Mac loopback")
	}
	if len(h.inj.requests()) != 0 {
		t.Fatal("the request reached the injector")
	}
}

func (h *harness) switchedToMcp(agent []wire.Rule, mcp []string, ports []int) {
	h.t.Helper()
	m := wire.SetMode{Mode: wire.ModeAgentMcp, AgentRules: agent, McpRuleIDs: mcp, LoopbackPorts: ports}
	h.send(m)
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(time.Millisecond) {
		p := h.srv.policy()
		if p.Mode == policy.ModeAgentMcp && slices.Equal(p.LoopbackPorts, ports) && slices.Equal(p.McpRuleIDs, mcp) {
			break
		}
		if time.Now().After(deadline) {
			h.t.Fatal("the mode did not change")
		}
	}
	h.repeated(m)
}

// Entering agent-mcp closes what it does not allow and refuses Allow;
// leaving it restores the rules in force before.
func TestAgentMcpSwitchAndRestore(t *testing.T) {
	h := newHarness(t, allowlist(rule("agent", "api.example.com"), rule("mcp", "mcp.example.com"), rule("docs", "docs.example.com")))
	h.applied("late")
	c, _ := h.dial("docs.example.com", 80)
	br := bufio.NewReader(c)
	if resp := roundTrip(t, c, br, get("docs.example.com")); resp.StatusCode != 200 {
		t.Fatalf("status %d", resp.StatusCode)
	}
	h.switchedToMcp([]wire.Rule{rule("agent", "api.example.com")}, []string{"mcp"}, []int{mcpPort})
	_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
	if !isClosed(br) {
		t.Fatal("a user rule's connection stayed open in agent-mcp")
	}
	for _, host := range []string{"docs.example.com", "late.example.com"} {
		if got := h.status(host); got != http.StatusForbidden {
			t.Fatalf("agent-mcp, %s: %d", host, got)
		}
	}
	if got := h.status("mcp.example.com"); got != 200 {
		t.Fatalf("agent-mcp, the MCP host: %d", got)
	}
	// A second switch with other ports changes the forward.
	h.switchedToMcp([]wire.Rule{rule("agent", "api.example.com")}, []string{"mcp"}, []int{mcpPort + 1})
	if got := h.forward(mcpPort, mcpPost(policy.LoopbackName+":"+itoa(mcpPort))); got == 200 {
		t.Fatal("the old port stayed forwarded")
	}
	h.send(wire.AllowRule{Rule: rule("pushed", "pushed.example.com")})
	h.switchedWith(wire.ModeAllowlist, rule("agent", "api.example.com"))
	if strings.Contains(h.ruleIDs(), "pushed") {
		t.Fatalf("an Allow was taken in agent-mcp: %s", h.ruleIDs())
	}
	p := h.srv.policy()
	if len(p.McpRuleIDs) != 0 || len(p.LoopbackPorts) != 0 {
		t.Fatalf("the MCP fields stayed: %+v %+v", p.McpRuleIDs, p.LoopbackPorts)
	}
	for _, host := range []string{"docs.example.com", "late.example.com", "mcp.example.com"} {
		if got := h.status(host); got != 200 {
			t.Fatalf("after leaving agent-mcp, %s: %d", host, got)
		}
	}
	if got := h.forward(mcpPort+1, mcpPost(policy.LoopbackName+":"+itoa(mcpPort+1))); got == 200 {
		t.Fatal("the forward stayed open after leaving agent-mcp")
	}
}

// A switch naming an MCP rule the policy does not hold ends the helper with
// the mode unchanged: the daemon's push fails and it fails closed.
func TestAgentMcpFailedSwitchStaysClosed(t *testing.T) {
	h := newHarness(t, allowlist(rule("agent", "api.example.com")))
	h.send(wire.SetMode{Mode: wire.ModeAgentMcp, AgentRules: []wire.Rule{rule("agent", "api.example.com")},
		McpRuleIDs: []string{"nothing"}, LoopbackPorts: []int{mcpPort}})
	if err := h.wait(); !errors.Is(err, ErrControlFrame) {
		t.Fatalf("Run: %v", err)
	}
	if p := h.srv.policy(); p.Mode != policy.ModeAllowlist || len(p.LoopbackPorts) != 0 {
		t.Fatalf("the policy changed: %+v", p)
	}
}

// Review of group 1, point a: leaving agent-mcp for any mode, open included,
// closes a stream to the Mac loopback forward that is still open.
func TestLeavingAgentMcpClosesTheLoopbackStreams(t *testing.T) {
	for _, mode := range []string{wire.ModeOpen, wire.ModeAllowlist, wire.ModeBlocked} {
		h := newHarness(t, agentMcpStart())
		c, _ := h.dial(policy.LoopbackName, mcpPort)
		br := bufio.NewReader(c)
		host := policy.LoopbackName + ":" + itoa(mcpPort)
		if resp := roundTrip(t, c, br, mcpPost(host)); resp.StatusCode != 200 {
			t.Fatalf("%s: the forward: %d", mode, resp.StatusCode)
		}
		h.switchedWith(mode, rule("agent", "api.example.com"))
		_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
		if !isClosed(br) {
			t.Fatalf("a stream to the Mac loopback stayed open after a switch to %s", mode)
		}
	}
}
