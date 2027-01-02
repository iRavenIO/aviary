package wire

// SetRules puts a mode, all rules and the deny list in the place of those in force, in one step. Only the keeper of a pod
// sends it: a person changed what a live run may reach. What is not in it stays as the start message said. A rule that
// names a credential may only send it to the host that it had at the start.
type SetRules struct {
	// Number is from 1 up. The helper answers with a RulesSet of the same number once the rules are in force.
	Number uint64   `json:"number"`
	Mode   string   `json:"mode"`
	Rules  []Rule   `json:"rules"`
	Deny   []string `json:"deny"`
}

// Type returns TypeSetRules.
func (SetRules) Type() Type { return TypeSetRules }

// Validate checks the message.
func (m SetRules) Validate() error {
	if m.Number == 0 {
		return invalid("number", "zero")
	}
	if err := checkCount("number", m.Number); err != nil {
		return err
	}
	if err := oneOf("mode", m.Mode, ModeAllowlist, ModeBlocked); err != nil {
		return err
	}
	return Policy{Rules: m.Rules, Deny: m.Deny}.validate("policy")
}

// wireBody sends empty lists as [] because the decoder refuses null.
func (m SetRules) wireBody() any {
	m.Rules, m.Deny = nonNil(m.Rules), nonNil(m.Deny)
	return m
}

// RulesSet says that the rules of the SetRules with this number are in force, and that each open stream which they do not
// let through is closed.
type RulesSet struct {
	Number uint64 `json:"number"`
}

// Type returns TypeRulesSet.
func (RulesSet) Type() Type { return TypeRulesSet }

// Validate checks the record.
func (m RulesSet) Validate() error {
	if m.Number == 0 {
		return invalid("number", "zero")
	}
	return checkCount("number", m.Number)
}

func (m RulesSet) wireBody() any { return m }
