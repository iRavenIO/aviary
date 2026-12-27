package inject

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/netcheck"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// The firewall of the tests: one address range, KP in IPv4 and IPv6.
var testBlocks = wire.BlockRanges{Part: 1, Parts: 1, Total: 4, Ranges: []wire.BlockRange{
	{From: "175.45.176.0", To: "175.45.179.255", Reason: wire.BlockReasonCountry, Country: "KP"},
	{From: "203.0.113.0", To: "203.0.113.255", Reason: wire.BlockReasonAddress},
	{From: "2001:db8:66::", To: "2001:db8:66:ffff:ffff:ffff:ffff:ffff", Reason: wire.BlockReasonAddress},
	{From: "2400:fd00::", To: "2400:fd00:ffff:ffff:ffff:ffff:ffff:ffff", Reason: wire.BlockReasonCountry, Country: "KP"},
}}

// startWithBlocks sends config, the block parts and start, and waits until
// the state is set.
func (e *env) startWithBlocks(mode string, parts ...wire.BlockRanges) {
	e.t.Helper()
	cfg := testConfig()
	if len(parts) > 0 {
		cfg.BlockRanges = parts[0].Total
	}
	e.send(cfg)
	for _, p := range parts {
		e.send(p)
	}
	e.send(testStart(mode))
	e.started()
}

// started waits until the state is set.
func (e *env) started() {
	e.t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for e.srv.st.Load() == nil {
		if time.Now().After(deadline) {
			e.t.Fatal("injector did not start")
		}
		time.Sleep(time.Millisecond)
	}
}

func lookupOf(answers ...string) func(context.Context, string, string) ([]netip.Addr, error) {
	return func(context.Context, string, string) ([]netip.Addr, error) {
		var out []netip.Addr
		for _, a := range answers {
			out = append(out, netip.MustParseAddr(a))
		}
		return out, nil
	}
}

// firewallRecord is the one connection record, which must be a blocked one.
func firewallRecord(t *testing.T, e *env) wire.Connection {
	t.Helper()
	cs := e.connections()
	if len(cs) != 1 {
		t.Fatalf("records: %+v", cs)
	}
	return cs[0]
}

const plainGet = "GET / HTTP/1.1\r\nhost: " + plainHost + "\r\n\r\n"

// TestFirewallBlocksEveryFamily: a blocked IPv4, IPv6 and IPv4-mapped
// answer is not dialled, and the record carries the reason.
func TestFirewallBlocksEveryFamily(t *testing.T) {
	for name, c := range map[string]struct{ answer, reason, address string }{
		"ipv4 country":   {"175.45.178.9", "firewall-country: KP", "175.45.178.9"},
		"ipv4 address":   {"203.0.113.7", "firewall-address", "203.0.113.7"},
		"ipv6 country":   {"2400:fd00::1", "firewall-country: KP", "2400:fd00::1"},
		"ipv6 address":   {"2001:db8:66::9", "firewall-address", "2001:db8:66::9"},
		"ipv4-mapped":    {"::ffff:175.45.178.9", "firewall-country: KP", "175.45.178.9"},
		"nat64 embedded": {"64:ff9b::cb00:7107", "firewall-address", "64:ff9b::cb00:7107"},
	} {
		t.Run(name, func(t *testing.T) {
			up := &upstream{}
			e := newEnv(t, up, envOptions{lookup: lookupOf(c.answer)})
			e.startWithBlocks(wire.ModeAllowlist, testBlocks)
			out := e.do(header("http", plainHost, 80, ruleOpen, ""), plainGet)
			refused(t, e, out, 403, 0, "")
			if !strings.Contains(out, c.reason) {
				t.Fatalf("answer: %q", out)
			}
			r := firewallRecord(t, e)
			if r.Status != wire.StatusBlocked || r.Visibility != wire.VisibilityBlocked ||
				r.Reason != c.reason || r.Address != c.address {
				t.Fatalf("record %+v", r)
			}
		})
	}
}

