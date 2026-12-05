package wire

import "strings"

// DefaultMaxRequestBytes is the body limit of a rule that sets none
// (schemas/rule.schema.json: 1 MiB). It equals policy.DefaultMaxRequestBytes;
// a test keeps the two equal.
const DefaultMaxRequestBytes int64 = 1 << 20

// checkBypassPattern checks one entry of the bypass list: a host pattern
// whose base has at least two labels. *.com or *.io would turn inspection off
// for every name under a public suffix (review 3, A-L4). The patterns allow
// and deny accept are not changed.
func checkBypassPattern(field, s string) error {
	if err := checkHostPattern(field, s); err != nil {
		return err
	}
	if BypassPatternTooWide(s) {
		return invalid(field, "a bypass pattern needs a base of two labels or more, such as *.example.com")
	}
	return nil
}

// BypassPatternTooWide reports whether a bypass pattern is * and a single
// label, such as *.com.
func BypassPatternTooWide(s string) bool {
	base, ok := strings.CutPrefix(normalHost(s), "*.")
	return ok && !strings.Contains(base, ".")
}

// HostPatternsOverlap reports whether two host patterns can match the same
// name. A pattern is an exact name, or *. and a suffix that matches every
// name under the suffix but not the suffix itself. It mirrors the daemon's
// GatewayBypass.overlaps.
func HostPatternsOverlap(a, b string) bool {
	a, b = normalHost(a), normalHost(b)
	aw, bw := strings.HasPrefix(a, "*."), strings.HasPrefix(b, "*.")
	switch {
	case !aw && !bw:
		return a == b
	case !aw && bw:
		return strings.HasSuffix(a, b[1:])
	case aw && !bw:
		return strings.HasSuffix(b, a[1:])
	default:
		x, y := a[2:], b[2:]
		return x == y || strings.HasSuffix(x, "."+y) || strings.HasSuffix(y, "."+x)
	}
}

func normalHost(s string) string {
	return strings.TrimRight(strings.ToLower(s), ".")
}

// BypassConflict returns why a rule cannot hold beside the bypass list, or
// "" when it can. A bypassed host is relayed unread, so neither a credential
// nor any limit of a rule (methods, paths, a body limit other than the
// default, WebSocket, a schema) could take effect there (ruling M7, review 3
// A-M1 and A-L3). A host-wide rule with no limits is what allows a bypass
// host in allowlist mode, so it stays. The daemon refuses the same rules
// when it makes the plan; the helpers check again and do not trust it.
func BypassConflict(r Rule, bypass []string) string {
	limits := ruleLimits(r)
	if r.Credential == "" && limits == "" {
		return ""
	}
	for _, p := range bypass {
		if !HostPatternsOverlap(r.Host, p) {
			continue
		}
		if r.Credential != "" {
			return "rule " + r.ID + " adds a credential for " + r.Host + ", but the bypass list holds " +
				p + ": the gateway never opens that traffic, so it cannot add the credential; " +
				"remove the host from one of the two"
		}
		return "rule " + r.ID + " limits " + limits + " for " + r.Host + ", but the bypass list holds " +
			p + ": a bypassed host is not inspected, so the rule's limits could not hold; " +
			"remove the limits or the bypass entry"
	}
	return ""
}

// ruleLimits names the limits a rule sets, or "" for a host-wide rule.
func ruleLimits(r Rule) string {
	var names []string
	if len(r.Methods) > 0 {
		names = append(names, "methods")
	}
	if len(r.Paths) > 0 {
		names = append(names, "paths")
	}
	if r.MaxRequestBytes != DefaultMaxRequestBytes {
		names = append(names, "the body size")
	}
	if r.WebSocket {
		names = append(names, "WebSocket")
	}
	if r.Schema != "" {
		names = append(names, "the schema")
	}
	return strings.Join(names, ", ")
}
