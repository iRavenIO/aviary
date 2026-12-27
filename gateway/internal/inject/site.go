package inject

import (
	"net/netip"
	"strings"

	"golang.org/x/net/publicsuffix"
)

// siteOf returns the site of a canonical host: its registrable
// domain (eTLD+1) from the public suffix list. A host that is an IP address
// is its own site.
//
// Nothing else settles a host that is itself a public suffix (github.io) or
// has no registrable domain: such a host is its own site, so it shares
// nothing with any other host.
func siteOf(host string) string {
	host = strings.ToLower(strings.TrimSuffix(host, "."))
	if host == "" {
		return ""
	}
	if _, err := netip.ParseAddr(host); err == nil {
		return host
	}
	site, err := publicsuffix.EffectiveTLDPlusOne(host)
	if err != nil {
		return host
	}
	return site
}