// TestFirewallDialsOnlyTheFreeAnswer: of a blocked and a free answer, only
// the free one is dialled, as a literal.
func TestFirewallDialsOnlyTheFreeAnswer(t *testing.T) {
	for name, answers := range map[string][]string{
		"blocked first": {"175.45.178.9", "198.51.100.4"},
		"blocked last":  {"198.51.100.4", "2400:fd00::1"},
	} {
		t.Run(name, func(t *testing.T) {
			up := &upstream{}
			e := newEnv(t, up, envOptions{lookup: lookupOf(answers...)})
			e.startWithBlocks(wire.ModeAllowlist, testBlocks)
			out := e.do(header("http", plainHost, 80, ruleOpen, ""), plainGet)
			if status(t, out) != 200 {
				t.Fatalf("answer %q", out)
			}
			if err := e.stop(); err != nil {
				t.Fatal(err)
			}
			up.mu.Lock()
			dials := append([]string(nil), up.dials...)
			up.mu.Unlock()
			if len(dials) != 1 || dials[0] != "198.51.100.4:80" {
				t.Fatalf("dials %v", dials)
			}
		})
	}
}

// TestFirewallNoRetryToABlockedAnswer: when the free answers fail to
// connect, the blocked one is still never dialled.
func TestFirewallNoRetryToABlockedAnswer(t *testing.T) {
	var dials []string
	dial := func(_ context.Context, _ *netcheck.Guard, _, address string) (net.Conn, error) {
		dials = append(dials, address)
		return nil, errors.New("connection refused")
	}
	e := newEnv(t, nil, envOptions{dial: dial,
		lookup: lookupOf("198.51.100.4", "175.45.178.9", "198.51.100.5", "2400:fd00::2")})
	e.startWithBlocks(wire.ModeAllowlist, testBlocks)
	out := e.do(header("http", plainHost, 80, ruleOpen, ""), plainGet)
	if status(t, out) != 502 {
		t.Fatalf("answer %q", out)
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	if strings.Join(dials, " ") != "198.51.100.4:80 198.51.100.5:80" {
		t.Fatalf("dials %v", dials)
	}
}

// TestFirewallAddressRuleWinsTheReason: with every answer blocked, an
// address rule names the refusal over a country rule.
func TestFirewallAddressRuleWinsTheReason(t *testing.T) {
	up := &upstream{}
	e := newEnv(t, up, envOptions{lookup: lookupOf("175.45.178.9", "203.0.113.7", "2400:fd00::1")})
	e.startWithBlocks(wire.ModeAllowlist, testBlocks)
	out := e.do(header("http", plainHost, 80, ruleOpen, ""), plainGet)
	refused(t, e, out, 403, 0, "")
	if r := firewallRecord(t, e); r.Reason != "firewall-address" || r.Address != "203.0.113.7" {
		t.Fatalf("record %+v", r)
	}
}

// TestFirewallChecksADirectAddressInOpenMode: a request to an address, not
// a name, is checked too, and the resolver is not asked.
func TestFirewallChecksADirectAddressInOpenMode(t *testing.T) {
	for name, c := range map[string]struct {
		host string
		want int
	}{"blocked v4": {"175.45.177.1", 403}, "free v4": {"198.51.100.9", 200}, "blocked v6": {"2001:db8:66::1", 403}} {
		t.Run(name, func(t *testing.T) {
			up := &upstream{}
			asked := false
			// Only the NAT64 name may be asked; it fails,
			// so a plain IPv6 literal is refused (fail closed).
			lookup := func(_ context.Context, _, name string) ([]netip.Addr, error) {
				if name != "ipv4only.arpa" {
					asked = true
				}
				return nil, errors.New("no")
			}
			e := newEnv(t, up, envOptions{lookup: lookup})
			e.startWithBlocks(wire.ModeOpen, testBlocks)
			hostHeader := c.host
			if strings.Contains(c.host, ":") {
				hostHeader = "[" + c.host + "]"
			}
			out := e.do(header("http", c.host, 80, "", ""), "GET / HTTP/1.1\r\nhost: "+hostHeader+"\r\n\r\n")
			want := 0
			if c.want == 200 {
				want = 1
			}
			refused(t, e, out, c.want, want, "")
			if asked {
				t.Fatal("the resolver was asked for an address")
			}
		})
	}
}

// TestFirewallGuardStillDecidesFirst: a private answer still refuses the
// whole connection, as netcheck does, even when the firewall would drop it.
func TestFirewallGuardStillDecidesFirst(t *testing.T) {
	blocks := wire.BlockRanges{Part: 1, Parts: 1, Total: 1, Ranges: []wire.BlockRange{
		{From: "10.0.0.0", To: "10.255.255.255", Reason: wire.BlockReasonAddress},
	}}
	up := &upstream{}
	e := newEnv(t, up, envOptions{lookup: lookupOf("10.1.2.3", "198.51.100.4")})
	e.startWithBlocks(wire.ModeAllowlist, blocks)
	out := e.do(header("http", plainHost, 80, ruleOpen, ""), plainGet)
	refused(t, e, out, 403, 0, "")
	if !strings.Contains(out, ReasonUpstreamRefused) {
		t.Fatalf("answer %q", out)
	}
}

// TestNoFirewallKeepsTheGuardDial: without ranges the configured dial gets
// each checked address as a literal, never the name.
func TestNoFirewallKeepsTheGuardDial(t *testing.T) {
	up := &upstream{}
	e := newEnv(t, up, envOptions{})
	e.startWithBlocks(wire.ModeAllowlist)
	out := e.do(header("http", plainHost, 80, ruleOpen, ""), plainGet)
	if status(t, out) != 200 {
		t.Fatalf("answer %q", out)
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	if up.dials[0] != testUpstreamAddr+":80" {
		t.Fatalf("dials %v", up.dials)
	}
}

// TestFirewallFramesRefused: block-ranges out of place or out of form ends
// the run with a control error, before any stream is served.
func TestFirewallFramesRefused(t *testing.T) {
	r := func(from, to string) wire.BlockRange {
		return wire.BlockRange{From: from, To: to, Reason: wire.BlockReasonAddress}
	}
	enc := func(m wire.Message) []byte {
		p, err := wire.Encode(m)
		if err != nil {
			t.Fatal(err)
		}
		return p
	}
	oversized := func() []byte {
		var b strings.Builder
		b.WriteString(`{"version":1,"type":"block-ranges","body":{"part":1,"parts":1,"total":4097,"ranges":[`)
		for i := 0; i <= wire.MaxBlockRangesPerFrame; i++ {
			if i > 0 {
				b.WriteString(",")
			}
			a := netip.AddrFrom4([4]byte{1, byte(i >> 8), byte(i), 0}).String()
			b.WriteString(`{"from":"` + a + `","to":"` + a + `","reason":"firewall-address"}`)
		}
		b.WriteString(`]}}`)
		return []byte(b.String())
	}
	config, start := enc(testConfig()), enc(testStart(wire.ModeAllowlist))
	configOf := func(n int) []byte {
		c := testConfig()
		c.BlockRanges = n
		return enc(c)
	}
	cases := map[string]struct {
		started bool // the run starts first, with testBlocks or with none
		blocks  bool
		frames  [][]byte
	}{
		"after the start":                {started: true, blocks: true, frames: [][]byte{enc(testBlocks)}},
		"after the start without blocks": {started: true, frames: [][]byte{enc(testBlocks)}},
		"before the config":              {frames: [][]byte{enc(testBlocks), config, start}},
		"last part missing": {frames: [][]byte{configOf(2),
			enc(wire.BlockRanges{Part: 1, Parts: 2, Total: 2, Ranges: []wire.BlockRange{r("1.0.0.0", "1.0.0.1")}}), start}},
		"unsorted across parts": {frames: [][]byte{configOf(2),
			enc(wire.BlockRanges{Part: 1, Parts: 2, Total: 2, Ranges: []wire.BlockRange{r("2.0.0.0", "2.0.0.1")}}),
			enc(wire.BlockRanges{Part: 2, Parts: 2, Total: 2, Ranges: []wire.BlockRange{r("1.0.0.0", "1.0.0.1")}}), start}},
		"overlapping across parts": {frames: [][]byte{configOf(2),
			enc(wire.BlockRanges{Part: 1, Parts: 2, Total: 2, Ranges: []wire.BlockRange{r("1.0.0.0", "1.0.0.9")}}),
			enc(wire.BlockRanges{Part: 2, Parts: 2, Total: 2, Ranges: []wire.BlockRange{r("1.0.0.9", "1.0.0.10")}}), start}},
		"malformed": {frames: [][]byte{configOf(1),
			[]byte(`{"version":1,"type":"block-ranges","body":{"part":1,"parts":1,"total":1,"ranges":[{"from":"1.0.0.9","to":"1.0.0.1","reason":"firewall-address"}]}}`), start}},
		"oversized": {frames: [][]byte{configOf(4097), oversized(), start}},
		// The config announced ranges and none or fewer came.
		"announced, none arrived":   {frames: [][]byte{configOf(4), start}},
		"announced, fewer arrived":  {frames: [][]byte{configOf(5), enc(testBlocks), start}},
		"none announced, some came": {frames: [][]byte{config, enc(testBlocks), start}},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			e := newEnv(t, &upstream{}, envOptions{})
			if c.started {
				if c.blocks {
					e.startWithBlocks(wire.ModeAllowlist, testBlocks)
				} else {
					e.startWithBlocks(wire.ModeAllowlist)
				}
			}
			// The injector stops reading at the refused frame, so a later
			// write would wait for ever; the frames go from their own
			// goroutine, which ends when wait closes the pipe.
			go func() {
				for _, f := range c.frames {
					if e.cw.WriteFrame(f) != nil {
						return
					}
				}
			}()
			err := e.wait()
			if err == nil {
				t.Fatal("the run went on")
			}
			if !errors.Is(err, ErrControlFrame) && !errors.Is(err, ErrConfigFirst) {
				t.Fatalf("error %v", err)
			}
		})
	}
}

