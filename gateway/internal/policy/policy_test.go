package policy

import (
	"net/netip"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/gateway/internal/netcheck"
)

func i64(v int64) *int64 { return &v }

// claudeRule is the example rule.
func claudeRule() Rule {
	return Rule{
		ID: "anthropic-messages", Host: "api.anthropic.com", Port: 443,
		Methods: []string{"POST"}, Paths: []string{"/v1/messages", "/v1/messages/count_tokens"},
		Credential: "anthropic", MaxRequestBytes: i64(33554432), Schema: "anthropic-messages",
	}
}

func githubRules() []Rule {
	return []Rule{
		{ID: "github-fetch", Host: "github.com", Methods: []string{"GET"}, Paths: []string{"/*/*/info/refs"}},
		{ID: "github-pack", Host: "github.com", Methods: []string{"POST"}, Paths: []string{"/*/*/git-upload-pack"}},
		{ID: "github-dl", Host: "github.com", Methods: []string{"GET"}, Paths: []string{"/*/*/releases/download/**"}},
		{ID: "cdn", Host: "*.githubusercontent.com"},
	}
}

func allowlist(rules ...Rule) Policy { return Policy{Mode: ModeAllowlist, Rules: rules} }

func req(method, host, path string) Request {
	return Request{Scheme: "https", Host: host, Port: 443, Method: method, Path: path, BodyBytes: 10}
}

func TestClaudeRule(t *testing.T) {
	p := allowlist(claudeRule())
	d := Decide(p, req("POST", "api.anthropic.com", "/v1/messages"))
	if !d.Allowed || d.RuleID != "anthropic-messages" || d.Credential != "anthropic" ||
		d.Schema != "anthropic-messages" || d.MaxRequestBytes != 33554432 {
		t.Fatalf("got %+v", d)
	}
	cases := []struct {
		name string
		r    Request
		want Reason
	}{
		{"wrong method", req("GET", "api.anthropic.com", "/v1/messages"), ReasonNoRule},
		{"other path", req("POST", "api.anthropic.com", "/v1/files"), ReasonNoRule},
		{"prefix of path", req("POST", "api.anthropic.com", "/v1/messages/x"), ReasonNoRule},
		{"parent domain", req("POST", "anthropic.com", "/v1/messages"), ReasonNoRule},
		{"sub domain", req("POST", "x.api.anthropic.com", "/v1/messages"), ReasonNoRule},
		{"suffix trick", req("POST", "api.anthropic.com.evil.com", "/v1/messages"), ReasonNoRule},
		{"lowercase method", req("post", "api.anthropic.com", "/v1/messages"), ReasonBadMethod},
		{"CONNECT", req("CONNECT", "api.anthropic.com", "/v1/messages"), ReasonConnect},
	}
	for _, c := range cases {
		if d := Decide(p, c.r); d.Allowed || d.Reason != c.want {
			t.Errorf("%s: got %+v, want blocked %q", c.name, d, c.want)
		}
	}
}

func TestPortMismatch(t *testing.T) {
	p := allowlist(claudeRule(), Rule{ID: "plain", Host: "example.com"})
	r := req("POST", "api.anthropic.com", "/v1/messages")
	for _, port := range []int{80, 444, 8443, 1} {
		r.Port = port
		if d := Decide(p, r); d.Allowed {
			t.Errorf("port %d allowed: %+v", port, d)
		}
	}
	for _, port := range []int{0, -1, 65536} {
		r.Port = port
		if d := Decide(p, r); d.Allowed || d.Reason != ReasonBadPort {
			t.Errorf("port %d: %+v", port, d)
		}
	}
	// A rule with no port takes the scheme's default port only.
	e := Request{Scheme: "https", Host: "example.com", Port: 443, Method: "GET", Path: "/"}
	if d := Decide(p, e); !d.Allowed {
		t.Fatalf("https 443: %+v", d)
	}
	e.Scheme, e.Port = "http", 80
	if d := Decide(p, e); !d.Allowed {
		t.Fatalf("http 80: %+v", d)
	}
	e.Port = 443
	if d := Decide(p, e); d.Allowed {
		t.Fatalf("http on 443 allowed: %+v", d)
	}
	e.Scheme, e.Port = "https", 8080
	if d := Decide(p, e); d.Allowed {
		t.Fatalf("https on 8080 allowed: %+v", d)
	}
	e.Scheme, e.Port = "ftp", 443
	if d := Decide(p, e); d.Allowed || d.Reason != ReasonBadScheme {
		t.Fatalf("ftp: %+v", d)
	}
	e.Scheme = "HTTPS"
	if d := Decide(p, e); d.Allowed || d.Reason != ReasonBadScheme {
		t.Fatalf("HTTPS in capitals: %+v", d)
	}
}

