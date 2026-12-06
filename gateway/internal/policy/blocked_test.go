package policy

import "testing"

// Amendment C65: mode blocked lets only the agent's own rules match.
func blockedPolicy() Policy {
	return Policy{
		Mode: ModeBlocked,
		Rules: []Rule{
			{ID: "agent-api", Host: "api.anthropic.com", Methods: []string{"POST", "GET"}},
			{ID: "user-docs", Host: "docs.example.com"},
			{ID: "project-wild", Host: "*.example.org"},
			{ID: "allowed-live", Host: "live.example.net"},
		},
		AgentRuleIDs: []string{"agent-api"},
	}
}

func get(host string) Request {
	return Request{Scheme: "https", Host: host, Port: 443, Method: "GET", Path: "/"}
}

func TestBlockedAllowsOnlyTheAgentRules(t *testing.T) {
	p := blockedPolicy()
	if d := Decide(p, get("api.anthropic.com")); !d.Allowed || d.RuleID != "agent-api" {
		t.Fatalf("the agent's host: %+v", d)
	}
	for _, host := range []string{"docs.example.com", "a.example.org", "live.example.net", "elsewhere.example.com"} {
		if d := Decide(p, get(host)); d.Allowed || d.Reason != ReasonNoRule {
			t.Fatalf("%s: %+v, want refused", host, d)
		}
	}
	// CONNECT is refused in every mode, also to the agent's host.
	c := get("api.anthropic.com")
	c.Method = "CONNECT"
	if d := Decide(p, c); d.Allowed || d.Reason != ReasonConnect {
		t.Fatalf("CONNECT: %+v", d)
	}
	// A direct address is refused, as in allowlist mode.
	if d := Decide(p, get("93.184.216.34")); d.Allowed {
		t.Fatalf("direct address: %+v", d)
	}
}

func TestBlockedWithoutAgentIDsAllowsNothing(t *testing.T) {
	p := blockedPolicy()
	p.AgentRuleIDs = nil
	if d := Decide(p, get("api.anthropic.com")); d.Allowed {
		t.Fatalf("a blocked policy with no agent ids let a request through: %+v", d)
	}
	if HostMayBeAllowed(p, "https", "api.anthropic.com", 443) || HostNamed(p, "api.anthropic.com") {
		t.Fatal("a blocked policy with no agent ids names a host")
	}
}

// An id in AgentRuleIDs that no rule has adds nothing.
func TestBlockedUnknownAgentIDAddsNothing(t *testing.T) {
	p := blockedPolicy()
	p.AgentRuleIDs = []string{"agent-api", "no-such-rule"}
	if d := Decide(p, get("docs.example.com")); d.Allowed {
		t.Fatalf("%+v", d)
	}
}

func TestBlockedHostMayBeAllowedAndHostNamed(t *testing.T) {
	p := blockedPolicy()
	if !HostMayBeAllowed(p, "https", "api.anthropic.com", 443) || !HostNamed(p, "api.anthropic.com") {
		t.Fatal("the agent's host is not allowed")
	}
	for _, host := range []string{"docs.example.com", "x.example.org", "live.example.net"} {
		if HostMayBeAllowed(p, "https", host, 443) || HostNamed(p, host) {
			t.Fatalf("%s may be allowed while blocked", host)
		}
	}
	if HostNamed(p, "10.0.0.1") || HostNamed(Policy{Mode: "closed"}, "api.anthropic.com") {
		t.Fatal("an address or an unknown mode names a host")
	}
}

// Leaving blocked restores the rules that were in force before: they were
// never taken out of the policy.
func TestLeavingBlockedRestoresTheRules(t *testing.T) {
	p := blockedPolicy()
	p.Mode = ModeAllowlist
	for _, host := range []string{"api.anthropic.com", "docs.example.com", "a.example.org", "live.example.net"} {
		if d := Decide(p, get(host)); !d.Allowed {
			t.Fatalf("%s after leaving blocked: %+v", host, d)
		}
	}
	p.Mode = ModeOpen
	if d := Decide(p, get("elsewhere.example.com")); !d.Allowed {
		t.Fatalf("open: %+v", d)
	}
}

func TestUnknownModeIsRefused(t *testing.T) {
	for _, m := range []Mode{"", "Blocked", "closed", "blocked ", "none"} {
		p := blockedPolicy()
		p.Mode = m
		if d := Decide(p, get("api.anthropic.com")); d.Allowed || d.Reason != ReasonInvalidMode {
			t.Fatalf("mode %q: %+v", m, d)
		}
		if len(Validate(p)) == 0 {
			t.Fatalf("mode %q validated", m)
		}
	}
	if errs := Validate(blockedPolicy()); len(errs) != 0 {
		t.Fatalf("blocked: %v", errs)
	}
}

// Effective does not change the policy it is given.
func TestEffectiveLeavesThePolicy(t *testing.T) {
	p := blockedPolicy()
	e := p.Effective()
	if len(e.Rules) != 1 || e.Mode != ModeAllowlist || len(p.Rules) != 4 || p.Mode != ModeBlocked {
		t.Fatalf("effective %+v, policy %+v", e, p)
	}
}
