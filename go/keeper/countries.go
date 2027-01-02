package keeper

import (
	"errors"
	"fmt"
	"net/netip"
	"os"
	"slices"
	"strings"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/defaults"
)

// Countries gives the ranges of the countries that a run may not reach. An error means that the rule cannot be carried
// out, and then the run does not start.
type Countries func(codes []string) ([]defaults.GeoRange, error)

// CountriesOf reads the table at path when a run blocks a country, and not before.
func CountriesOf(path string) Countries {
	return func(codes []string) ([]defaults.GeoRange, error) {
		b, err := os.ReadFile(path) //nolint:gosec // the table of the image
		if err != nil {
			return nil, errors.New("the country table of this keeper cannot be read")
		}
		table, err := defaults.ReadGeoTable(b)
		if err != nil {
			return nil, err
		}
		for _, c := range codes {
			if !table.Known(c) {
				return nil, fmt.Errorf("the country table (%s) does not have %.8q", strings.TrimSpace(table.Label), c)
			}
		}
		return table.Ranges(codes), nil
	}
}

// of gives no range for no country, and refuses a country without a table.
func (c Countries) of(codes []string) ([]defaults.GeoRange, error) {
	switch {
	case len(codes) == 0:
		return nil, nil
	case c == nil:
		return nil, errors.New("this keeper has no country table")
	}
	return c(codes)
}

var mapped = netip.MustParsePrefix("::ffff:0:0/96")

// span is a range of addresses with both ends. code is its country, and empty for an address that a rule names.
type span struct {
	from, to netip.Addr
	code     string
}

// blockSpans gives the ranges in the form of the injector: sorted, IPv4 before IPv6, and no two that share an address.
// An address that a rule names is one of that rule, also inside a blocked country, as on a Mac.
func blockSpans(prefixes []netip.Prefix, countries []defaults.GeoRange) []span {
	var spans []span
	for _, p := range prefixes {
		p = p.Masked()
		spans = append(spans, span{from: p.Addr(), to: lastOf(p)})
		if p.Addr().Is6() && p.Overlaps(mapped) { // such an address reaches the IPv4 host
			spans = append(spans, span{from: netip.IPv4Unspecified(), to: netip.AddrFrom4([4]byte{255, 255, 255, 255})})
		}
	}
	slices.SortFunc(spans, byStart)
	var named []span
	for _, s := range spans {
		if n := len(named); n > 0 && named[n-1].from.Is4() == s.from.Is4() && !named[n-1].to.Less(s.from) {
			if named[n-1].to.Less(s.to) {
				named[n-1].to = s.to
			}
			continue
		}
		named = append(named, s)
	}
	all, next := slices.Clone(named), 0
	for _, r := range slices.SortedFunc(slices.Values(countries), func(a, b defaults.GeoRange) int { return a.First.Compare(b.First) }) {
		from := r.First
		for next < len(named) && named[next].to.Less(from) {
			next++
		}
		open := true
		for i := next; open && i < len(named) && !r.Last.Less(named[i].from); i++ {
			if from.Less(named[i].from) {
				all = append(all, span{from, named[i].from.Prev(), r.Code})
			}
			if open = named[i].to.Less(r.Last); open {
				from = named[i].to.Next()
			}
		}
		if open {
			all = append(all, span{from, r.Last, r.Code})
		}
	}
	slices.SortFunc(all, byStart)
	return all
}

func byStart(a, b span) int { return a.from.Compare(b.from) }

// blockMessages puts the ranges into frames for the injector. It refuses them also when a policy opens private ranges.
func blockMessages(prefixes []netip.Prefix, countries []defaults.GeoRange) []pod.BlockRanges {
	var ranges []pod.BlockRange
	for _, s := range blockSpans(prefixes, countries) {
		r := pod.BlockRange{From: s.from.String(), To: s.to.String(), Reason: pod.BlockReasonAddress}
		if s.code != "" {
			r.Reason, r.Country = pod.BlockReasonCountry, s.code
		}
		ranges = append(ranges, r)
	}
	var out []pod.BlockRanges
	for part := range slices.Chunk(ranges, pod.MaxBlockRangesPerFrame) {
		out = append(out, pod.BlockRanges{Ranges: part, Total: len(ranges)})
	}
	for i := range out {
		out[i].Part, out[i].Parts = i+1, len(out)
	}
	return out
}

func lastOf(p netip.Prefix) netip.Addr {
	b := p.Addr().AsSlice()
	for i := p.Bits(); i < len(b)*8; i++ {
		b[i/8] |= 1 << (7 - i%8)
	}
	a, _ := netip.AddrFromSlice(b)
	return a
}