func TestDefaultMethodsAreReadOnly(t *testing.T) {
	p := allowlist(Rule{ID: "r", Host: "example.com"})
	for _, m := range []string{"GET", "HEAD"} {
		if d := Decide(p, req(m, "example.com", "/x")); !d.Allowed {
			t.Errorf("%s blocked: %+v", m, d)
		}
	}
	for _, m := range []string{"POST", "PUT", "DELETE", "PATCH", "OPTIONS"} {
		if d := Decide(p, req(m, "example.com", "/x")); d.Allowed {
			t.Errorf("%s allowed by a rule with no methods", m)
		}
	}
}

func TestHostForms(t *testing.T) {
	p := allowlist(Rule{ID: "r", Host: "Api.Example.COM"})
	for _, h := range []string{"api.example.com", "API.EXAMPLE.COM", "api.example.com.", "Api.Example.Com."} {
		d := Decide(p, req("GET", h, "/"))
		if !d.Allowed || d.Host != "api.example.com" {
			t.Errorf("%q: %+v", h, d)
		}
	}
	bad := []string{
		"", ".", "api.example.com..", ".api.example.com", "api..example.com",
		"api.example.com:443", "api.example.com/x", "api_x.example.com", "-a.example.com",
		"a-.example.com", "*.example.com", "api.example.com\x00", "api.example.com ",
		"api.examрle.com",                 // Cyrillic er
		"аpi.example.com",                 // Cyrillic a
		"api。example。com",                 // ideographic full stops
		"api.example.com。",                // ideographic trailing dot
		"ａpi.example.com",                 // full-width a
		strings.Repeat("a", 64) + ".com",  // label too long
		strings.Repeat("a.", 127) + "com", // over 253
		"127.1", "2130706433", "0x7f000001", "0x7f.0.0.1", "127.000.000.001", "0177.0.0.1",
		"example.123", "::1", "[127.0.0.1]", "[fe80::1%en0]", "[::1", "fe80::1",
	}
	for _, h := range bad {
		if d := Decide(Policy{Mode: ModeOpen}, req("GET", h, "/")); d.Allowed {
			t.Errorf("%q allowed in open mode: %+v", h, d)
		}
	}
}

func TestPunycodeIsLiteral(t *testing.T) {
	// The punycode form of a look-alike name is a different name: it never
	// matches the rule, and a rule for it never matches the real name.
	p := allowlist(Rule{ID: "r", Host: "example.com"})
	if d := Decide(p, req("GET", "xn--xample-2of.com", "/")); d.Allowed {
		t.Fatalf("punycode look-alike allowed: %+v", d)
	}
	p = allowlist(Rule{ID: "r", Host: "xn--bcher-kva.example"})
	if d := Decide(p, req("GET", "XN--BCHER-KVA.example.", "/")); !d.Allowed {
		t.Fatalf("punycode rule in capitals: %+v", d)
	}
	if d := Decide(p, req("GET", "bücher.example", "/")); d.Allowed || d.Reason != ReasonBadHost {
		t.Fatalf("unicode form must be refused: %+v", d)
	}
	// A rule written in Unicode is unreadable and never matches.
	p = allowlist(Rule{ID: "r", Host: "bücher.example"})
	if d := Decide(p, req("GET", "xn--bcher-kva.example", "/")); d.Allowed {
		t.Fatalf("unicode rule matched: %+v", d)
	}
	if errs := Validate(p); len(errs) != 1 {
		t.Fatalf("Validate: %v", errs)
	}
}

