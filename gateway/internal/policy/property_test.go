package policy

import (
	"math/rand"
	"net/netip"
	"reflect"
	"strings"
	"testing"
)

// The property tests draw from a fixed seed, so a failure repeats.
const propertyRuns = 3000

type gen struct{ r *rand.Rand }

func (g gen) pick(s ...string) string { return s[g.r.Intn(len(s))] }

func (g gen) label() string {
	return g.pick("a", "b", "api", "x1", "github", "example", "co", "xn--bcher-kva", "a-b", "com", "net")
}

func (g gen) name(min int) string {
	n := min + g.r.Intn(3)
	parts := make([]string, n)
	for i := range parts {
		parts[i] = g.label()
	}
	return strings.Join(parts, ".")
}

func (g gen) segment() string {
	return g.pick("v1", "messages", "info", "refs", "x", "a%20b", "A", "owner", "")
}

func (g gen) path() string {
	n := 1 + g.r.Intn(4)
	segs := make([]string, n)
	for i := range segs {
		segs[i] = g.segment()
		if segs[i] == "" && i != n-1 {
			segs[i] = "z"
		}
	}
	p := "/" + strings.Join(segs, "/")
	if g.r.Intn(4) == 0 {
		p += "?q=" + g.label()
	}
	return p
}

func (g gen) pattern() string {
	n := 1 + g.r.Intn(4)
	segs := make([]string, n)
	for i := range segs {
		segs[i] = g.pick("v1", "messages", "info", "refs", "x", "*", "owner")
	}
	if g.r.Intn(3) == 0 {
		segs[n-1] = "**"
	}
	return "/" + strings.Join(segs, "/")
}

func (g gen) rule(id string) Rule {
	r := Rule{ID: id, Host: g.name(1)}
	if g.r.Intn(3) == 0 {
		r.Host = "*." + r.Host
	}
	if g.r.Intn(2) == 0 {
		r.Port = []int{443, 80, 8443}[g.r.Intn(3)]
	}
	if g.r.Intn(2) == 0 {
		r.Methods = []string{g.pick("GET", "POST", "PUT")}
	}
	if g.r.Intn(2) == 0 {
		r.Paths = []string{g.pattern(), g.pattern()}
	}
	r.WebSocket = g.r.Intn(2) == 0
	return r
}

func (g gen) policy() Policy {
	p := Policy{Mode: []Mode{ModeAllowlist, ModeOpen}[g.r.Intn(2)]}
	for i := 0; i < 1+g.r.Intn(4); i++ {
		p.Rules = append(p.Rules, g.rule("r"+string(rune('0'+i))))
	}
	if g.r.Intn(3) == 0 {
		p.Deny = []string{g.name(1)}
	}
	return p
}

func (g gen) request(p Policy) Request {
	host := g.name(1)
	if len(p.Rules) > 0 && g.r.Intn(2) == 0 {
		h := p.Rules[g.r.Intn(len(p.Rules))].Host
		host = strings.Replace(h, "*", g.label(), 1)
	}
	r := Request{
		Scheme: g.pick("https", "http"), Host: host, Port: []int{443, 80, 8443}[g.r.Intn(3)],
		Method: g.pick("GET", "POST", "PUT", "HEAD"), Path: g.path(),
		BodyBytes: []int64{0, 100, UnknownBodyBytes}[g.r.Intn(3)], WebSocket: g.r.Intn(4) == 0,
	}
	return r
}

func newGen() gen { return gen{rand.New(rand.NewSource(20261202))} }

func TestPropertyDeterministic(t *testing.T) {
	g := newGen()
	for i := 0; i < propertyRuns; i++ {
		p := g.policy()
		r := g.request(p)
		if a, b := Decide(p, r), Decide(p, r); !reflect.DeepEqual(a, b) {
			t.Fatalf("not deterministic: %+v vs %+v", a, b)
		}
	}
}

func TestPropertyHostFormInvariant(t *testing.T) {
	g := newGen()
	for i := 0; i < propertyRuns; i++ {
		p := g.policy()
		r := g.request(p)
		base := Decide(p, r)
		v := r
		v.Host = strings.ToUpper(r.Host) + "."
		got := Decide(p, v)
		if got.Allowed != base.Allowed || got.RuleID != base.RuleID || got.Reason != base.Reason {
			t.Fatalf("host form changed the decision: %q %+v vs %+v", v.Host, base, got)
		}
		v.Host = r.Host + ".."
		if Decide(p, v).Allowed {
			t.Fatalf("two trailing dots allowed: %q", v.Host)
		}
	}
}