// nat64Lookup answers ipv4only.arpa with v4only (an error when it is nil
// and fail is set, "no such host" otherwise) and every other name with
// answers. It counts the questions for ipv4only.arpa.
type nat64Lookup struct {
	mu      sync.Mutex
	v4only  []string
	fail    bool
	answers []string
	asked   int
}

func (l *nat64Lookup) lookup(_ context.Context, _, name string) ([]netip.Addr, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	list := l.answers
	if name == "ipv4only.arpa" {
		l.asked++
		if l.fail {
			return nil, errors.New("server misbehaving")
		}
		if len(l.v4only) == 0 {
			return nil, &net.DNSError{Err: "no such host", Name: name, IsNotFound: true}
		}
		list = l.v4only
	}
	var out []netip.Addr
	for _, a := range list {
		out = append(out, netip.MustParseAddr(a))
	}
	return out, nil
}

// TestFirewallNAT64OfTheNetwork: on a network whose DNS64 uses its own
// prefix, a synthesised answer that carries a blocked IPv4 address is
// refused, and a free one is dialled.
func TestFirewallNAT64OfTheNetwork(t *testing.T) {
	for name, c := range map[string]struct {
		lookup  *nat64Lookup
		status  int
		reason  string
		dialled string
	}{
		"learned prefix, blocked": {lookup: &nat64Lookup{v4only: []string{"2001:db8:64::192.0.0.170"},
			answers: []string{"2001:db8:64::af2d:b209"}}, status: 403, reason: "firewall-country: KP"},
		"learned /64 prefix, blocked": {lookup: &nat64Lookup{v4only: []string{"2001:db8:122:344:c0:0:aa00:0"},
			answers: []string{"2001:db8:122:344:af:2db2:900:0"}}, status: 403, reason: "firewall-country: KP"},
		"learned prefix, free": {lookup: &nat64Lookup{v4only: []string{"2001:db8:64::192.0.0.170"},
			answers: []string{"2001:db8:64::c633:6404"}}, status: 200, dialled: "[2001:db8:64::c633:6404]:80"},
		"lookup failed, only IPv6": {lookup: &nat64Lookup{fail: true,
			answers: []string{"2001:db8:64::af2d:b209"}}, status: 403, reason: ReasonUpstreamRefused},
		"lookup failed, IPv4 left": {lookup: &nat64Lookup{fail: true,
			answers: []string{"2001:db8:64::c633:6404", "198.51.100.4"}}, status: 200, dialled: "198.51.100.4:80"},
		"no prefix, A blocked, synthesised AAAA": {lookup: &nat64Lookup{
			answers: []string{"175.45.178.9", "2001:db8:64::af2d:b209"}}, status: 403, reason: "firewall-country: KP"},
		"no prefix, plain IPv6 free": {lookup: &nat64Lookup{
			answers: []string{"2001:db8:64::c633:6404"}}, status: 200, dialled: "[2001:db8:64::c633:6404]:80"},
	} {
		t.Run(name, func(t *testing.T) {
			up := &upstream{}
			e := newEnv(t, up, envOptions{lookup: c.lookup.lookup})
			e.startWithBlocks(wire.ModeAllowlist, testBlocks)
			out := e.do(header("http", plainHost, 80, ruleOpen, ""), plainGet)
			if status(t, out) != c.status {
				t.Fatalf("answer %q", out)
			}
			if c.reason != "" && !strings.Contains(out, c.reason) {
				t.Fatalf("answer %q", out)
			}
			if err := e.stop(); err != nil {
				t.Fatal(err)
			}
			up.mu.Lock()
			dials := strings.Join(up.dials, " ")
			up.mu.Unlock()
			if dials != c.dialled {
				t.Fatalf("dials %q, want %q", dials, c.dialled)
			}
		})
	}
}