func TestWildcardEdges(t *testing.T) {
	p := allowlist(Rule{ID: "w", Host: "*.example.com"})
	yes := []string{"a.example.com", "a.b.example.com", "A.EXAMPLE.COM."}
	no := []string{
		"example.com", "example.com.", "badexample.com", "a.badexample.com", "a-example.com",
		"example.com.evil.net", "a.example.com.evil.net", "com", "a.example.co",
	}
	for _, h := range yes {
		if d := Decide(p, req("GET", h, "/")); !d.Allowed {
			t.Errorf("%q blocked: %+v", h, d)
		}
	}
	for _, h := range no {
		if d := Decide(p, req("GET", h, "/")); d.Allowed {
			t.Errorf("%q allowed: %+v", h, d)
		}
	}
	// Invalid wildcard forms never match anything.
	for _, pat := range []string{"*", "*.", "**.example.com", "a.*.example.com", "*example.com", "example.*", ".example.com", "example.com."} {
		pp := allowlist(Rule{ID: "w", Host: pat})
		for _, h := range []string{"a.example.com", "example.com", "x"} {
			if d := Decide(pp, req("GET", h, "/")); d.Allowed {
				t.Errorf("pattern %q matched %q", pat, h)
			}
		}
		if len(Validate(pp)) == 0 {
			t.Errorf("Validate accepted %q", pat)
		}
	}
}

func TestDenyWinsOverAllow(t *testing.T) {
	rules := append([]Rule{claudeRule()}, githubRules()...)
	cases := []struct {
		deny []string
		host string
	}{
		{[]string{"api.anthropic.com"}, "api.anthropic.com"},
		{[]string{"API.Anthropic.com"}, "api.anthropic.com."},
		{[]string{"anthropic.com"}, "api.anthropic.com"},
		{[]string{"*.anthropic.com"}, "api.anthropic.com"},
		{[]string{"githubusercontent.com"}, "objects.githubusercontent.com"},
	}
	for _, mode := range []Mode{ModeAllowlist, ModeOpen} {
		for _, c := range cases {
			p := Policy{Mode: mode, Rules: rules, Deny: c.deny}
			r := req("POST", c.host, "/v1/messages")
			if strings.HasSuffix(c.host, "githubusercontent.com") {
				r = req("GET", c.host, "/x")
			}
			if d := Decide(p, r); d.Allowed || d.Reason != ReasonDenied {
				t.Errorf("%s deny %v host %q: %+v", mode, c.deny, c.host, d)
			}
		}
	}
	// A wildcard deny does not block the bare name.
	p := Policy{Mode: ModeOpen, Deny: []string{"*.example.com"}}
	if d := Decide(p, req("GET", "example.com", "/")); !d.Allowed {
		t.Fatalf("bare name: %+v", d)
	}
	if d := Decide(p, req("GET", "notexample.com", "/")); !d.Allowed {
		t.Fatalf("other name: %+v", d)
	}
}

func TestInvalidDenyFailsClosed(t *testing.T) {
	p := Policy{Mode: ModeOpen, Rules: []Rule{{ID: "r", Host: "example.com"}}, Deny: []string{"evil .com"}}
	if d := Decide(p, req("GET", "example.com", "/")); d.Allowed || d.Reason != ReasonInvalidDeny {
		t.Fatalf("got %+v", d)
	}
}

func TestInvalidMode(t *testing.T) {
	for _, m := range []Mode{"", "Open", "ALLOWLIST", "none"} {
		p := Policy{Mode: m, Rules: []Rule{{ID: "r", Host: "example.com"}}}
		if d := Decide(p, req("GET", "example.com", "/")); d.Allowed || d.Reason != ReasonInvalidMode {
			t.Errorf("mode %q: %+v", m, d)
		}
	}
}

func TestLocalhostNames(t *testing.T) {
	p := Policy{Mode: ModeOpen, Rules: []Rule{{ID: "r", Host: "localhost"}, {ID: "w", Host: "*.localhost"}}}
	for _, h := range []string{"localhost", "LOCALHOST.", "a.localhost", "a.b.localhost"} {
		if d := Decide(p, req("GET", h, "/")); d.Allowed || d.Reason != ReasonBlockedName {
			t.Errorf("%q: %+v", h, d)
		}
	}
}

