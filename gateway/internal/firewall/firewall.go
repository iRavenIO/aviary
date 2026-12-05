// Package firewall is the run's block list by address and by country (plan
// wave 13, rulings M3 to M5). It holds sorted ranges of IPv4 and IPv6
// addresses and answers, with one binary search, whether an address is
// blocked and why.
//
// It is not part of netcheck: netcheck is a byte-for-byte copy of the image
// builder's package and holds the fixed private ranges only. av-injector asks
// this package after netcheck.Guard passed an address and before the dial.
//
// The ranges come from aviaryd in block-ranges frames. A Builder takes the
// parts in order and refuses a part that is out of order, overlaps or is
// unsorted, so a Set is always sorted and has no overlap. aviaryd has already
// cut every country range around the address ranges, so an address rule wins
// the reason over a country rule.
package firewall

import (
	"errors"
	"fmt"
	"net/netip"
	"slices"
	"sort"

	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// The reasons of a verdict. They are the words of the record (ruling M5).
const (
	ReasonAddress = wire.BlockReasonAddress
	ReasonCountry = wire.BlockReasonCountry
)

// Verdict is the answer for one address.
type Verdict struct {
	// Blocked is false when the address may be dialled.
	Blocked bool
	// Reason is ReasonAddress or ReasonCountry when Blocked.
	Reason string
	// Country is the ISO 3166 code for ReasonCountry.
	Country string
}

// Text is the reason of a refusal as the record carries it:
// "firewall-address", or "firewall-country: KP".
func (v Verdict) Text() string {
	if v.Country != "" {
		return v.Reason + ": " + v.Country
	}
	return v.Reason
}

// stronger reports whether v should name the refusal instead of w: a
// blocked verdict over an allowed one, an address rule over a country rule.
func (v Verdict) stronger(w Verdict) bool {
	if !v.Blocked {
		return false
	}
	if !w.Blocked {
		return true
	}
	return v.Reason == ReasonAddress && w.Reason != ReasonAddress
}

type tag struct {
	reason  string
	country string
}

type range4 struct {
	from, to uint32
	tag      tag
}

type u128 struct{ hi, lo uint64 }

func (a u128) less(b u128) bool { return a.hi < b.hi || (a.hi == b.hi && a.lo < b.lo) }

func of16(a netip.Addr) u128 {
	b := a.As16()
	var v u128
	for i := 0; i < 8; i++ {
		v.hi = v.hi<<8 | uint64(b[i])
		v.lo = v.lo<<8 | uint64(b[8+i])
	}
	return v
}

func of4(a netip.Addr) uint32 {
	b := a.As4()
	return uint32(b[0])<<24 | uint32(b[1])<<16 | uint32(b[2])<<8 | uint32(b[3])
}

type range6 struct {
	from, to u128
	tag      tag
}

// Set is a finished, read-only block list. The zero Set and a nil *Set
// block nothing.
type Set struct {
	v4 []range4
	v6 []range6
}

// Len is the number of ranges.
func (s *Set) Len() int {
	if s == nil {
		return 0
	}
	return len(s.v4) + len(s.v6)
}

// Empty reports whether the set blocks nothing.
func (s *Set) Empty() bool { return s.Len() == 0 }

var (
	nat64WellKnown = netip.MustParsePrefix("64:ff9b::/96")
	sixToFour      = netip.MustParsePrefix("2002::/16")
)

// NAT64Lengths are the prefix lengths of RFC 6052, section 2.2.
var NAT64Lengths = [...]int{32, 40, 48, 56, 64, 96}

// Embedded returns the IPv4 address an IPv6 address carries after a NAT64
// prefix of bits bits (RFC 6052, section 2.2): the four bytes that follow
// the prefix, with byte 8 (bits 64 to 71, the "u" octet) skipped. It is
// false when bits is not one of NAT64Lengths or a is not plain IPv6.
func Embedded(a netip.Addr, bits int) (netip.Addr, bool) {
	if !a.Is6() || a.Is4In6() || !slices.Contains(NAT64Lengths[:], bits) {
		return netip.Addr{}, false
	}
	b := a.As16()
	var v [4]byte
	n := 0
	for i := bits / 8; n < 4; i++ {
		if i == 8 {
			continue
		}
		v[n] = b[i]
		n++
	}
	return netip.AddrFrom4(v), true
}

// The two addresses of ipv4only.arpa (RFC 7050, section 2.2).
var (
	ipv4onlyA = netip.AddrFrom4([4]byte{192, 0, 0, 170})
	ipv4onlyB = netip.AddrFrom4([4]byte{192, 0, 0, 171})
)

// NAT64Name is the name whose IPv6 answers show the network's NAT64
// prefixes (RFC 7050).
const NAT64Name = "ipv4only.arpa"

// NAT64Prefixes returns the NAT64 prefixes the IPv6 answers for
// ipv4only.arpa show (RFC 7050, section 3): for every answer and every
// length of RFC 6052, the prefix when the address carries 192.0.0.170 or
// 192.0.0.171 at that length. Every match is kept, so an answer that fits
// two lengths is checked at both (more checks, never fewer).
func NAT64Prefixes(answers []netip.Addr) []netip.Prefix {
	var out []netip.Prefix
	for _, a := range answers {
		a = a.WithZone("")
		for _, bits := range NAT64Lengths {
			v, ok := Embedded(a, bits)
			if !ok || (v != ipv4onlyA && v != ipv4onlyB) {
				continue
			}
			if bits < 96 && a.As16()[8] != 0 {
				continue
			}
			p, err := a.Prefix(bits)
			if err == nil && !slices.Contains(out, p) {
				out = append(out, p)
			}
		}
	}
	return out
}

// Reached returns the IPv4 addresses a reaches through a NAT64 prefix of
// nat64 that holds it.
func Reached(a netip.Addr, nat64 []netip.Prefix) []netip.Addr {
	a = a.WithZone("")
	var out []netip.Addr
	for _, p := range nat64 {
		if p.Contains(a) {
			if v, ok := Embedded(a, p.Bits()); ok {
				out = append(out, v)
			}
		}
	}
	return out
}

// candidates are the address and every IPv4 address it reaches: the
// IPv4-mapped form is IPv4; the IPv4-compatible form ::a.b.c.d is checked
// as a.b.c.d too, as netcheck does; a NAT64 (the well-known prefix and
// every prefix of nat64) or 6to4 address reaches the IPv4 address it
// carries, so a block of that IPv4 address holds for it too.
func candidates(a netip.Addr, nat64 []netip.Prefix) []netip.Addr {
	a = a.WithZone("")
	if a.Is4In6() {
		return []netip.Addr{a.Unmap()}
	}
	out := []netip.Addr{a}
	if a.Is6() {
		b := a.As16()
		if [12]byte(b[:12]) == ([12]byte{}) {
			out = append(out, netip.AddrFrom4([4]byte{b[12], b[13], b[14], b[15]}))
		}
		if nat64WellKnown.Contains(a) {
			out = append(out, netip.AddrFrom4([4]byte{b[12], b[13], b[14], b[15]}))
		}
		if sixToFour.Contains(a) {
			out = append(out, netip.AddrFrom4([4]byte{b[2], b[3], b[4], b[5]}))
		}
		out = append(out, Reached(a, nat64)...)
	}
	return out
}

// Check returns the verdict for a. An invalid address is blocked with
// ReasonAddress, so a value that cannot be read is never dialled.
func (s *Set) Check(a netip.Addr) Verdict { return s.CheckVia(a, nil) }

// CheckVia is Check on a network whose NAT64 prefixes are nat64: an
// address inside one of them is also checked as the IPv4 address it
// carries.
func (s *Set) CheckVia(a netip.Addr, nat64 []netip.Prefix) Verdict {
	if !a.IsValid() {
		return Verdict{Blocked: true, Reason: ReasonAddress}
	}
	if s.Empty() {
		return Verdict{}
	}
	var best Verdict
	for _, c := range candidates(a, nat64) {
		if v := s.one(c); v.stronger(best) {
			best = v
		}
	}
	return best
}

// CheckEmbedded checks the IPv4 address a plain IPv6 address would carry
// at every length of RFC 6052, and returns the strongest blocked verdict.
// It is for the IPv6 answers of a name whose IPv4 answers the set blocked:
// on a network with a NAT64 prefix that could not be learned, a synthesised
// answer carries the blocked IPv4 address at one of these places.
func (s *Set) CheckEmbedded(a netip.Addr) Verdict {
	a = a.WithZone("")
	if s.Empty() || !a.Is6() || a.Is4In6() {
		return Verdict{}
	}
	var best Verdict
	for _, bits := range NAT64Lengths {
		if v4, ok := Embedded(a, bits); ok {
			if v := s.one(v4); v.stronger(best) {
				best = v
			}
		}
	}
	return best
}

func (s *Set) one(a netip.Addr) Verdict {
	var t *tag
	if a.Is4() {
		x := of4(a)
		// The first range that ends at or above x.
		i := sort.Search(len(s.v4), func(i int) bool { return s.v4[i].to >= x })
		if i < len(s.v4) && s.v4[i].from <= x {
			t = &s.v4[i].tag
		}
	} else {
		x := of16(a)
		i := sort.Search(len(s.v6), func(i int) bool { return !s.v6[i].to.less(x) })
		if i < len(s.v6) && !x.less(s.v6[i].from) {
			t = &s.v6[i].tag
		}
	}
	if t == nil {
		return Verdict{}
	}
	return Verdict{Blocked: true, Reason: t.reason, Country: t.country}
}

// ErrRanges wraps every refusal of a block-ranges part.
var ErrRanges = errors.New("firewall: block ranges refused")

// Builder takes the block-ranges parts of one run, in order.
type Builder struct {
	set   Set
	part  int
	parts int
	total int
	last  netip.Addr
	have  bool
}

// Add takes the next part. A part out of order, one whose parts or total
// differ from the first part's, one whose ranges are not above every range
// before them, and one that brings more ranges than the total, are refused.
// The message was already checked on its own by wire.
func (b *Builder) Add(m wire.BlockRanges) error {
	if err := m.Validate(); err != nil {
		return fmt.Errorf("%w: %w", ErrRanges, err)
	}
	if b.part == 0 {
		b.parts, b.total = m.Parts, m.Total
	} else if m.Parts != b.parts || m.Total != b.total {
		return fmt.Errorf("%w: parts or total differ from the first part", ErrRanges)
	}
	if m.Part != b.part+1 {
		return fmt.Errorf("%w: part %d after part %d", ErrRanges, m.Part, b.part)
	}
	if b.set.Len()+len(m.Ranges) > b.total {
		return fmt.Errorf("%w: more ranges than the total", ErrRanges)
	}
	for i, r := range m.Ranges {
		from, to, err := r.Parse(fmt.Sprintf("ranges[%d]", i))
		if err != nil {
			return fmt.Errorf("%w: %w", ErrRanges, err)
		}
		if b.have && !wire.BlockAfter(b.last, from) {
			return fmt.Errorf("%w: ranges[%d] is not above the range before it", ErrRanges, i)
		}
		t := tag{reason: r.Reason, country: r.Country}
		if from.Is4() {
			b.set.v4 = append(b.set.v4, range4{from: of4(from), to: of4(to), tag: t})
		} else {
			b.set.v6 = append(b.set.v6, range6{from: of16(from), to: of16(to), tag: t})
		}
		b.last, b.have = to, true
	}
	b.part = m.Part
	return nil
}

// Started reports whether a part was taken.
func (b *Builder) Started() bool { return b.part > 0 }

// Finish returns the set. expected is the number of ranges the injector's
// config announced. A list whose number differs from it, whose last part
// did not arrive or whose total did not arrive is refused: a block that
// cannot be enforced in full must not pass. With no part and nothing
// expected the set is empty.
func (b *Builder) Finish(expected int) (*Set, error) {
	if b.part == 0 {
		if expected != 0 {
			return nil, fmt.Errorf("%w: %d ranges announced and none arrived", ErrRanges, expected)
		}
		return &Set{}, nil
	}
	if b.part != b.parts || b.set.Len() != b.total {
		return nil, fmt.Errorf("%w: %d of %d parts and %d of %d ranges arrived", ErrRanges,
			b.part, b.parts, b.set.Len(), b.total)
	}
	if b.total != expected {
		return nil, fmt.Errorf("%w: %d ranges announced and %d arrived", ErrRanges, expected, b.total)
	}
	s := b.set
	b.set = Set{}
	return &s, nil
}
