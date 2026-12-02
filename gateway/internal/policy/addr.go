package policy

import (
	"net/netip"

	"gitlab.com/koushamad/aviary/gateway/internal/netcheck"
)

// noLocalAddrs stands in for the Mac's own addresses. Decide is pure and does
// not read them; av-injector checks them on the real address before it
// connects.
func noLocalAddrs() ([]netip.Addr, error) { return nil, nil }

// addressBlocked returns why a request to the address must not be made, or
// "" when the policy lets it through. It runs the address guard of
// gateway/internal/netcheck with no local addresses, so the policy and the
// injector use the same always-blocked list, the same openable ranges and the
// same "plain form only" rule for allowPrivate (review finding A-6).
func addressBlocked(a netip.Addr, allowPrivate []netip.Prefix) string {
	g := netcheck.Guard{LocalAddrs: noLocalAddrs, AllowPrivate: allowPrivate}
	if err := g.Check(a); err != nil {
		return err.Error()
	}
	return ""
}

// validateAllowPrivate returns an error when an allowPrivate entry lies
// outside the ranges allowPrivate may open. The address guard then refuses
// every address, so Decide blocks every request too.
func validateAllowPrivate(entries []netip.Prefix) error {
	return netcheck.ValidateAllowPrivate(entries)
}