func TestPathGrammar(t *testing.T) {
	p := allowlist(githubRules()...)
	yes := []struct{ m, path string }{
		{"GET", "/owner/repo/info/refs"},
		{"GET", "/owner/repo/info/refs?service=git-upload-pack"},
		{"POST", "/owner/repo.git/git-upload-pack"},
		{"GET", "/o/r/releases/download/v1/a.tar.gz"},
		{"GET", "/o/r/releases/download/"},
		{"GET", "/o/r%20x/info/refs"},
	}
	no := []struct{ m, path string }{
		{"GET", "/owner/info/refs"},
		{"GET", "/a/owner/repo/info/refs"},
		{"GET", "/owner/repo/info/refs/"},
		{"GET", "/owner/repo/info/Refs"},
		{"POST", "/owner/repo/info/refs"},
		{"GET", "/o/r/releases/download"},
		{"GET", "//repo/info/refs"},
		{"GET", "/owner//info/refs"},
	}
	for _, c := range yes {
		if d := Decide(p, req(c.m, "github.com", c.path)); !d.Allowed {
			t.Errorf("%s %s blocked: %+v", c.m, c.path, d)
		}
	}
	for _, c := range no {
		if d := Decide(p, req(c.m, "github.com", c.path)); d.Allowed {
			t.Errorf("%s %s allowed: %+v", c.m, c.path, d)
		}
	}
	// The root pattern and a trailing slash.
	p = allowlist(Rule{ID: "r", Host: "e.com", Paths: []string{"/", "/api/"}})
	for _, path := range []string{"/", "/api/", "/?q=1"} {
		if d := Decide(p, req("GET", "e.com", path)); !d.Allowed {
			t.Errorf("%s blocked", path)
		}
	}
	for _, path := range []string{"/api", "/api/x", "/x"} {
		if d := Decide(p, req("GET", "e.com", path)); d.Allowed {
			t.Errorf("%s allowed", path)
		}
	}
}

func TestPathTraversal(t *testing.T) {
	// Every path here would reach /admin, or another path than it seems, on
	// some server. None may match a rule for /public/**, in either mode.
	p := allowlist(Rule{ID: "pub", Host: "e.com", Paths: []string{"/public/**"}})
	bad := []string{
		"/public/../admin", "/public/%2e%2e/admin", "/public/%2E%2E/admin", "/public/.%2e/admin",
		"/public/./x", "/public/%2e/x", "/public/..", "/public/x/..",
		"/public%2f..%2fadmin", "/public/x%2F..%2Fadmin", "/public/x%5cy", "/public/x\\..\\admin",
		"/public/x;/../admin", "/public/x;jsessionid=1", "/public/x%3b",
		"/public/%252e%252e/admin", "/public/x%25", "/public//x", "/public/x%00", "/public/x%0a",
		"/public/x%7f", "/public/x%zz", "/public/x%2", "/public/x%", "/public/x#frag",
		"/public/x y", "/public/x\ty", "/public/é", "/public/x%c3", "/public/x%ff",
		"public/x", "*", "http://e.com/public/x", "",
	}
	for _, mode := range []Mode{ModeAllowlist, ModeOpen} {
		pp := p
		pp.Mode = mode
		for _, path := range bad {
			if d := Decide(pp, req("GET", "e.com", path)); d.Allowed {
				t.Errorf("%s %q allowed: %+v", mode, path, d)
			}
		}
	}
	// Both readings of this path are below /public/, so the rule allows it
	// (it was refused before).
	if d := Decide(p, req("GET", "e.com", "/public/x%2Fy")); !d.Allowed || d.RuleID != "pub" {
		t.Fatalf("got %+v", d)
	}
	// Encoded characters that are not separators are decoded once and match.
	if d := Decide(p, req("GET", "e.com", "/public/%41%c3%a9")); !d.Allowed || d.Path != "/public/Aé" {
		t.Fatalf("got %+v", d)
	}
	// A rule literal is compared with the decoded segment.
	p = allowlist(Rule{ID: "m", Host: "e.com", Paths: []string{"/v1/messages"}})
	if d := Decide(p, req("GET", "e.com", "/v1/%6dessages")); !d.Allowed {
		t.Fatalf("decoded literal: %+v", d)
	}
}

