package sift

// CurrentRules returns the rules the smart level uses now, so a test can set its own with
// SetRules and put these back.
func CurrentRules() RuleFunc { return rules }
