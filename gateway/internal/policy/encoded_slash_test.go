package policy

import "testing"

// A path with an encoded slash is judged under both readings,
// one segment and two, and passes only when the same rule allows both.

func TestEncodedSlashNoPathRule(t *testing.T) {
	open := Policy{Mode: ModeOpen}
	npm := allowlist(Rule{ID: "npm", Host: "registry.npmjs.org"})
	for _, path := range []string{"/@jest%2fcore", "/@jest%2Fcore", "/@types%2fnode?write=true", "/a%2fb%2Fc/d"} {
		if d := Decide(open, req("GET", "registry.npmjs.org", path)); !d.Allowed || d.Reason != ReasonOpenMode {
			t.Errorf("open %q: %+v", path, d)
		}
		if d := Decide(npm, req("GET", "registry.npmjs.org", path)); !d.Allowed || d.RuleID != "npm" {
			t.Errorf("allowlist %q: %+v", path, d)
		}
	}
	d := Decide(open, req("GET", "registry.npmjs.org", "/@jest%2fcore"))
	if d.Path != "/@jest%2Fcore" {
		t.Errorf("the record hides the encoding: %q", d.Path)
	}
	// No rule for the host, and an always-blocked host, stay blocked.
	if d := Decide(npm, req("GET", "e.com", "/@jest%2fcore")); d.Allowed || d.Reason != ReasonNoRule {
		t.Errorf("no rule: %+v", d)
	}
	open.Deny = []string{"registry.npmjs.org"}
	if d := Decide(open, req("GET", "registry.npmjs.org", "/@jest%2fcore")); d.Allowed || d.Reason != ReasonDenied {
		t.Errorf("deny: %+v", d)
	}
}

func TestEncodedSlashPathRules(t *testing.T) {
	for _, c := range []struct {
		paths   []string
		path    string
		allowed bool
	}{
		// Both readings match.
		{[]string{"/**"}, "/@jest%2fcore", true},
		{[]string{"/public/**"}, "/public/x%2Fy", true},
		{[]string{"/*", "/*/*"}, "/@jest%2fcore", true},
		{[]string{"/@jest%2Fcore", "/@jest/core"}, "/@jest%2fcore", true},
		// Only the one-segment reading matches.
		{[]string{"/*"}, "/a%2fb", false},
		{[]string{"/public/*"}, "/public/x%2fadmin", false},
		{[]string{"/@jest%2Fcore"}, "/@jest%2fcore", false},
		// Only the split reading matches.
		{[]string{"/@jest/core"}, "/@jest%2fcore", false},
		{[]string{"/@jest/**"}, "/@jest%2Fcore", false},
		{[]string{"/public/**"}, "/public%2Fx", false},
		// A literal has one spelling and is not decoded.
		{[]string{"/@jest%2fcore", "/@jest/core"}, "/@jest%2fcore", false},
		// A pattern with the encoding does not open the plain path.
		{[]string{"/a%2Fb"}, "/a/b", false},
	} {
		p := allowlist(Rule{ID: "r", Host: "e.com", Paths: c.paths})
		if d := Decide(p, req("GET", "e.com", c.path)); d.Allowed != c.allowed {
			t.Errorf("%v %q: %+v", c.paths, c.path, d)
		}
	}
}

func TestEncodedSlashHiddenStepsRefused(t *testing.T) {
	bad := []string{
		"/a%2f..%2fb", "/a%2F..%2Fb", "/a%2f..%2Fb", "/a%2F%2e%2E%2fb", "/a%2f.%2e", "/a%2f.", "/..%2fb",
		"/.%2fb", "/x/..%2f..%2fb", "/a%2f%2fb", "/a%2F%2fb", "/%2fetc", "/%2f", "/a%2f", "/a%2f/b", "/a/%2fb",
		"/a%252fb", "/a%252Fb", "/a%25%32%66b", "/a%2%66b", "/a%5cb", "/a%5Cb", "/a%2f%5cb", "/a%2f..%5cb",
		"/a%2f;b", "/a%2f%3bb", "/a%2f%00", "/a%2f%0ab", "/%c3%2f%a9", "/a%c0%afb", "/a%2",
	}
	for _, p := range []Policy{
		{Mode: ModeOpen},
		allowlist(Rule{ID: "all", Host: "e.com"}),
		allowlist(Rule{ID: "any", Host: "e.com", Paths: []string{"/**"}}),
	} {
		for _, path := range bad {
			if d := Decide(p, req("GET", "e.com", path)); d.Allowed || d.Reason != ReasonBadPath {
				t.Errorf("%s %q: %+v", p.Mode, path, d)
			}
			if _, err := CheckTarget(path); err == nil {
				t.Errorf("CheckTarget accepted %q", path)
			}
		}
	}
}