func TestBadPathPatternsNeverMatch(t *testing.T) {
	for _, pat := range []string{"", "v1", "/v1*", "/a/**/b", "/a//b", "/a b", "/a/ ", "/**x", "/*a"} {
		p := allowlist(Rule{ID: "r", Host: "e.com", Paths: []string{pat}})
		for _, path := range []string{"/", "/v1", "/v1x", "/a/x/b", "/a/b", "/a"} {
			if d := Decide(p, req("GET", "e.com", path)); d.Allowed {
				t.Errorf("pattern %q matched %q", pat, path)
			}
		}
		if len(Validate(p)) == 0 {
			t.Errorf("Validate accepted %q", pat)
		}
	}
}

func TestBodySize(t *testing.T) {
	p := allowlist(Rule{ID: "r", Host: "e.com", Methods: []string{"POST"}})
	r := req("POST", "e.com", "/")
	r.BodyBytes = DefaultMaxRequestBytes
	if d := Decide(p, r); !d.Allowed || d.MaxRequestBytes != DefaultMaxRequestBytes {
		t.Fatalf("at limit: %+v", d)
	}
	r.BodyBytes = DefaultMaxRequestBytes + 1
	if d := Decide(p, r); d.Allowed || d.Reason != ReasonBodyTooLarge {
		t.Fatalf("over limit: %+v", d)
	}
	// Over a matching rule's limit is blocked in open mode too, so the
	// rule's schema cannot be skipped by a large body.
	p.Mode = ModeOpen
	if d := Decide(p, r); d.Allowed || d.Reason != ReasonBodyTooLarge {
		t.Fatalf("open over limit: %+v", d)
	}
	r.BodyBytes = UnknownBodyBytes
	if d := Decide(p, r); !d.Allowed || d.RuleID != "r" || d.MaxRequestBytes != DefaultMaxRequestBytes {
		t.Fatalf("unknown size: %+v", d)
	}
	r.BodyBytes = -7
	if d := Decide(p, r); d.Allowed {
		t.Fatalf("negative size: %+v", d)
	}
	// Open mode with no matching rule has no limit.
	r = req("PUT", "other.com", "/")
	r.BodyBytes = 1 << 40
	if d := Decide(p, r); !d.Allowed || d.MaxRequestBytes != NoLimit || d.RuleID != "" {
		t.Fatalf("open, no rule: %+v", d)
	}
	// A negative limit makes the rule unreadable.
	p = allowlist(Rule{ID: "r", Host: "e.com", MaxRequestBytes: i64(-1)})
	if d := Decide(p, req("GET", "e.com", "/")); d.Allowed {
		t.Fatalf("negative limit: %+v", d)
	}
}

func TestWebSocket(t *testing.T) {
	r := req("GET", "e.com", "/ws")
	r.WebSocket = true
	p := allowlist(Rule{ID: "r", Host: "e.com"})
	if d := Decide(p, r); d.Allowed || d.Reason != ReasonWebSocketDenied {
		t.Fatalf("allowlist, no websocket: %+v", d)
	}
	p.Rules[0].WebSocket = true
	if d := Decide(p, r); !d.Allowed {
		t.Fatalf("allowlist, websocket rule: %+v", d)
	}
	p = Policy{Mode: ModeOpen, Rules: []Rule{{ID: "r", Host: "e.com"}}}
	if d := Decide(p, r); !d.Allowed {
		t.Fatalf("open: %+v", d)
	}
}

func TestTCPRulesNeverMatch(t *testing.T) {
	p := allowlist(Rule{ID: "ssh", Protocol: ProtocolTCP, Host: "github.com", Port: 22},
		Rule{ID: "x", Protocol: "udp", Host: "github.com"})
	r := req("GET", "github.com", "/")
	for _, port := range []int{22, 443} {
		r.Port = port
		if d := Decide(p, r); d.Allowed {
			t.Errorf("port %d: %+v", port, d)
		}
	}
}

