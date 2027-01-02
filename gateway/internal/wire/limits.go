package wire

import (
	"errors"
	"fmt"
	"net/netip"
	"regexp"
	"strings"
)

// Field limits. No protocol fixes these numbers,
// so they are starting values in named constants. All
// lengths are in bytes of UTF-8.
const (
	// MaxIdentifierBytes limits a rule id, a schema id and a credential slot.
	MaxIdentifierBytes = 64
	// MaxRuleNameBytes limits the display name of a rule.
	MaxRuleNameBytes = 256
	// MaxHostBytes limits a host name (RFC 1035 total length).
	MaxHostBytes = 253
	// MaxAddressBytes limits an IP address in text (longest IPv6 form).
	MaxAddressBytes = 45
	// MaxCIDRBytes limits a CIDR range in text.
	MaxCIDRBytes = 49
	// MaxMethodBytes limits an HTTP method.
	MaxMethodBytes = 16
	// MaxPathBytes limits a request path or a path pattern.
	MaxPathBytes = 8192
	// MaxALPNBytes limits a negotiated ALPN protocol id (RFC 7301: 255).
	MaxALPNBytes = 255
	// MaxReasonBytes limits a reason or a detail text.
	MaxReasonBytes = 1024
	// MaxDropKindBytes limits the kind of a drop counter.
	MaxDropKindBytes = 64
	// MaxHeaderNameBytes limits the header a credential goes into.
	MaxHeaderNameBytes = 64
	// MaxPrefixBytes limits the text before a credential in its header.
	MaxPrefixBytes = 32
	// MaxPlaceholderBytes limits a placeholder.
	MaxPlaceholderBytes = 128
	// MinPlaceholderBytes keeps a placeholder long enough to be unique:
	// 16 random hex digits are put in it.
	MinPlaceholderBytes = 16
	// MaxCredentialBytes limits one credential secret.
	MaxCredentialBytes = 16384
	// MaxCertificateBytes limits the PEM form of the run CA certificate in a
	// ca-certificate record. It equals ca.MaxCertificatePEMLength; a P-256
	// run CA is about 700 bytes.
	MaxCertificateBytes = 16384

	// MaxEventSummaryRunes limits the summary of an event, in characters.
	MaxEventSummaryRunes = 200
	// MaxEventTextBytes limits the text of an event (64 KiB).
	MaxEventTextBytes = 64 << 10
	// MaxEventAttrs limits the entries of an event's attrs.
	MaxEventAttrs = 32
	// MaxAttrKeyBytes limits an attrs key.
	MaxAttrKeyBytes = 64
	// MaxAttrValueBytes limits an attrs string value.
	MaxAttrValueBytes = 1024
	// MaxMCPServers limits the MCP server groups of a context event.
	MaxMCPServers = 32
	// MaxMCPServerNameBytes limits the name of an MCP server group.
	MaxMCPServerNameBytes = 64
	// MaxToolUseIDBytes limits a tool use id.
	MaxToolUseIDBytes = 128
	// MaxCaptureChunkBytes limits the decoded data of one capture record
	// (64 KiB). Its base64 form fits the 1 MiB frame. A part has
	// no limit on its number of chunks: seq is any safe integer.
	MaxCaptureChunkBytes = 64 << 10
	// CaptureDigestHexBytes is the length of the SHA-384 of a whole part in
	// lowercase hex, sent on the part's last chunk.
	CaptureDigestHexBytes = 96

	// MaxNames limits the allowed names sent to av-netstack.
	MaxNames = 4096
	// MaxRules limits the rules of one policy.
	MaxRules = 1024
	// MaxDenyEntries limits the always-blocked list.
	MaxDenyEntries = 1024
	// MaxBypassEntries limits the bypass list (run.network.tlsPassthrough), the same as the deny list.
	MaxBypassEntries = 1024
	// MaxRanges limits the allowPrivate ranges.
	MaxRanges = 256
	// MaxMethods limits the methods of one rule.
	MaxMethods = 16
	// MaxPaths limits the paths of one rule.
	MaxPaths = 256
	// MaxCredentials limits the credential slots of one run.
	MaxCredentials = 32
	// MaxCredentialHosts limits the hosts of one credential slot.
	MaxCredentialHosts = 32
	// MaxDropCounters limits the counters in one drop-counters record.
	MaxDropCounters = 64

	// MaxSafeInteger is the largest integer a JSON reader in any language
	// keeps exact (2^53 - 1). Ids, counters and times stay at or below it.
	MaxSafeInteger = 1<<53 - 1
)