// TestFirewallNAT64GuardsThePrivateAddress: an answer inside the learned
// prefix that carries a private IPv4 address is refused by the guard.
func TestFirewallNAT64GuardsThePrivateAddress(t *testing.T) {
	l := &nat64Lookup{v4only: []string{"2001:db8:64::192.0.0.171"}, answers: []string{"2001:db8:64::a01:203"}}
	up := &upstream{}
	e := newEnv(t, up, envOptions{lookup: l.lookup})
	e.startWithBlocks(wire.ModeAllowlist, testBlocks)
	out := e.do(header("http", plainHost, 80, ruleOpen, ""), plainGet)
	refused(t, e, out, 403, 0, "")
	if !strings.Contains(out, ReasonUpstreamRefused) {
		t.Fatalf("answer %q", out)
	}
}

// TestFirewallNAT64PrefixIsKeptAMinute: the prefixes are learned once per
// minute of the server's clock; a failed lookup is asked again.
func TestFirewallNAT64PrefixIsKeptAMinute(t *testing.T) {
	var mu sync.Mutex
	now := time.Unix(1764633600, 0)
	clock := func() time.Time { mu.Lock(); defer mu.Unlock(); return now }
	l := &nat64Lookup{v4only: []string{"2001:db8:64::192.0.0.170"}, answers: []string{"2001:db8:64::c633:6404"}}
	e := newEnv(t, &upstream{}, envOptions{lookup: l.lookup, now: clock})
	e.startWithBlocks(wire.ModeAllowlist, testBlocks)
	ctx := context.Background()
	for range 2 {
		if _, err := e.srv.nat64Prefixes(ctx); err != nil {
			t.Fatal(err)
		}
	}
	if l.asked != 1 {
		t.Fatalf("asked %d times within the minute", l.asked)
	}
	mu.Lock()
	now = now.Add(nat64TTL)
	mu.Unlock()
	l.mu.Lock()
	l.fail = true
	l.mu.Unlock()
	for range 2 {
		if _, err := e.srv.nat64Prefixes(ctx); err == nil {
			t.Fatal("a failed lookup gave prefixes")
		}
	}
	if l.asked != 3 {
		t.Fatalf("a failure was kept: asked %d times", l.asked)
	}
}