func TestAddresses(t *testing.T) {
	open := Policy{Mode: ModeOpen}
	blocked := []string{
		"127.0.0.1", "127.9.9.9", "0.0.0.0", "169.254.169.254", "224.0.0.1", "255.255.255.255",
		"240.0.0.1", "10.0.0.1", "172.16.0.1", "192.168.1.1", "100.64.0.1",
		"[::1]", "[::]", "[fe80::1]", "[ff02::1]", "[fc00::1]", "[fd12::1]",
		"[::ffff:127.0.0.1]", "[::ffff:10.0.0.1]", "[::127.0.0.1]", "[64:ff9b::7f00:1]",
		"[2002:7f00:1::]", "[2002:a00:1::]", "[64:ff9b:1::1]",
	}
	for _, h := range blocked {
		if d := Decide(open, req("GET", h, "/")); d.Allowed || d.Reason != ReasonBlockedAddress {
			t.Errorf("%s: %+v", h, d)
		}
	}
	for _, h := range []string{"93.184.216.34", "[2606:2800:220:1:248:1893:25c8:1946]"} {
		if d := Decide(open, req("GET", h, "/")); !d.Allowed {
			t.Errorf("%s blocked in open mode: %+v", h, d)
		}
		// Allowlist mode refuses a direct address even with a rule naming it.
		al := allowlist(Rule{ID: "ip", Host: "93.184.216.34"})
		if d := Decide(al, req("GET", h, "/")); d.Allowed || d.Reason != ReasonDirectAddress {
			t.Errorf("%s in allowlist: %+v", h, d)
		}
	}
}

func TestAllowPrivate(t *testing.T) {
	p := Policy{Mode: ModeOpen, AllowPrivate: []netip.Prefix{
		netip.MustParsePrefix("10.0.0.0/24"),
		netip.MustParsePrefix("fd00::/8"),
	}}
	if errs := Validate(p); len(errs) != 0 {
		t.Fatalf("Validate: %v", errs)
	}
	for _, h := range []string{"10.0.0.1", "[fd00::1]"} {
		if d := Decide(p, req("GET", h, "/")); !d.Allowed {
			t.Fatalf("listed private %s: %+v", h, d)
		}
	}
	// Always-blocked wins over allowPrivate.
	for _, h := range []string{"127.0.0.1", "169.254.169.254", "0.0.0.0", "[::1]", "[::ffff:127.0.0.1]", "[fe80::1]"} {
		if d := Decide(p, req("GET", h, "/")); d.Allowed {
			t.Errorf("%s allowed by allowPrivate: %+v", h, d)
		}
	}
	for _, h := range []string{"10.0.1.1", "192.168.0.1", "[fc00::1]"} {
		if d := Decide(p, req("GET", h, "/")); d.Allowed || d.Reason != ReasonBlockedAddress {
			t.Errorf("unlisted private %s: %+v", h, d)
		}
	}
}

// the shared address space is never opened.
func TestAllowPrivateNeverOpensSharedSpace(t *testing.T) {
	p := Policy{Mode: ModeOpen, AllowPrivate: []netip.Prefix{netip.MustParsePrefix("100.64.0.0/10")}}
	if len(Validate(p)) != 1 {
		t.Fatalf("Validate accepted 100.64.0.0/10")
	}
	if d := Decide(p, req("GET", "100.64.1.2", "/")); d.Allowed {
		t.Fatalf("shared address space allowed: %+v", d)
	}
	p.AllowPrivate = []netip.Prefix{netip.MustParsePrefix("10.0.0.0/8")}
	if d := Decide(p, req("GET", "100.64.1.2", "/")); d.Allowed || d.Reason != ReasonBlockedAddress {
		t.Fatalf("shared address space allowed: %+v", d)
	}
}

// only the plain form of an address is opened.
func TestAllowPrivatePlainFormOnly(t *testing.T) {
	p := Policy{Mode: ModeOpen, AllowPrivate: []netip.Prefix{netip.MustParsePrefix("10.0.0.0/8")}}
	if d := Decide(p, req("GET", "10.1.2.3", "/")); !d.Allowed {
		t.Fatalf("plain form blocked: %+v", d)
	}
	for _, h := range []string{
		"[::ffff:10.1.2.3]",  // mapped
		"[::10.1.2.3]",       // compatible
		"[64:ff9b::a01:203]", // NAT64
		"[2002:a01:203::1]",  // 6to4
	} {
		if d := Decide(p, req("GET", h, "/")); d.Allowed {
			t.Errorf("%s allowed: %+v", h, d)
		}
	}
}

