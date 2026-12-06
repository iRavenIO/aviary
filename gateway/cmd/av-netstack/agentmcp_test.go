package main

import (
	"testing"

	"gitlab.com/koushamad/aviary/gateway/internal/dnsgate"
	"gitlab.com/koushamad/aviary/gateway/internal/policy"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// Amendment C71: in mode agent-mcp the DNS answers the agent's names, the
// names of the MCP rules and the loopback name, and nothing else.
func TestAgentMcpModeLimitsTheDNS(t *testing.T) {
	start := wire.Start{Mode: wire.ModeAgentMcp, Policy: wire.Policy{Rules: []wire.Rule{
		blockedRule("agent", "api.anthropic.com"), blockedRule("mcp", "api.github.com"),
		blockedRule("user", "docs.example.com"),
	}}, AgentRuleIDs: []string{"agent"}, McpRuleIDs: []string{"mcp"}, LoopbackPorts: []int{3845}}
	if err := start.Validate(); err != nil {
		t.Fatal(err)
	}
	g := dnsgate.New(nil)
	names := startPolicy(start)
	restrictNames(g, start.Mode, names)
	for _, name := range []string{"api.anthropic.com.", "api.github.com.", policy.LoopbackName + "."} {
		if o := g.Answer(aQuery(t, name), dnsgate.UDP); o.Refused {
			t.Fatalf("%s at an agent-mcp start: %+v", name, o)
		}
	}
	if o := g.Answer(aQuery(t, "docs.example.com."), dnsgate.UDP); !o.Refused {
		t.Fatalf("a user rule's name at an agent-mcp start: %+v", o)
	}

	// Leaving the mode lifts the limit; a switch back names the MCP rules by
	// id, and their hosts come from the start rules.
	agent := []wire.Rule{blockedRule("agent", "api.anthropic.com")}
	runControlFrom(t, g, names, wire.SetMode{Mode: wire.ModeBlocked, AgentRules: agent})
	for _, name := range []string{"api.github.com.", policy.LoopbackName + "."} {
		if o := g.Answer(aQuery(t, name), dnsgate.UDP); !o.Refused {
			t.Fatalf("%s after a switch to blocked: %+v", name, o)
		}
	}
	runControlFrom(t, g, names, wire.SetMode{Mode: wire.ModeAgentMcp, AgentRules: agent, McpRuleIDs: []string{"mcp"}})
	if o := g.Answer(aQuery(t, "api.github.com."), dnsgate.UDP); o.Refused {
		t.Fatalf("the MCP name after a switch to agent-mcp: %+v", o)
	}
	// No forwarded port: the loopback name is not answered.
	if o := g.Answer(aQuery(t, policy.LoopbackName+"."), dnsgate.UDP); !o.Refused {
		t.Fatalf("the loopback name without a port: %+v", o)
	}
	if o := g.Answer(aQuery(t, "docs.example.com."), dnsgate.UDP); !o.Refused {
		t.Fatalf("a user rule's name after a switch to agent-mcp: %+v", o)
	}
	runControlFrom(t, g, names, wire.SetMode{Mode: wire.ModeAllowlist, AgentRules: agent})
	if o := g.Answer(aQuery(t, "docs.example.com."), dnsgate.UDP); o.Refused {
		t.Fatalf("after leaving agent-mcp: %+v", o)
	}
}

// An MCP id that names no start rule names no host for the DNS.
func TestAgentMcpUnknownIDNamesNoHost(t *testing.T) {
	g := dnsgate.New(nil)
	start := policy.Policy{Rules: []policy.Rule{{ID: "user", Host: "docs.example.com"}}}
	runControlFrom(t, g, start, wire.SetMode{Mode: wire.ModeAgentMcp, McpRuleIDs: []string{"other"}})
	if o := g.Answer(aQuery(t, "docs.example.com."), dnsgate.UDP); !o.Refused {
		t.Fatalf("%+v", o)
	}
}
