package wire

import "testing"

// Review of group 1, point b: a rule id with the loopback forward's prefix is
// refused wherever a rule crosses the wire.
func TestLoopbackRulePrefixIsReserved(t *testing.T) {
	r := blockedRule("mac-loopback-3845", "api.example.com")
	if (AllowRule{Rule: r}).Validate() == nil {
		t.Fatal("allow-rule took a reserved id")
	}
	if (SetMode{Mode: ModeAllowlist, AgentRules: []Rule{r}}).Validate() == nil {
		t.Fatal("set-mode took a reserved id")
	}
	st := mcpStart()
	st.Policy.Rules = append(st.Policy.Rules, r)
	if st.Validate() == nil {
		t.Fatal("start took a reserved id")
	}
	if blockedRule("mac-loop", "api.example.com").Validate() != nil {
		t.Fatal("an id that only shares a part of the prefix was refused")
	}
}

// Review of group 1, point d: a loopback port below 1024 is refused.
func TestLoopbackSystemPortsAreRefused(t *testing.T) {
	for _, port := range []int{1, 22, 80, 443, 1023} {
		st := mcpStart()
		st.LoopbackPorts = []int{port}
		if st.Validate() == nil {
			t.Fatalf("start took loopback port %d", port)
		}
		sm := SetMode{Mode: ModeAgentMcp, AgentRules: []Rule{}, McpRuleIDs: []string{"m"}, LoopbackPorts: []int{port}}
		if sm.Validate() == nil {
			t.Fatalf("set-mode took loopback port %d", port)
		}
	}
	st := mcpStart()
	st.LoopbackPorts = []int{1024}
	if err := st.Validate(); err != nil {
		t.Fatalf("port 1024: %v", err)
	}
}
