package firewall

import (
	"errors"
	"net/netip"
	"slices"
	"testing"

	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

func addr(r, from, to string) wire.BlockRange {
	return wire.BlockRange{From: from, To: to, Reason: wire.BlockReasonAddress}
}

func country(code, from, to string) wire.BlockRange {
	return wire.BlockRange{From: from, To: to, Reason: wire.BlockReasonCountry, Country: code}
}

func one(t *testing.T, ranges ...wire.BlockRange) *Set {
	t.Helper()
	var b Builder
	if err := b.Add(wire.BlockRanges{Part: 1, Parts: 1, Total: len(ranges), Ranges: ranges}); err != nil {
		t.Fatal(err)
	}
	s, err := b.Finish(len(ranges))
	if err != nil {
		t.Fatal(err)
	}
	return s
}

func TestCheckIPv4IPv6AndMapped(t *testing.T) {
	s := one(t,
		addr("", "1.2.3.0", "1.2.3.255"),
		country("KP", "175.45.176.0", "175.45.179.255"),
		country("KP", "2001:db8:1::", "2001:db8:1:ffff:ffff:ffff:ffff:ffff"),
		addr("", "2001:db8:2::5", "2001:db8:2::5"),
	)
	cases := map[string]Verdict{
		"1.2.3.0":                {true, ReasonAddress, ""},
		"1.2.3.255":              {true, ReasonAddress, ""},
		"1.2.4.0":                {},
		"1.2.2.255":              {},
		"175.45.178.9":           {true, ReasonCountry, "KP"},
		"::ffff:175.45.178.9":    {true, ReasonCountry, "KP"},
		"::ffff:1.2.3.4":         {true, ReasonAddress, ""},
		"2001:db8:1::9":          {true, ReasonCountry, "KP"},
		"2001:db8:1:ffff::1":     {true, ReasonCountry, "KP"},
		"2001:db8:2::5":          {true, ReasonAddress, ""},
		"2001:db8:2::6":          {},
		"2001:db8::1":            {},
		"64:ff9b::175.45.178.9":  {true, ReasonCountry, "KP"},
		"2002:af2d:b209::1":      {true, ReasonCountry, "KP"},
		"64:ff9b::1.2.3.4":       {true, ReasonAddress, ""},
		"8.8.8.8":                {},
		"255.255.255.255":        {},
		"0.0.0.0":                {},
		"ffff:ffff:ffff:ffff::1": {},
	}
	for text, want := range cases {
		if got := s.Check(netip.MustParseAddr(text)); got != want {
			t.Errorf("%s: %+v, want %+v", text, got, want)
		}
	}
	if v := s.Check(netip.Addr{}); !v.Blocked {
		t.Error("an invalid address is not blocked")
	}
	if got := (Verdict{true, ReasonCountry, "KP"}).Text(); got != "firewall-country: KP" {
		t.Errorf("text %q", got)
	}
	if got := (Verdict{true, ReasonAddress, ""}).Text(); got != "firewall-address" {
		t.Errorf("text %q", got)
	}
}

func TestEmptySetBlocksNothing(t *testing.T) {
	var b Builder
	s, err := b.Finish(0)
	if err != nil || !s.Empty() || s.Check(netip.MustParseAddr("1.2.3.4")).Blocked {
		t.Fatalf("%v %v", s, err)
	}
	var nilSet *Set
	if nilSet.Check(netip.MustParseAddr("1.2.3.4")).Blocked {
		t.Fatal("nil set blocks")
	}
}

// TestBinarySearchOverManyRanges checks every edge of many ranges against a
// linear scan.
func TestBinarySearchOverManyRanges(t *testing.T) {
	var rs []wire.BlockRange
	for i := 0; i < 3000; i++ {
		a := netip.AddrFrom4([4]byte{byte(i >> 8), byte(i), 10, 0})
		z := netip.AddrFrom4([4]byte{byte(i >> 8), byte(i), 10, 255})
		rs = append(rs, country("CN", a.String(), z.String()))
	}
	s := one(t, rs...)
	for i := 0; i < 3000; i += 7 {
		for _, c := range []struct {
			b       [4]byte
			blocked bool
		}{
			{[4]byte{byte(i >> 8), byte(i), 10, 0}, true},
			{[4]byte{byte(i >> 8), byte(i), 10, 255}, true},
			{[4]byte{byte(i >> 8), byte(i), 9, 255}, false},
			{[4]byte{byte(i >> 8), byte(i), 11, 0}, false},
		} {
			if got := s.Check(netip.AddrFrom4(c.b)).Blocked; got != c.blocked {
				t.Fatalf("%v: blocked %v", c.b, got)
			}
		}
	}
}

func TestBuilderRefusesBadParts(t *testing.T) {
	r1 := country("KP", "1.0.0.0", "1.0.0.255")
	r2 := country("KP", "2.0.0.0", "2.0.0.255")
	r3 := country("KP", "3.0.0.0", "3.0.0.255")
	cases := map[string][]wire.BlockRanges{
		"part 2 first":        {{Part: 2, Parts: 2, Total: 2, Ranges: []wire.BlockRange{r1}}},
		"part repeated":       {{Part: 1, Parts: 2, Total: 2, Ranges: []wire.BlockRange{r1}}, {Part: 1, Parts: 2, Total: 2, Ranges: []wire.BlockRange{r2}}},
		"parts change":        {{Part: 1, Parts: 2, Total: 2, Ranges: []wire.BlockRange{r1}}, {Part: 2, Parts: 3, Total: 2, Ranges: []wire.BlockRange{r2}}},
		"total change":        {{Part: 1, Parts: 2, Total: 2, Ranges: []wire.BlockRange{r1}}, {Part: 2, Parts: 2, Total: 3, Ranges: []wire.BlockRange{r2}}},
		"over total":          {{Part: 1, Parts: 1, Total: 1, Ranges: []wire.BlockRange{r1, r2}}},
		"unsorted across":     {{Part: 1, Parts: 2, Total: 2, Ranges: []wire.BlockRange{r2}}, {Part: 2, Parts: 2, Total: 2, Ranges: []wire.BlockRange{r1}}},
		"overlap across":      {{Part: 1, Parts: 2, Total: 2, Ranges: []wire.BlockRange{r2}}, {Part: 2, Parts: 2, Total: 2, Ranges: []wire.BlockRange{country("KP", "2.0.0.255", "2.0.1.0")}}},
		"same range twice":    {{Part: 1, Parts: 2, Total: 2, Ranges: []wire.BlockRange{r3}}, {Part: 2, Parts: 2, Total: 2, Ranges: []wire.BlockRange{r3}}},
		"v6 then v4 across":   {{Part: 1, Parts: 2, Total: 2, Ranges: []wire.BlockRange{country("KP", "2001:db8::", "2001:db8::ff")}}, {Part: 2, Parts: 2, Total: 2, Ranges: []wire.BlockRange{r1}}},
		"overlap in one part": {{Part: 1, Parts: 1, Total: 2, Ranges: []wire.BlockRange{r1, country("KP", "1.0.0.128", "1.0.1.0")}}},
	}
	for name, parts := range cases {
		var b Builder
		var err error
		for _, p := range parts {
			if err = b.Add(p); err != nil {
				break
			}
		}
		if err == nil {
			_, err = b.Finish(parts[0].Total)
		}
		if !errors.Is(err, ErrRanges) {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func TestBuilderRefusesAnUnfinishedList(t *testing.T) {
	var b Builder
	if err := b.Add(wire.BlockRanges{Part: 1, Parts: 2, Total: 2, Ranges: []wire.BlockRange{country("KP", "1.0.0.0", "1.0.0.1")}}); err != nil {
		t.Fatal(err)
	}
	if _, err := b.Finish(2); !errors.Is(err, ErrRanges) {
		t.Fatalf("a list without its last part was taken: %v", err)
	}
	var c Builder
	if err := c.Add(wire.BlockRanges{Part: 1, Parts: 1, Total: 2, Ranges: []wire.BlockRange{country("KP", "1.0.0.0", "1.0.0.1")}}); err != nil {
		t.Fatal(err)
	}
	if _, err := c.Finish(2); !errors.Is(err, ErrRanges) {
		t.Fatalf("a list short of its total was taken: %v", err)
	}
}

func TestBuilderTakesManyParts(t *testing.T) {
	var b Builder
	n := 0
	for p := 1; p <= 3; p++ {
		var rs []wire.BlockRange
		for i := 0; i < wire.MaxBlockRangesPerFrame; i++ {
			v := netip.AddrFrom4([4]byte{byte(p), byte(i >> 8), byte(i), 0})
			rs = append(rs, country("US", v.String(), v.String()))
			n++
		}
		if err := b.Add(wire.BlockRanges{Part: p, Parts: 3, Total: 3 * wire.MaxBlockRangesPerFrame, Ranges: rs}); err != nil {
			t.Fatal(err)
		}
	}
	s, err := b.Finish(n)
	if err != nil || s.Len() != n {
		t.Fatalf("%v %d", err, s.Len())
	}
	if !s.Check(netip.MustParseAddr("3.15.255.0")).Blocked || s.Check(netip.MustParseAddr("3.15.255.1")).Blocked {
		t.Fatal("wrong verdict in the last part")
	}
}

// TestBuilderRefusesAnotherCount: the config announced a number of ranges;
// none or another number arriving fails (review 2, L-4).
func TestBuilderRefusesAnotherCount(t *testing.T) {
	var none Builder
	if _, err := none.Finish(3); !errors.Is(err, ErrRanges) {
		t.Fatalf("no part while 3 were announced: %v", err)
	}
	var b Builder
	if err := b.Add(wire.BlockRanges{Part: 1, Parts: 1, Total: 1, Ranges: []wire.BlockRange{country("KP", "1.0.0.0", "1.0.0.1")}}); err != nil {
		t.Fatal(err)
	}
	if _, err := b.Finish(2); !errors.Is(err, ErrRanges) {
		t.Fatalf("1 range while 2 were announced: %v", err)
	}
	var c Builder
	if err := c.Add(wire.BlockRanges{Part: 1, Parts: 1, Total: 1, Ranges: []wire.BlockRange{country("KP", "1.0.0.0", "1.0.0.1")}}); err != nil {
		t.Fatal(err)
	}
	if _, err := c.Finish(0); !errors.Is(err, ErrRanges) {
		t.Fatalf("1 range while none were announced: %v", err)
	}
}

// TestIPv4CompatibleIsCheckedAsIPv4: ::a.b.c.d is checked as a.b.c.d, as
// netcheck does (review 2, L-1).
func TestIPv4CompatibleIsCheckedAsIPv4(t *testing.T) {
	s := one(t, country("KP", "175.45.176.0", "175.45.179.255"), addr("", "203.0.113.0", "203.0.113.255"))
	for text, want := range map[string]Verdict{
		"::203.0.113.7":  {true, ReasonAddress, ""},
		"::175.45.178.9": {true, ReasonCountry, "KP"},
		"::198.51.100.1": {},
		"1::203.0.113.7": {},
	} {
		if got := s.Check(netip.MustParseAddr(text)); got != want {
			t.Errorf("%s: %+v, want %+v", text, got, want)
		}
	}
}

// TestEmbeddedAtEveryLength: the IPv4 address sits where RFC 6052, section
// 2.4, puts it for each prefix length (its own examples, 192.0.2.33).
func TestEmbeddedAtEveryLength(t *testing.T) {
	want := netip.MustParseAddr("192.0.2.33")
	for bits, text := range map[int]string{
		32: "2001:db8:c000:221::",
		40: "2001:db8:1c0:2:21::",
		48: "2001:db8:122:c000:2:2100::",
		56: "2001:db8:122:3c0:0:221::",
		64: "2001:db8:122:344:c0:2:2100:0",
		96: "2001:db8:122:344::192.0.2.33",
	} {
		got, ok := Embedded(netip.MustParseAddr(text), bits)
		if !ok || got != want {
			t.Errorf("/%d %s: %v %v", bits, text, got, ok)
		}
	}
	for _, bits := range []int{0, 24, 72, 80, 88, 104, 128} {
		if _, ok := Embedded(netip.MustParseAddr("2001:db8::1"), bits); ok {
			t.Errorf("/%d taken", bits)
		}
	}
	if _, ok := Embedded(netip.MustParseAddr("192.0.2.33"), 96); ok {
		t.Error("an IPv4 address taken")
	}
}

// TestNAT64PrefixesFromIPv4Only: the prefixes are learned from the answers
// for ipv4only.arpa at every length; other answers give none.
func TestNAT64PrefixesFromIPv4Only(t *testing.T) {
	answers := []netip.Addr{
		netip.MustParseAddr("2001:db8:64::192.0.0.170"),
		netip.MustParseAddr("2001:db8:64::192.0.0.171"),
		netip.MustParseAddr("2001:db8:122:344:c0:0:aa00:0"), // /64
		netip.MustParseAddr("2001:db8:c000:aa::"),          // /32
		netip.MustParseAddr("2001:db8::1"),
		netip.MustParseAddr("192.0.0.170"),
	}
	got := NAT64Prefixes(answers)
	want := []netip.Prefix{
		netip.MustParsePrefix("2001:db8:64::/96"),
		netip.MustParsePrefix("2001:db8:122:344::/64"),
		netip.MustParsePrefix("2001:db8::/32"),
	}
	if len(got) != len(want) {
		t.Fatalf("%v", got)
	}
	for _, p := range want {
		if !slices.Contains(got, p) {
			t.Fatalf("%v misses %v", got, p)
		}
	}
	// A /64 candidate with a non-zero u octet is not a prefix.
	if p := NAT64Prefixes([]netip.Addr{netip.MustParseAddr("2001:db8:122:344:ffc0:0:aa00:0")}); len(p) != 0 {
		t.Fatalf("u octet: %v", p)
	}
}

// TestCheckViaANetworkPrefix: a NAT64 prefix of the network carries a
// blocked IPv4 address; with the prefix learned it is blocked, without it
// only CheckEmbedded finds it (review 2, M-1).
func TestCheckViaANetworkPrefix(t *testing.T) {
	s := one(t, country("KP", "175.45.176.0", "175.45.179.255"))
	synth := netip.MustParseAddr("2001:db8:64::af2d:b209") // 175.45.178.9
	nat64 := []netip.Prefix{netip.MustParsePrefix("2001:db8:64::/96")}
	if v := s.Check(synth); v.Blocked {
		t.Fatalf("plain check: %+v", v)
	}
	if v := s.CheckVia(synth, nat64); v != (Verdict{true, ReasonCountry, "KP"}) {
		t.Fatalf("via the prefix: %+v", v)
	}
	if v := s.CheckVia(netip.MustParseAddr("2001:db8:65::af2d:b209"), nat64); v.Blocked {
		t.Fatalf("outside the prefix: %+v", v)
	}
	if v := s.CheckEmbedded(synth); v != (Verdict{true, ReasonCountry, "KP"}) {
		t.Fatalf("embedded: %+v", v)
	}
	// /64 synthesis: 175.45.178.9 at bytes 9 to 12.
	if v := s.CheckEmbedded(netip.MustParseAddr("2001:db8:1:2:af:2db2:900::")); !v.Blocked {
		t.Fatalf("embedded /64: %+v", v)
	}
	if v := s.CheckEmbedded(netip.MustParseAddr("2001:db8::1")); v.Blocked {
		t.Fatalf("embedded free: %+v", v)
	}
}
