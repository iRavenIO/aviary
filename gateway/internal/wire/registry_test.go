package wire

import (
	"encoding/json"
	"testing"
)

// Negative (task K2): the registry forward's rule id and name are reserved
// wherever a rule crosses the wire.
func TestRegistryRuleReserved(t *testing.T) {
	for _, r := range []Rule{
		blockedRule("mac-registry", "api.example.com"),
		blockedRule("mac-registry-2", "api.example.com"),
		blockedRule("ok", "registry.aviary.internal"),
		blockedRule("ok", "*.aviary.internal"),
	} {
		if (AllowRule{Rule: r}).Validate() == nil {
			t.Errorf("allow-rule took %s %s", r.ID, r.Host)
		}
		if (SetMode{Mode: ModeAllowlist, AgentRules: []Rule{r}}).Validate() == nil {
			t.Errorf("set-mode took %s %s", r.ID, r.Host)
		}
		st := mcpStart()
		st.Policy.Rules = append(st.Policy.Rules, r)
		if st.Validate() == nil {
			t.Errorf("start took %s %s", r.ID, r.Host)
		}
	}
	if err := blockedRule("mac-reg", "mac.aviary.internal").Validate(); err != nil {
		t.Fatalf("an unrelated rule was refused: %v", err)
	}
}

// The registry port rides the start message; 0 or absent is off, a system
// port or a value out of range is refused.
func TestRegistryPortOnStart(t *testing.T) {
	for _, port := range []int{0, 1024, 5000, 65535} {
		st := mcpStart()
		st.RegistryPort = port
		if err := st.Validate(); err != nil {
			t.Fatalf("port %d: %v", port, err)
		}
	}
	for _, port := range []int{-1, 1, 80, 1023, 65536} {
		st := mcpStart()
		st.RegistryPort = port
		if st.Validate() == nil {
			t.Fatalf("start took registry port %d", port)
		}
	}
	// Review of K2, S2: never also a loopback port.
	st := mcpStart()
	st.RegistryPort = st.LoopbackPorts[0]
	if st.Validate() == nil {
		t.Fatal("start took a registry port that is also a loopback port")
	}
	b, err := json.Marshal(Start{Mode: ModeOpen, RegistryPort: 5000})
	if err != nil {
		t.Fatal(err)
	}
	var back Start
	if err := json.Unmarshal(b, &back); err != nil || back.RegistryPort != 5000 {
		t.Fatalf("round trip %s: %v %d", b, err, back.RegistryPort)
	}
}
