package inject

import (
	"context"
	"errors"
	"net"
	"strings"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/netcheck"
	"gitlab.com/koushamad/aviary/gateway/internal/proxy"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// Tests of the fixes for review 3 of the bypass list.

// A-L2: a bypass whose dial fails is recorded once, by av-injector, as a
// failed connection (metadata only, reset), never as blocked by the policy.
func TestBypassDialFailureIsNotBlocked(t *testing.T) {
	fail := func(context.Context, *netcheck.Guard, string, string) (net.Conn, error) {
		return nil, errors.New("connection refused")
	}
	e := newEnv(t, nil, envOptions{dial: fail})
	e.startBypass(wire.ModeOpen, []string{"*.example.test"}, nil)
	if out := doBypass(e, bypassHeader(apiHost, 443), "hello"); out != string(proxy.BypassRefused) {
		t.Fatalf("answer %q", out)
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	cs := e.connections()
	if len(cs) != 1 {
		t.Fatalf("records %+v", cs)
	}
	c := cs[0]
	if c.Visibility != wire.VisibilityMetadataOnly || c.Status != wire.StatusReset || c.Reason != ReasonUpstreamDial {
		t.Fatalf("record %+v", c)
	}
}

// waitRule waits until the live policy holds a rule with id.
func (e *env) waitRule(id string) {
	e.t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		for _, r := range e.srv.st.Load().pol.Rules {
			if r.ID == id {
				return
			}
		}
		time.Sleep(2 * time.Millisecond)
	}
	e.t.Fatalf("rule %s never taken", id)
}

// A-L3: an allow-rule with a limit for a host of the bypass list is refused,
// as in av-proxy; a host-wide one is taken.
func TestBypassAllowRuleWithLimitsRefused(t *testing.T) {
	e := newEnv(t, nil, envOptions{})
	e.startBypass(wire.ModeOpen, []string{"*.bypass.test"}, nil)
	e.send(wire.AllowRule{Rule: plainRule("methods", "a.bypass.test")})
	e.send(wire.AllowRule{Rule: wire.Rule{ID: "schema", Protocol: "http", Host: "*.bypass.test", Schema: "s1",
		MaxRequestBytes: wire.DefaultMaxRequestBytes}})
	e.send(wire.AllowRule{Rule: wire.Rule{ID: "wide", Protocol: "http", Host: "a.bypass.test",
		MaxRequestBytes: wire.DefaultMaxRequestBytes}})
	e.waitRule("wide")
	for _, r := range e.srv.st.Load().pol.Rules {
		if r.ID == "methods" || r.ID == "schema" {
			t.Errorf("rule %s taken", r.ID)
		}
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(e.logs.Bytes()), "a bypassed host is not inspected") {
		t.Fatal("no refusal in the log")
	}
}

// A-M1: a set-mode whose agent rules carry a limit for a host of the list
// is refused.
func TestBypassSetModeWithLimitedAgentRuleRefused(t *testing.T) {
	e := newEnv(t, nil, envOptions{})
	e.startBypass(wire.ModeOpen, []string{"*.bypass.test"}, nil)
	e.send(wire.SetMode{Mode: wire.ModeAllowlist, AgentRules: []wire.Rule{plainRule("agent", "a.bypass.test")}})
	err := e.wait()
	if err == nil || !strings.Contains(err.Error(), "a bypassed host is not inspected") {
		t.Fatalf("run ended with %v", err)
	}
}
