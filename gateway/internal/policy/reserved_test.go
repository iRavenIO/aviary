package policy

import "testing"

// Review of group 1, points b and d.
func TestValidateRefusesReservedIDsAndSystemPorts(t *testing.T) {
	p := Policy{Mode: ModeAgentMcp, Rules: []Rule{{ID: LoopbackRuleID(3845), Host: "api.example.com", Protocol: ProtocolHTTP}}}
	if len(Validate(p)) == 0 {
		t.Fatal("a rule with a reserved id validated")
	}
	p = Policy{Mode: ModeAgentMcp, LoopbackPorts: []int{80}}
	if len(Validate(p)) == 0 {
		t.Fatal("loopback port 80 validated")
	}
	p = Policy{Mode: ModeAgentMcp, LoopbackPorts: []int{MinLoopbackPort}}
	if errs := Validate(p); len(errs) != 0 {
		t.Fatalf("port %d: %v", MinLoopbackPort, errs)
	}
}