// Another rule, another body limit, another credential, or in open mode the
// skipped check of a guarded rule: a difference between the readings is a
// refusal, whichever reading is the stricter one.
func TestEncodedSlashReadingsDiffer(t *testing.T) {
	small := int64(10)
	for name, rules := range map[string][]Rule{
		"two rules":         {{ID: "one", Host: "e.com", Paths: []string{"/*"}}, {ID: "two", Host: "e.com", Paths: []string{"/*/*"}}},
		"limit, split":      {{ID: "s", Host: "e.com", Paths: []string{"/a/b"}, MaxRequestBytes: &small}, {ID: "all", Host: "e.com"}},
		"limit, whole":      {{ID: "s", Host: "e.com", Paths: []string{"/*"}, MaxRequestBytes: &small}, {ID: "all", Host: "e.com"}},
		"credential, split": {{ID: "k", Host: "e.com", Paths: []string{"/a/b"}, Credential: "k"}, {ID: "all", Host: "e.com"}},
		"credential, whole": {{ID: "k", Host: "e.com", Paths: []string{"/*"}, Credential: "k"}, {ID: "all", Host: "e.com"}},
		"schema only":       {{ID: "m", Host: "e.com", Paths: []string{"/a/b"}, Schema: "x"}},
		"credential only":   {{ID: "k", Host: "e.com", Paths: []string{"/*"}, Credential: "k"}},
	} {
		for _, mode := range []Mode{ModeAllowlist, ModeOpen} {
			p := Policy{Mode: mode, Rules: rules}
			for _, path := range []string{"/a%2fb", "/a%2Fb"} {
				if d := Decide(p, req("GET", "e.com", path)); d.Allowed {
					t.Errorf("%s %s %q: %+v", name, mode, path, d)
				}
			}
		}
	}
	// Open mode with a plain path rule: one reading is the rule's, one is not.
	p := Policy{Mode: ModeOpen, Rules: []Rule{{ID: "r", Host: "e.com", Paths: []string{"/a/b"}}}}
	d := Decide(p, req("GET", "e.com", "/a%2fb"))
	if d.Allowed || d.Reason != ReasonBadPath || d.Path != "/a%2Fb" || d.Host != "e.com" {
		t.Errorf("open mode: %+v", d)
	}
	if d := Decide(p, req("GET", "e.com", "/c%2fd")); !d.Allowed {
		t.Errorf("no reading is the rule's: %+v", d)
	}
	// A credential rule with no paths covers both readings.
	p = allowlist(Rule{ID: "k", Host: "e.com", Credential: "k"})
	if d := Decide(p, req("GET", "e.com", "/a%2fb")); !d.Allowed || d.Credential != "k" {
		t.Errorf("credential rule with no paths: %+v", d)
	}
}

// The Mac forwards keep the strict reading: they have no path rule to compare.
func TestEncodedSlashMacForwardsRefused(t *testing.T) {
	p := Policy{Mode: ModeAgentMcp, LoopbackPorts: []int{8931}}
	r := Request{Scheme: "http", Host: LoopbackName, Port: 8931, Method: "GET", Path: "/a/b"}
	if d := Decide(p, r); !d.Allowed {
		t.Fatalf("plain loopback path: %+v", d)
	}
	r.Path = "/a%2fb"
	if d := Decide(p, r); d.Allowed || d.Reason != ReasonBadPath {
		t.Errorf("loopback: %+v", d)
	}
	p = Policy{Mode: ModeOpen, RegistryPort: 5000}
	r = Request{Scheme: "http", Host: RegistryName, Port: RegistryVMPort, Method: "GET", Path: "/v2/library/x"}
	if d := Decide(p, r); !d.Allowed {
		t.Fatalf("plain registry path: %+v", d)
	}
	r.Path = "/v2/library%2fx"
	if d := Decide(p, r); d.Allowed || d.Reason != ReasonBadPath {
		t.Errorf("registry: %+v", d)
	}
}