func TestPropertyDenyAlwaysWins(t *testing.T) {
	g := newGen()
	for i := 0; i < propertyRuns; i++ {
		p := g.policy()
		r := g.request(p)
		h, _, err := CanonicalHost(r.Host)
		if err != nil {
			continue
		}
		parts := strings.Split(h, ".")
		// Deny the host itself or any parent of it.
		p.Deny = append(p.Deny, strings.Join(parts[g.r.Intn(len(parts)):], "."))
		if d := Decide(p, r); d.Allowed {
			t.Fatalf("deny %v lost to %+v for %q", p.Deny, d, r.Host)
		}
	}
}

func TestPropertyNeverParentDomain(t *testing.T) {
	g := newGen()
	for i := 0; i < propertyRuns; i++ {
		r := g.rule("r")
		r.Methods, r.Paths, r.Port = nil, nil, 0
		p := allowlist(r)
		base := strings.TrimPrefix(r.Host, "*.")
		parts := strings.Split(base, ".")
		// Every proper parent of the base, and the base itself for a
		// wildcard, must stay blocked; so must a name that only ends with
		// the same characters.
		var hosts []string
		for j := 1; j < len(parts); j++ {
			hosts = append(hosts, strings.Join(parts[j:], "."))
		}
		if strings.HasPrefix(r.Host, "*.") {
			hosts = append(hosts, base)
		}
		hosts = append(hosts, "x"+base, "x-"+base, base+".evilzz")
		for _, h := range hosts {
			if d := Decide(p, req("GET", h, "/")); d.Allowed {
				t.Fatalf("rule %q matched %q", r.Host, h)
			}
		}
	}
}

func TestPropertyOpenIsSupersetOfAllowlist(t *testing.T) {
	g := newGen()
	for i := 0; i < propertyRuns; i++ {
		p := g.policy()
		r := g.request(p)
		p.Mode = ModeAllowlist
		a := Decide(p, r)
		p.Mode = ModeOpen
		o := Decide(p, r)
		if a.Allowed && (!o.Allowed || o.RuleID != a.RuleID) {
			t.Fatalf("allowlist allowed but open did not: %+v vs %+v", a, o)
		}
	}
}

func TestPropertyAllowedMeansRuleMatches(t *testing.T) {
	g := newGen()
	for i := 0; i < propertyRuns; i++ {
		p := g.policy()
		p.Mode = ModeAllowlist
		r := g.request(p)
		d := Decide(p, r)
		if !d.Allowed {
			continue
		}
		var rule *Rule
		for k := range p.Rules {
			if p.Rules[k].ID == d.RuleID {
				rule = &p.Rules[k]
				break
			}
		}
		if rule == nil {
			t.Fatalf("allowed with unknown rule %q", d.RuleID)
		}
		if rule.Port != 0 && rule.Port != r.Port {
			t.Fatalf("port mismatch allowed: rule %d request %d", rule.Port, r.Port)
		}
		if r.WebSocket && !rule.WebSocket {
			t.Fatalf("websocket allowed by %+v", rule)
		}
	}
}

func TestPropertyPortMismatch(t *testing.T) {
	g := newGen()
	for i := 0; i < propertyRuns; i++ {
		r := g.rule("r")
		r.Port = 1 + g.r.Intn(65535)
		p := allowlist(r)
		q := g.request(p)
		q.Port = 1 + g.r.Intn(65535)
		if q.Port == r.Port {
			continue
		}
		if d := Decide(p, q); d.Allowed {
			t.Fatalf("rule port %d allowed request port %d", r.Port, q.Port)
		}
	}
}

func TestPropertyTraversalNeverAllowed(t *testing.T) {
	g := newGen()
	inserts := []string{"..", ".", "%2e%2e", "%2E.", ".%2e", "%2e", "", "a%2f..", "a%2F%2fb", "%2fa", "a%2f", "a%5Cb", "a;b", "%252e%252e"}
	for i := 0; i < propertyRuns; i++ {
		p := g.policy()
		r := g.request(p)
		path, _, _ := strings.Cut(r.Path, "?")
		segs := strings.Split(path[1:], "/")
		at := g.r.Intn(len(segs))
		bad := append(append(append([]string{}, segs[:at]...), inserts[g.r.Intn(len(inserts))]), segs[at:]...)
		r.Path = "/" + strings.Join(bad, "/")
		if _, _, err := CanonicalPath(r.Path); err == nil {
			// Only an empty insert that became the final segment is legal.
			if !strings.HasSuffix(r.Path, "/") {
				t.Fatalf("CanonicalPath accepted %q", r.Path)
			}
			continue
		}
		for _, m := range []Mode{ModeAllowlist, ModeOpen} {
			p.Mode = m
			if d := Decide(p, r); d.Allowed {
				t.Fatalf("%s %q allowed: %+v", m, r.Path, d)
			}
		}
	}
}

