package policy

import (
	"errors"
	"net/netip"
	"strings"
)

// Host errors. They name the problem, never more of the input than the
// caller passed in.
var (
	errEmptyHost   = errors.New("empty host")
	errNonASCII    = errors.New("host is not ASCII; send the punycode (xn--) form")
	errTrailingDot = errors.New("host ends in more than one dot")
	errHostChar    = errors.New("host has a character outside letters, digits, hyphen and dot")
	errLabel       = errors.New("host has an empty, too long or badly hyphenated label")
	errHostLength  = errors.New("host is longer than 253 characters")
	errNumericHost = errors.New("host looks like an address in a non-standard form")
	errBadAddress  = errors.New("host is not a valid address")
	errWildcard    = errors.New("* may only be the whole first label")
)

// CanonicalHost returns the canonical form of a request host (spec 10.7):
// lowercase, without a trailing dot. When the host is an address it also
// returns the address, and the canonical string is netip's form of it.
// It refuses:
//   - a host that is not ASCII. An internationalized name must arrive in its
//     punycode form, which is matched label by label as plain ASCII and never
//     decoded, so a look-alike name never matches a rule;
//   - more than one trailing dot, empty labels, and characters outside
//     letters, digits and hyphen;
//   - a name whose last label is all digits or hexadecimal with 0x, which a
//     resolver may read as an address (127.1, 2130706433, 0x7f000001);
//   - an IPv6 address with a zone, or one not in brackets.
func CanonicalHost(raw string) (string, netip.Addr, error) {
	if raw == "" {
		return "", netip.Addr{}, errEmptyHost
	}
	for i := 0; i < len(raw); i++ {
		if raw[i] >= 0x80 {
			return "", netip.Addr{}, errNonASCII
		}
	}
	if strings.HasPrefix(raw, "[") {
		if !strings.HasSuffix(raw, "]") {
			return "", netip.Addr{}, errBadAddress
		}
		a, err := netip.ParseAddr(raw[1 : len(raw)-1])
		if err != nil || !a.Is6() || a.Zone() != "" {
			return "", netip.Addr{}, errBadAddress
		}
		return a.String(), a, nil
	}
	h := strings.ToLower(raw)
	h = strings.TrimSuffix(h, ".")
	if strings.HasSuffix(h, ".") {
		return "", netip.Addr{}, errTrailingDot
	}
	if a, err := netip.ParseAddr(h); err == nil {
		if !a.Is4() {
			// An IPv6 address must come in brackets.
			return "", netip.Addr{}, errBadAddress
		}
		return a.String(), a, nil
	}
	if err := checkName(h); err != nil {
		return "", netip.Addr{}, err
	}
	labels := strings.Split(h, ".")
	if looksNumeric(labels[len(labels)-1]) {
		return "", netip.Addr{}, errNumericHost
	}
	return h, netip.Addr{}, nil
}

// checkName checks a lowercase name: labels of 1 to 63 letters, digits and
// hyphens, not starting or ending with a hyphen, 253 characters at most.
// This is the label form of hostPattern in schemas/defs-v1.schema.json.
func checkName(h string) error {
	if h == "" {
		return errEmptyHost
	}
	if len(h) > 253 {
		return errHostLength
	}
	for _, label := range strings.Split(h, ".") {
		if label == "" || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return errLabel
		}
		for i := 0; i < len(label); i++ {
			c := label[i]
			if (c < 'a' || c > 'z') && (c < '0' || c > '9') && c != '-' {
				if c == '*' {
					return errWildcard
				}
				return errHostChar
			}
		}
	}
	return nil
}

func looksNumeric(label string) bool {
	if strings.HasPrefix(label, "0x") {
		for i := 2; i < len(label); i++ {
			c := label[i]
			if (c < '0' || c > '9') && (c < 'a' || c > 'f') {
				return false
			}
		}
		return true
	}
	for i := 0; i < len(label); i++ {
		if label[i] < '0' || label[i] > '9' {
			return false
		}
	}
	return true
}

// isBlockedName reports the names that mean this machine whatever a
// resolver says (RFC 6761): localhost and every name under it.
// Spec is silent: the spec's fixed blocks are addresses; these names are
// blocked by name too, so they never reach a resolver.
func isBlockedName(h string) bool {
	return h == "localhost" || strings.HasSuffix(h, ".localhost")
}

// hostPattern is a host of a rule or a deny entry: an exact name, or
// *.example.com.
type hostPattern struct {
	wildcard bool
	base     string
}

func (p hostPattern) String() string {
	if p.wildcard {
		return "*." + p.base
	}
	return p.base
}

// parseHostPattern reads a host pattern of schemas/defs-v1.schema.json. It
// takes letters in any case and compares in lowercase. A trailing dot and
// non-ASCII text are refused, as the schema refuses them.
func parseHostPattern(raw string) (hostPattern, error) {
	for i := 0; i < len(raw); i++ {
		if raw[i] >= 0x80 {
			return hostPattern{}, errNonASCII
		}
	}
	s := strings.ToLower(raw)
	p := hostPattern{}
	if strings.HasPrefix(s, "*.") {
		p.wildcard = true
		s = s[2:]
	}
	if err := checkName(s); err != nil {
		return hostPattern{}, err
	}
	p.base = s
	return p, nil
}

// matchRule is the rule meaning of spec 10.4: an exact name matches only
// itself; *.example.com matches every subdomain of example.com, at any
// depth, but not example.com itself. A pattern never matches a parent
// domain, and the label boundary is required (badexample.com never matches).
func (p hostPattern) matchRule(host string) bool {
	if !p.wildcard {
		return host == p.base
	}
	return len(host) > len(p.base)+1 && strings.HasSuffix(host, "."+p.base)
}

// matchDeny is the meaning of an always-blocked entry. A wildcard entry
// means what it means in a rule.
// Spec is silent on whether an exact deny entry also blocks its
// subdomains. The stricter reading is taken: deny example.com blocks
// example.com and every name under it.
func (p hostPattern) matchDeny(host string) bool {
	if !p.wildcard && host == p.base {
		return true
	}
	return len(host) > len(p.base)+1 && strings.HasSuffix(host, "."+p.base)
}