var (
	identifierRE = regexp.MustCompile(`^[a-z0-9][a-z0-9-]*$`)
	// hostPatternRE is the label form of a host: lower case letters, digits
	// and hyphens. hostName adds the other rules of the policy.
	hostPatternRE = regexp.MustCompile(`^(\*\.)?([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)*[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$`)
	pathPatternRE = regexp.MustCompile(`^/(([^/*\s]+|\*)/)*([^/*\s]*|\*|\*\*)$`)
	gatewayBaseRE = regexp.MustCompile(`^(/[A-Za-z0-9._~-]+)+$`)
	gatewayRunRE  = regexp.MustCompile(`^[A-Za-z0-9._:-]{1,64}$`)
	attrKeyRE     = regexp.MustCompile(`^[A-Za-z0-9_]+$`)
	methodRE      = regexp.MustCompile(`^[A-Z]+$`)
	// headerNameRE is the token grammar of RFC 9110, lower case.
	headerNameRE = regexp.MustCompile(`^[a-z0-9!#$%&'*+.^_|~-]+$`)
	dropKindRE   = identifierRE
)

// ErrInvalid wraps every refusal of a message's own checks.
var ErrInvalid = errors.New("wire: message refused")

// invalid builds an error that names the field and the rule, never a value.
func invalid(field, format string, args ...any) error {
	return fmt.Errorf("%w: %s: %s", ErrInvalid, field, fmt.Sprintf(format, args...))
}

// printable reports whether s has no control characters and no
// line or paragraph separators. The decoder already refused invalid UTF-8.
func printable(s string) bool {
	for _, r := range s {
		if r < 0x20 || r == 0x7f || (r >= 0x80 && r < 0xa0) || r == 0x2028 || r == 0x2029 {
			return false
		}
	}
	return true
}

// asciiPrintable reports whether every byte of s is printable ASCII, 0x20 to
// 0x7E. A credential and its prefix go into a request header, and the
// credential store keeps only these bytes.
func asciiPrintable(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] < 0x20 || s[i] > 0x7e {
			return false
		}
	}
	return true
}

func checkText(field, s string, max int, required bool) error {
	if s == "" {
		if required {
			return invalid(field, "empty")
		}
		return nil
	}
	if len(s) > max {
		return invalid(field, "longer than %d bytes", max)
	}
	if !printable(s) {
		return invalid(field, "control character")
	}
	return nil
}

func checkPattern(field, s string, max int, re *regexp.Regexp, required bool) error {
	if s == "" {
		if required {
			return invalid(field, "empty")
		}
		return nil
	}
	if len(s) > max {
		return invalid(field, "longer than %d bytes", max)
	}
	if !re.MatchString(s) {
		return invalid(field, "not in the allowed form")
	}
	return nil
}

func checkIdentifier(field, s string, required bool) error {
	return checkPattern(field, s, MaxIdentifierBytes, identifierRE, required)
}

// checkHostPattern checks a host of a rule, a deny entry or an allowed name:
// an exact name, or *. and a name.
func checkHostPattern(field, s string) error {
	if err := checkPattern(field, s, MaxHostBytes, hostPatternRE, true); err != nil {
		return err
	}
	if !hostName(strings.TrimPrefix(s, "*.")) {
		return invalid(field, "not in the allowed form")
	}
	return nil
}

