package policy

import "testing"

// SSH needs a rule that writes port 22 and sets no limit.
func TestSSHNamed(t *testing.T) {
	limit := func(n int64) *int64 { return &n }
	base := Rule{ID: "git", Protocol: ProtocolHTTP, Host: "git.example.com", Port: 22}
	with := func(f func(*Rule)) Rule {
		r := base
		f(&r)
		return r
	}
	for name, tc := range map[string]struct {
		rule Rule
		want bool
	}{
		"port 22":       {base, true},
		"default limit": {with(func(r *Rule) { r.MaxRequestBytes = limit(DefaultMaxRequestBytes) }), true},
		"wildcard":      {with(func(r *Rule) { r.Host = "*.example.com" }), true},
		"no port":       {with(func(r *Rule) { r.Port = 0 }), false},
		"port 443":      {with(func(r *Rule) { r.Port = 443 }), false},
		"other host":    {with(func(r *Rule) { r.Host = "other.example.com" }), false},
		"protocol tcp":  {with(func(r *Rule) { r.Protocol = ProtocolTCP }), false},
		"methods":       {with(func(r *Rule) { r.Methods = []string{"GET"} }), false},
		"paths":         {with(func(r *Rule) { r.Paths = []string{"/a"} }), false},
		"credential":    {with(func(r *Rule) { r.Credential = "slot" }), false},
		"schema":        {with(func(r *Rule) { r.Schema = "s" }), false},
		"websocket":     {with(func(r *Rule) { r.WebSocket = true }), false},
		"body limit":    {with(func(r *Rule) { r.MaxRequestBytes = limit(10) }), false},
	} {
		p := Policy{Mode: ModeAllowlist, Rules: []Rule{tc.rule}}
		if got := SSHNamed(p, "git.example.com"); got != tc.want {
			t.Errorf("%s: %v, want %v", name, got, tc.want)
		}
	}
	p := Policy{Mode: ModeAllowlist, Rules: []Rule{base}, Deny: []string{"git.example.com"}}
	if SSHNamed(p, "git.example.com") {
		t.Error("a denied host is named")
	}
}
