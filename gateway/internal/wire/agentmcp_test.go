package wire

import (
	"strings"
	"testing"
)

func mcpStart() Start {
	return Start{Mode: ModeAgentMcp, Policy: Policy{Rules: []Rule{
		blockedRule("a", "api.example.com"), blockedRule("m", "mcp.example.com"),
	}}, AgentRuleIDs: []string{"a"}, McpRuleIDs: []string{"m"}, LoopbackPorts: []int{3845, 8080}}
}

// Amendment C71: agent-mcp is a mode of start and set-mode, with MCP rule ids
// and loopback ports.
func TestAgentMcpModeOnTheWire(t *testing.T) {
	if err := mcpStart().Validate(); err != nil {
		t.Fatal(err)
	}
	sm := SetMode{Mode: ModeAgentMcp, AgentRules: []Rule{}, McpRuleIDs: []string{"m"}, LoopbackPorts: []int{3845}}
	if err := sm.Validate(); err != nil {
		t.Fatal(err)
	}
	b, err := Encode(mcpStart())
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(b), `"mcpRuleIds":["m"]`) || !strings.Contains(string(b), `"loopbackPorts":[3845,8080]`) {
		t.Fatalf("%s", b)
	}
	for _, m := range []string{"agent_mcp", "Agent-MCP", "mcp"} {
		if (SetMode{Mode: m}).Validate() == nil {
			t.Fatalf("set-mode %q validated", m)
		}
	}
}

func TestAgentMcpFieldsAreRefused(t *testing.T) {
	cases := map[string]func(*Start){
		"ids outside agent-mcp":   func(s *Start) { s.Mode = ModeBlocked; s.LoopbackPorts = nil },
		"ports outside agent-mcp": func(s *Start) { s.Mode = ModeAllowlist; s.McpRuleIDs = nil },
		"unknown id":              func(s *Start) { s.McpRuleIDs = []string{"x"} },
		"duplicate id":            func(s *Start) { s.McpRuleIDs = []string{"m", "m"} },
		"port 0":                  func(s *Start) { s.LoopbackPorts = []int{0} },
		"port 65536":              func(s *Start) { s.LoopbackPorts = []int{65536} },
		"negative port":           func(s *Start) { s.LoopbackPorts = []int{-1} },
		"duplicate port":          func(s *Start) { s.LoopbackPorts = []int{80, 80} },
		"too many ports": func(s *Start) {
			s.LoopbackPorts = nil
			for i := 1; i <= MaxLoopbackPorts+1; i++ {
				s.LoopbackPorts = append(s.LoopbackPorts, i)
			}
		},
	}
	for name, change := range cases {
		st := mcpStart()
		change(&st)
		if st.Validate() == nil {
			t.Fatalf("start, %s: validated", name)
		}
	}
	for name, sm := range map[string]SetMode{
		"ids in open":    {Mode: ModeOpen, McpRuleIDs: []string{"m"}},
		"ports in open":  {Mode: ModeOpen, LoopbackPorts: []int{80}},
		"ports blocked":  {Mode: ModeBlocked, LoopbackPorts: []int{80}},
		"bad port":       {Mode: ModeAgentMcp, LoopbackPorts: []int{70000}},
		"bad id":         {Mode: ModeAgentMcp, McpRuleIDs: []string{"a b"}},
		"duplicate port": {Mode: ModeAgentMcp, LoopbackPorts: []int{1, 1}},
	} {
		if sm.Validate() == nil {
			t.Fatalf("set-mode, %s: validated", name)
		}
	}
}