// hostName mirrors the name rules of the policy's CanonicalHost and its
// blocked names (gateway/internal/policy/host.go), so the wire accepts no
// name the policy refuses. s already matches hostPatternRE, so
// it is lower case with valid labels. It refuses a last label that is all
// digits or 0x and hexadecimal digits, which a resolver may read as an
// address, and localhost and every name under it.
func hostName(s string) bool {
	if s == "localhost" || strings.HasSuffix(s, ".localhost") {
		return false
	}
	last := s[strings.LastIndexByte(s, '.')+1:]
	return !looksNumeric(last)
}

// looksNumeric is the policy's rule for a last label, kept in step with
// looksNumeric in gateway/internal/policy/host.go.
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

// checkHost checks a host seen on a request: a host name, or an IP address
// in canonical form without a zone. A zone may hold any byte, so it is
// refused.
func checkHost(field, s string, required bool) error {
	if s == "" {
		if required {
			return invalid(field, "empty")
		}
		return nil
	}
	if len(s) > MaxHostBytes {
		return invalid(field, "longer than %d bytes", MaxHostBytes)
	}
	if strings.HasPrefix(s, "*.") {
		return invalid(field, "a pattern is not a host")
	}
	if a, err := netip.ParseAddr(s); err == nil {
		if a.Zone() != "" || a.String() != s {
			return invalid(field, "not an IP address in canonical form")
		}
		return nil
	}
	if !hostPatternRE.MatchString(s) || !hostName(s) {
		return invalid(field, "not in the allowed form")
	}
	return nil
}

func checkAddress(field, s string, required bool) error {
	if s == "" {
		if required {
			return invalid(field, "empty")
		}
		return nil
	}
	if len(s) > MaxAddressBytes {
		return invalid(field, "longer than %d bytes", MaxAddressBytes)
	}
	a, err := netip.ParseAddr(s)
	if err != nil || a.Zone() != "" || a.String() != s {
		return invalid(field, "not an IP address in canonical form")
	}
	return nil
}

func checkCIDR(field, s string) error {
	if len(s) > MaxCIDRBytes {
		return invalid(field, "longer than %d bytes", MaxCIDRBytes)
	}
	p, err := netip.ParsePrefix(s)
	if err != nil || p.Masked() != p {
		return invalid(field, "not a CIDR range with zero host bits")
	}
	return nil
}

// checkRequestPath checks a path seen on a request: origin form, or "*" for
// OPTIONS.
func checkRequestPath(field, s string) error {
	if err := checkText(field, s, MaxPathBytes, true); err != nil {
		return err
	}
	if s == "*" {
		return nil
	}
	if !strings.HasPrefix(s, "/") || strings.ContainsAny(s, " \t") {
		return invalid(field, "not an origin-form path")
	}
	return nil
}

func checkPort(field string, p int, required bool) error {
	if p == 0 && !required {
		return nil
	}
	if p < 1 || p > 65535 {
		return invalid(field, "not a port from 1 to 65535")
	}
	return nil
}

func checkCount(field string, n uint64) error {
	if n > MaxSafeInteger {
		return invalid(field, "above 2^53 - 1")
	}
	return nil
}

// checkTime checks a time in microseconds since the Unix epoch, the unit of
// the event store (EpochMicroseconds in AviaryKit).
func checkTime(field string, t int64, required bool) error {
	if t == 0 && !required {
		return nil
	}
	if t <= 0 || t > MaxSafeInteger {
		return invalid(field, "not a time in microseconds since 1970")
	}
	return nil
}

type count struct {
	field string
	n     uint64
}

func checkCounts(cs ...count) error {
	for _, c := range cs {
		if err := checkCount(c.field, c.n); err != nil {
			return err
		}
	}
	return nil
}

func checkList(field string, n, max int) error {
	if n > max {
		return invalid(field, "more than %d entries", max)
	}
	return nil
}

func oneOf(field, s string, allowed ...string) error {
	for _, a := range allowed {
		if s == a {
			return nil
		}
	}
	return invalid(field, "not one of %s", strings.Join(allowed, ", "))
}