// an entry outside the openable ranges is refused by
// Validate and blocks every request, as the address guard refuses every
// address.
func TestAllowPrivateOutsideOpenable(t *testing.T) {
	for _, e := range []netip.Prefix{
		netip.MustParsePrefix("0.0.0.0/0"),
		netip.MustParsePrefix("::/0"),
		netip.MustParsePrefix("8.0.0.0/6"),
		netip.MustParsePrefix("172.0.0.0/8"),
		netip.MustParsePrefix("::ffff:10.0.0.0/104"),
		{},
	} {
		p := Policy{Mode: ModeOpen, AllowPrivate: []netip.Prefix{netip.MustParsePrefix("10.0.0.0/8"), e}}
		if errs := Validate(p); len(errs) != 1 {
			t.Errorf("Validate %s: %v", e, errs)
		}
		for _, h := range []string{"10.1.2.3", "example.com", "192.168.0.1"} {
			if d := Decide(p, req("GET", h, "/")); d.Allowed || d.Reason != ReasonInvalidPrivate {
				t.Errorf("%s with %s: %+v", h, e, d)
			}
		}
	}
}

// The policy blocks an address literal exactly when the address guard does
// (with no local addresses), on a table of addresses and allowPrivate sets.
func TestAddressAgreesWithNetcheck(t *testing.T) {
	sets := [][]netip.Prefix{
		nil,
		{netip.MustParsePrefix("10.0.0.0/8")},
		{netip.MustParsePrefix("10.1.0.0/16"), netip.MustParsePrefix("192.168.0.0/16"), netip.MustParsePrefix("fc00::/7")},
		{netip.MustParsePrefix("172.16.0.0/12")},
	}
	addrs := []string{
		"10.1.2.3", "10.2.0.1", "172.16.0.1", "172.32.0.1", "192.168.1.1", "100.64.0.1", "100.127.255.255",
		"8.8.8.8", "127.0.0.1", "169.254.169.254", "0.0.0.0", "224.0.0.1", "255.255.255.255",
		"::1", "::", "fe80::1", "ff02::1", "fd00::1", "fc00::1", "2606:4700::1",
		"::ffff:10.1.2.3", "::ffff:8.8.8.8", "::10.1.2.3", "64:ff9b::a01:203", "64:ff9b::808:808",
		"64:ff9b:1::1", "2002:a01:203::1", "2002:808:808::1", "::ffff:100.64.0.1",
	}
	for _, set := range sets {
		g := netcheck.Guard{LocalAddrs: noLocalAddrs, AllowPrivate: set}
		for _, s := range addrs {
			a := netip.MustParseAddr(s)
			guard := g.Check(a) != nil
			host := s
			if a.Is6() {
				host = "[" + s + "]"
			}
			d := Decide(Policy{Mode: ModeOpen, AllowPrivate: set}, req("GET", host, "/"))
			if guard == d.Allowed {
				t.Errorf("%s with %v: guard blocks %v, policy %+v", s, set, guard, d)
			}
		}
	}
}

