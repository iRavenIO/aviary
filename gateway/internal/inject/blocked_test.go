package inject

import (
	"strings"
	"testing"

	"gitlab.com/koushamad/aviary/gateway/internal/proxy"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// Amendment C65: in mode blocked av-injector decides again with only the
// agent's own rules, refuses an Allow and every bypass stream.
func TestBlockedInjectorOnlyTheAgentsRule(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	agent := testStart(wire.ModeAllowlist).Policy.Rules[0]
	plainReq := "GET / HTTP/1.1\r\nhost: " + plainHost + "\r\n\r\n"
	e.do(header("https", plainHost, 443, ruleOpen, ""), plainReq)
	if e.up.dialCount() != 1 {
		t.Fatalf("allowlist, a user rule: dials %d", e.up.dialCount())
	}
	e.switchedWith(wire.ModeBlocked, agent)
	out := e.do(header("https", plainHost, 443, ruleOpen, ""), plainReq)
	if e.up.dialCount() != 1 || status(t, out) == 200 {
		t.Fatalf("blocked, a user rule's host was let through: dials %d, %q", e.up.dialCount(), out)
	}
	if got := status(t, e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)); got != 200 {
		t.Fatalf("blocked, the agent's host: %d", got)
	}
	e.send(wire.AllowRule{Rule: wire.Rule{ID: "pushed", Protocol: "http", Host: "pushed.example.test", MaxRequestBytes: 1 << 20}})
	e.switchedWith(wire.ModeAllowlist, agent)
	if strings.Contains(e.ruleIDs(), "pushed") || !strings.Contains(string(e.logs.Bytes()), "the network mode is blocked") {
		t.Fatalf("an Allow was taken while blocked: %s", e.ruleIDs())
	}
	e.do(header("https", plainHost, 443, ruleOpen, ""), plainReq)
	if e.up.dialCount() != 3 {
		t.Fatalf("leaving blocked did not restore the user rule: dials %d", e.up.dialCount())
	}
}

func TestBlockedInjectorRefusesBypass(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.startBypass(wire.ModeAllowlist, []string{apiHost}, nil)
	agent := e.srv.st.Load().pol.Rules[0]
	e.switchedWith(wire.ModeBlocked, wire.Rule{ID: agent.ID, Protocol: "http", Host: agent.Host, MaxRequestBytes: wire.DefaultMaxRequestBytes})
	if out := doBypass(e, bypassHeader(apiHost, 443), "hello"); out != string(proxy.BypassRefused) {
		t.Fatalf("a bypass stream while blocked: %q", out)
	}
}
