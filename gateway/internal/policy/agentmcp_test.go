package policy

import "testing"

// Amendment C71: mode agent-mcp is blocked plus the MCP rules and the Mac
// loopback forwards of the run.
func agentMcpPolicy() Policy {
	p := blockedPolicy()
	p.Mode = ModeAgentMcp
	p.Rules = append(p.Rules, Rule{ID: "mcp-github", Host: "api.github.com", Methods: []string{"POST", "GET"}})
	p.McpRuleIDs = []string{"mcp-github"}
	p.LoopbackPorts = []int{3845}
	return p
}

func loopback(port int) Request {
	return Request{Scheme: "http", Host: LoopbackName, Port: port, Method: "POST", Path: "/mcp", BodyBytes: 10}
}

func TestAgentMcpAllowsTheAgentAndMcpRulesOnly(t *testing.T) {
	p := agentMcpPolicy()
	if d := Decide(p, get("api.anthropic.com")); !d.Allowed || d.RuleID != "agent-api" {
		t.Fatalf("the agent's host: %+v", d)
	}
	if d := Decide(p, get("api.github.com")); !d.Allowed || d.RuleID != "mcp-github" {
		t.Fatalf("the MCP host: %+v", d)
	}
	for _, host := range []string{"docs.example.com", "a.example.org", "live.example.net", "elsewhere.example.com"} {
		if d := Decide(p, get(host)); d.Allowed || d.Reason != ReasonNoRule {
			t.Fatalf("a host outside the MCP list, %s: %+v", host, d)
		}
	}
	// The MCP ids count only in agent-mcp: in mode blocked the MCP host is
	// refused.
	b := p
	b.Mode = ModeBlocked
	if d := Decide(b, get("api.github.com")); d.Allowed {
		t.Fatalf("an MCP rule in mode blocked: %+v", d)
	}
}

func TestTheLoopbackForwardTakesOnlyListedPlainHTTP(t *testing.T) {
	p := agentMcpPolicy()
	d := Decide(p, loopback(3845))
	if !d.Allowed || d.Reason != ReasonLoopback || d.RuleID != "mac-loopback-3845" || d.Host != LoopbackName {
		t.Fatalf("a listed port: %+v", d)
	}
	upper := loopback(3845)
	upper.Host = "MAC.Aviary.Internal"
	if d := Decide(p, upper); !d.Allowed {
		t.Fatalf("the name in capitals: %+v", d)
	}
	refused := map[string]Request{}
	refused["unlisted port"] = loopback(3846)
	tls := loopback(3845)
	tls.Scheme = "https"
	refused["https"] = tls
	ws := loopback(3845)
	ws.WebSocket = true
	refused["upgrade"] = ws
	connect := loopback(3845)
	connect.Method = "CONNECT"
	refused["CONNECT"] = connect
	big := loopback(3845)
	big.BodyBytes = DefaultMaxRequestBytes + 1
	refused["body over the limit"] = big
	bad := loopback(3845)
	bad.Path = "/a/../../etc"
	refused["bad path"] = bad
	for name, req := range refused {
		if d := Decide(p, req); d.Allowed {
			t.Fatalf("%s: %+v", name, d)
		}
	}
}

// No rule ever opens the loopback name: not a user rule that names it, not
// open mode, not another mode with ports listed.
func TestTheLoopbackNameIsClosedOutsideAgentMcp(t *testing.T) {
	rules := []Rule{
		{ID: "exact", Host: LoopbackName, Port: 3845, Methods: []string{"POST"}},
		{ID: "wild", Host: "*.aviary.internal", Port: 3845, Methods: []string{"POST"}},
	}
	for _, mode := range []Mode{ModeAllowlist, ModeOpen, ModeBlocked} {
		p := Policy{Mode: mode, Rules: rules, AgentRuleIDs: []string{"exact", "wild"}, LoopbackPorts: []int{3845}}
		if d := Decide(p, loopback(3845)); d.Allowed || d.Reason != ReasonLoopbackDenied {
			t.Fatalf("mode %s: %+v", mode, d)
		}
		if HostMayBeAllowed(p, "http", LoopbackName, 3845) {
			t.Fatalf("mode %s: HostMayBeAllowed", mode)
		}
		if HostNamed(p, LoopbackName) {
			t.Fatalf("mode %s: HostNamed", mode)
		}
	}
	// In agent-mcp a rule for the name adds nothing: only the listed port.
	p := agentMcpPolicy()
	p.Rules = append(p.Rules, rules...)
	p.McpRuleIDs = append(p.McpRuleIDs, "exact", "wild")
	p.LoopbackPorts = []int{9999}
	if d := Decide(p, loopback(3845)); d.Allowed {
		t.Fatalf("a rule for the loopback name opened a port: %+v", d)
	}
	// A deny entry closes the forward too.
	p = agentMcpPolicy()
	p.Deny = []string{"*.aviary.internal"}
	if d := Decide(p, loopback(3845)); d.Allowed || d.Reason != ReasonDenied {
		t.Fatalf("deny: %+v", d)
	}
}

func TestAgentMcpHostChecks(t *testing.T) {
	p := agentMcpPolicy()
	if !HostMayBeAllowed(p, "http", LoopbackName, 3845) || HostMayBeAllowed(p, "http", LoopbackName, 3846) ||
		HostMayBeAllowed(p, "https", LoopbackName, 3845) {
		t.Fatal("HostMayBeAllowed for the loopback name")
	}
	if !HostMayBeAllowed(p, "https", "api.github.com", 443) || HostMayBeAllowed(p, "https", "docs.example.com", 443) {
		t.Fatal("HostMayBeAllowed for rule hosts")
	}
	if !HostNamed(p, LoopbackName) || !HostNamed(p, "api.github.com") || HostNamed(p, "docs.example.com") {
		t.Fatal("HostNamed")
	}
	p.LoopbackPorts = nil
	if HostNamed(p, LoopbackName) {
		t.Fatal("HostNamed without a forwarded port")
	}
	if d := Decide(p, loopback(3845)); d.Allowed {
		t.Fatalf("no port listed: %+v", d)
	}
}

func TestAgentMcpWithoutIDsAllowsNothing(t *testing.T) {
	p := agentMcpPolicy()
	p.AgentRuleIDs, p.McpRuleIDs = nil, nil
	for _, host := range []string{"api.anthropic.com", "api.github.com"} {
		if d := Decide(p, get(host)); d.Allowed {
			t.Fatalf("%s: %+v", host, d)
		}
	}
}

func TestValidateLoopbackPorts(t *testing.T) {
	for _, ports := range [][]int{{0}, {65536}, {80, 80}, make([]int, MaxLoopbackPorts+1)} {
		p := agentMcpPolicy()
		p.LoopbackPorts = ports
		if len(Validate(p)) == 0 {
			t.Fatalf("%v accepted", ports)
		}
	}
	if errs := Validate(agentMcpPolicy()); len(errs) != 0 {
		t.Fatal(errs)
	}
}