// In open mode a rule that names a schema or a
// credential and matches the host refuses every request that misses it.
func TestOpenModeGuardedRuleNearMiss(t *testing.T) {
	rule := Rule{
		ID: "claude", Host: "api.anthropic.com", Methods: []string{"POST"},
		Paths: []string{"/v1/messages"}, Credential: "anthropic", Schema: "messages",
	}
	schemaOnly := rule
	schemaOnly.Credential = ""
	credOnly := rule
	credOnly.Schema = ""
	for _, r := range []Rule{rule, schemaOnly, credOnly} {
		p := Policy{Mode: ModeOpen, Rules: []Rule{r}}
		if d := Decide(p, req("POST", "api.anthropic.com", "/v1/messages")); !d.Allowed || d.RuleID != "claude" {
			t.Fatalf("full match: %+v", d)
		}
		files := req("POST", "api.anthropic.com", "/v1/files")
		put := req("PUT", "api.anthropic.com", "/v1/messages")
		port := req("POST", "api.anthropic.com", "/v1/messages")
		port.Port = 8443
		for name, q := range map[string]Request{"path": files, "method": put, "port": port} {
			d := Decide(p, q)
			if d.Allowed || d.Reason != ReasonOutsideRule || !strings.Contains(d.Detail, name) {
				t.Errorf("%s miss, rule %+v: %+v", name, r, d)
			}
		}
		neg := r
		neg.MaxRequestBytes = i64(-1)
		if d := Decide(Policy{Mode: ModeOpen, Rules: []Rule{neg}}, req("POST", "api.anthropic.com", "/v1/messages")); d.Allowed {
			t.Errorf("invalid limit allowed: %+v", d)
		}
		// Another host is still open.
		if d := Decide(p, req("PUT", "example.com", "/x")); !d.Allowed || d.Reason != ReasonOpenMode {
			t.Errorf("other host: %+v", d)
		}
	}
	// A rule with neither keeps the open-mode pass for a near miss.
	plain := Rule{ID: "plain", Host: "example.com", Methods: []string{"POST"}, Paths: []string{"/a"}}
	if d := Decide(Policy{Mode: ModeOpen, Rules: []Rule{plain}}, req("GET", "example.com", "/b")); !d.Allowed || d.Reason != ReasonOpenMode {
		t.Errorf("plain rule near miss: %+v", d)
	}
	// With several rules for the host, a request that fully matches one of
	// them is allowed, whatever the order.
	files := Rule{ID: "files", Host: "api.anthropic.com", Methods: []string{"POST"}, Paths: []string{"/v1/files"}, Schema: "files"}
	for _, rules := range [][]Rule{{rule, files}, {files, rule}} {
		p := Policy{Mode: ModeOpen, Rules: rules}
		if d := Decide(p, req("POST", "api.anthropic.com", "/v1/files")); !d.Allowed || d.RuleID != "files" || d.Schema != "files" {
			t.Errorf("files: %+v", d)
		}
		if d := Decide(p, req("POST", "api.anthropic.com", "/v1/messages")); !d.Allowed || d.RuleID != "claude" {
			t.Errorf("messages: %+v", d)
		}
		if d := Decide(p, req("POST", "api.anthropic.com", "/v1/other")); d.Allowed || d.Reason != ReasonOutsideRule {
			t.Errorf("other: %+v", d)
		}
	}
}

// A rule that names a credential matches https only.
func TestCredentialRuleNeedsHTTPS(t *testing.T) {
	rule := Rule{ID: "claude", Host: "api.anthropic.com", Methods: []string{"POST"},
		Paths: []string{"/v1/messages"}, Credential: "anthropic"}
	withPort80 := rule
	withPort80.Port = 80
	for _, m := range []Mode{ModeAllowlist, ModeOpen} {
		for _, r := range []Rule{rule, withPort80} {
			p := Policy{Mode: m, Rules: []Rule{r}}
			for _, port := range []int{80, 443} {
				q := Request{Scheme: "http", Host: "api.anthropic.com", Port: port, Method: "POST", Path: "/v1/messages"}
				d := Decide(p, q)
				if d.Allowed || d.Credential != "" || d.Reason != ReasonCleartext {
					t.Errorf("%s port %d rule port %d: %+v", m, port, r.Port, d)
				}
			}
		}
		p := Policy{Mode: m, Rules: []Rule{rule}}
		if d := Decide(p, req("POST", "api.anthropic.com", "/v1/messages")); !d.Allowed || d.Credential != "anthropic" {
			t.Errorf("%s https: %+v", m, d)
		}
	}
	// A rule with no credential still matches http on port 80.
	plain := allowlist(Rule{ID: "plain", Host: "example.com"})
	if d := Decide(plain, Request{Scheme: "http", Host: "example.com", Port: 80, Method: "GET", Path: "/"}); !d.Allowed {
		t.Errorf("plain http: %+v", d)
	}
}

func TestDecisionCarriesNoRequestPath(t *testing.T) {
	// A blocked decision for a bad path names the problem, not the path, so
	// a secret in a path never reaches a record through Detail.
	const marker = "MARKERsecret1234"
	d := Decide(Policy{Mode: ModeOpen}, req("GET", "e.com", "/x/../"+marker))
	if d.Allowed || strings.Contains(d.Detail, marker) || strings.Contains(d.Path, marker) {
		t.Fatalf("got %+v", d)
	}
}

func TestValidateGood(t *testing.T) {
	p := Policy{Mode: ModeAllowlist, Rules: append([]Rule{claudeRule()}, githubRules()...),
		Deny: []string{"evil.com", "*.evil.net"}}
	if errs := Validate(p); len(errs) != 0 {
		t.Fatalf("%v", errs)
	}
}
