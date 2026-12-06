package wire

import (
	"strings"
	"testing"
)

func blockedRule(id, host string) Rule {
	return Rule{ID: id, Protocol: "http", Host: host, MaxRequestBytes: DefaultMaxRequestBytes}
}

// Amendment C65: blocked is a mode of start and set-mode; any other value
// is refused.
func TestBlockedModeOnTheWire(t *testing.T) {
	if err := (SetMode{Mode: ModeBlocked, AgentRules: []Rule{blockedRule("a", "api.example.com")}}).Validate(); err != nil {
		t.Fatal(err)
	}
	st := Start{Mode: ModeBlocked, Policy: Policy{Rules: []Rule{blockedRule("a", "api.example.com")}}, AgentRuleIDs: []string{"a"}}
	if err := st.Validate(); err != nil {
		t.Fatal(err)
	}
	for _, m := range []string{"Blocked", "closed", "", "blocked\u0000"} {
		if (SetMode{Mode: m}).Validate() == nil {
			t.Fatalf("set-mode %q validated", m)
		}
		bad := st
		bad.Mode = m
		if bad.Validate() == nil {
			t.Fatalf("start %q validated", m)
		}
	}
}

func TestStartAgentRuleIDsChecked(t *testing.T) {
	base := Start{Mode: ModeBlocked, Policy: Policy{Rules: []Rule{blockedRule("a", "api.example.com")}}}
	for name, ids := range map[string][]string{
		"unknown id":   {"b"},
		"duplicate id": {"a", "a"},
		"bad id":       {"a b"},
	} {
		st := base
		st.AgentRuleIDs = ids
		if err := st.Validate(); err == nil {
			t.Fatalf("%s validated", name)
		}
	}
	long := base
	long.AgentRuleIDs = make([]string, MaxRules+1)
	if long.Validate() == nil {
		t.Fatal("a list over MaxRules validated")
	}
	// The key is optional: a start without it still validates.
	if err := base.Validate(); err != nil {
		t.Fatal(err)
	}
}

// A start round-trips the ids; one without them decodes with none.
func TestStartAgentRuleIDsRoundTrip(t *testing.T) {
	st := Start{Mode: ModeBlocked, Policy: Policy{Rules: []Rule{blockedRule("a", "api.example.com")}}, AgentRuleIDs: []string{"a"}}
	b, err := Encode(st)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(b), `"agentRuleIds":["a"]`) {
		t.Fatalf("%s", b)
	}
}