// Writing a separator as %2f never opens a path. An allowed
// path with an encoded slash is also allowed by the same rule when every
// encoded slash is a real one, and its canonical path shows the encoding.
func TestPropertyEncodedSlashOpensNothing(t *testing.T) {
	g := newGen()
	allowed, encoded := 0, 0
	for i := 0; i < propertyRuns; i++ {
		p := g.policy()
		r := g.request(p)
		path, _, _ := strings.Cut(r.Path, "?")
		var b strings.Builder
		b.WriteByte('/')
		n := 0
		for _, c := range []byte(path[1:]) {
			if c == '/' && g.r.Intn(2) == 0 {
				b.WriteString([]string{"%2f", "%2F"}[g.r.Intn(2)])
				n++
				continue
			}
			b.WriteByte(c)
		}
		if n == 0 {
			continue
		}
		encoded++
		plain, enc := r, r
		plain.Path, enc.Path = path, b.String()
		for _, m := range []Mode{ModeAllowlist, ModeOpen} {
			p.Mode = m
			d := Decide(p, enc)
			if !d.Allowed {
				continue
			}
			allowed++
			o := Decide(p, plain)
			if !o.Allowed || o.RuleID != d.RuleID || o.Credential != d.Credential || o.Schema != d.Schema ||
				o.MaxRequestBytes != d.MaxRequestBytes {
				t.Fatalf("%s %q %+v but %q %+v", m, enc.Path, d, path, o)
			}
			if !strings.Contains(d.Path, "%2F") {
				t.Fatalf("canonical path hides the encoding: %+v", d)
			}
		}
	}
	if encoded == 0 || allowed == 0 {
		t.Fatalf("the property was not exercised: %d encoded, %d allowed", encoded, allowed)
	}
}

func TestPropertyAlwaysBlockedAddresses(t *testing.T) {
	g := newGen()
	wide := []netip.Prefix{netip.MustParsePrefix("0.0.0.0/0"), netip.MustParsePrefix("::/0")}
	for i := 0; i < propertyRuns; i++ {
		var b [4]byte
		g.r.Read(b[:])
		switch g.r.Intn(4) {
		case 0:
			b[0] = 127
		case 1:
			b[0], b[1] = 169, 254
		case 2:
			b[0] = 0
		case 3:
			b[0] = 224 + byte(g.r.Intn(32))
		}
		a := netip.AddrFrom4(b)
		hosts := []string{a.String(), "[" + netip.AddrFrom16(a.As16()).String() + "]"}
		for _, h := range hosts {
			p := Policy{Mode: ModeOpen, AllowPrivate: wide}
			if d := Decide(p, req("GET", h, "/")); d.Allowed {
				t.Fatalf("%s allowed: %+v", h, d)
			}
		}
	}
}

func FuzzDecide(f *testing.F) {
	f.Add("api.anthropic.com", "/v1/messages", "POST", 443)
	f.Add("API.ANTHROPIC.COM.", "/v1/%2e%2e/messages", "POST", 443)
	f.Add("[::ffff:127.0.0.1]", "/", "GET", 80)
	f.Add("xn--bcher-kva.example", "/a//b", "GET", 8443)
	f.Fuzz(func(t *testing.T, host, path, method string, port int) {
		p := Policy{Mode: ModeAllowlist, Rules: []Rule{claudeRule()}, Deny: []string{"evil.com"}}
		d := Decide(p, Request{Scheme: "https", Host: host, Port: port, Method: method, Path: path})
		if d.Allowed && (d.Host != "api.anthropic.com" || d.RuleID != "anthropic-messages" || port != 443) {
			t.Fatalf("unexpected allow: %+v", d)
		}
		p.Mode = ModeOpen
		d = Decide(p, Request{Scheme: "https", Host: host, Port: port, Method: method, Path: path})
		if d.Allowed && (d.Host == "evil.com" || strings.HasSuffix(d.Host, ".evil.com")) {
			t.Fatalf("deny lost: %+v", d)
		}
	})
}
