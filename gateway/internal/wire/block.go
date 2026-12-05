package wire

import (
	"net/netip"
	"regexp"
	"strconv"
)

// TypeBlockRanges carries one part of the run's firewall ranges to
// av-injector (plan wave 13, rulings M3 to M5). The parts come after the
// injector-config frame and before the start frame, in order.
const TypeBlockRanges Type = "block-ranges"

// Firewall limits (ruling M4).
const (
	// MaxBlockRangesPerFrame is the most ranges one block-ranges frame holds.
	// At the longest text form a frame stays near 600 KiB, under MaxFrameBytes.
	MaxBlockRangesPerFrame = 4096
	// MaxBlockRanges is the most ranges a run may block in all.
	MaxBlockRanges = 200000
	// MaxBlockParts is the most block-ranges frames a run may send.
	MaxBlockParts = (MaxBlockRanges + MaxBlockRangesPerFrame - 1) / MaxBlockRangesPerFrame
)

// The reasons of a blocked range. They are also the words of the record's
// reason (ruling M5).
const (
	// BlockReasonAddress is a range of run.network.blockAddresses.
	BlockReasonAddress = "firewall-address"
	// BlockReasonCountry is a range of a country in run.network.blockCountries.
	BlockReasonCountry = "firewall-country"
)

var countryCodeRE = regexp.MustCompile(`^[A-Z]{2}$`)

// BlockRange is one blocked range of addresses, both ends included. Both
// ends are of one family and in the canonical text of net/netip; an IPv4
// range is never written in its IPv4-mapped IPv6 form.
type BlockRange struct {
	From   string `json:"from"`
	To     string `json:"to"`
	Reason string `json:"reason"`
	// Country is the ISO 3166 code of a country range, and empty otherwise.
	Country string `json:"country,omitempty"`
}

// Parse checks the range and returns its two ends.
func (r BlockRange) Parse(f string) (from, to netip.Addr, err error) {
	from, err = blockEnd(f+".from", r.From)
	if err != nil {
		return
	}
	to, err = blockEnd(f+".to", r.To)
	if err != nil {
		return
	}
	if from.Is4() != to.Is4() {
		return from, to, invalid(f, "ends of two families")
	}
	if to.Less(from) {
		return from, to, invalid(f, "from is above to")
	}
	switch r.Reason {
	case BlockReasonAddress:
		if r.Country != "" {
			return from, to, invalid(f+".country", "set for an address range")
		}
	case BlockReasonCountry:
		if !countryCodeRE.MatchString(r.Country) {
			return from, to, invalid(f+".country", "not two capital letters")
		}
	default:
		return from, to, invalid(f+".reason", "not one of %s, %s", BlockReasonAddress, BlockReasonCountry)
	}
	return from, to, nil
}

func blockEnd(f, s string) (netip.Addr, error) {
	if len(s) > MaxAddressBytes {
		return netip.Addr{}, invalid(f, "longer than %d bytes", MaxAddressBytes)
	}
	a, err := netip.ParseAddr(s)
	if err != nil || a.Zone() != "" || a.String() != s {
		return netip.Addr{}, invalid(f, "not an address in canonical form")
	}
	if a.Is4In6() {
		return netip.Addr{}, invalid(f, "an IPv4-mapped address; send it as IPv4")
	}
	return a, nil
}

// BlockRanges is one part of the run's firewall ranges. Part counts from 1
// to Parts; Total is the number of ranges in all parts. The ranges of every
// part, and of all parts in order, are sorted and do not overlap: IPv4
// before IPv6, each range above the one before it.
type BlockRanges struct {
	Part   int          `json:"part"`
	Parts  int          `json:"parts"`
	Total  int          `json:"total"`
	Ranges []BlockRange `json:"ranges"`
}

// Type returns TypeBlockRanges.
func (BlockRanges) Type() Type { return TypeBlockRanges }

// Validate checks the message on its own. The order across parts is checked
// by the receiver.
func (m BlockRanges) Validate() error {
	if m.Parts < 1 || m.Parts > MaxBlockParts {
		return invalid("parts", "not from 1 to %d", MaxBlockParts)
	}
	if m.Part < 1 || m.Part > m.Parts {
		return invalid("part", "not from 1 to parts")
	}
	if m.Total < 1 || m.Total > MaxBlockRanges {
		return invalid("total", "not from 1 to %d (the limit MaxBlockRanges)", MaxBlockRanges)
	}
	if len(m.Ranges) == 0 {
		return invalid("ranges", "empty")
	}
	if err := checkList("ranges", len(m.Ranges), MaxBlockRangesPerFrame); err != nil {
		return err
	}
	var last netip.Addr
	for i, r := range m.Ranges {
		f := "ranges[" + strconv.Itoa(i) + "]"
		from, to, err := r.Parse(f)
		if err != nil {
			return err
		}
		if i > 0 && !BlockAfter(last, from) {
			return invalid(f, "not above the range before it")
		}
		last = to
	}
	return nil
}

// BlockAfter reports whether a range that starts at from may follow a range
// that ends at last: an IPv4 range before an IPv6 one, and in one family
// strictly above, so ranges never overlap.
func BlockAfter(last, from netip.Addr) bool {
	if last.Is4() != from.Is4() {
		return last.Is4()
	}
	return last.Less(from)
}

// wireBody sends an empty list as [] because the decoder refuses null.
func (m BlockRanges) wireBody() any {
	m.Ranges = nonNil(m.Ranges)
	return m
}
