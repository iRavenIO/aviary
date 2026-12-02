package tlsmint

import (
	"errors"
	"net/netip"
	"strings"
)

// MaxHostNameLength is the longest host name, without a trailing dot (RFC 1035).
const MaxHostNameLength = 253

// MaxLabelLength is the longest label of a host name (RFC 1035).
const MaxLabelLength = 63

// Host name errors.
var (
	ErrHostEmpty     = errors.New("tlsmint: host name is empty")
	ErrHostTooLong   = errors.New("tlsmint: host name is longer than 253 bytes")
	ErrHostIP        = errors.New("tlsmint: host name is an IP address")
	ErrHostWildcard  = errors.New("tlsmint: host name has a wildcard")
	ErrHostByte      = errors.New("tlsmint: host name has a byte outside letters, digits, hyphen and dot")
	ErrHostLabel     = errors.New("tlsmint: host name has an empty, too long or badly formed label")
	ErrHostTrailDot  = errors.New("tlsmint: host name ends with a dot")
	ErrHostNumericTL = errors.New("tlsmint: host name ends with an all-numeric or 0x label")
	ErrHostLocal     = errors.New("tlsmint: host name is localhost or under it")
)

// CanonicalHostName checks that s is a valid host name and returns it in lower case.
//
// Accepted: 1 to 253 bytes of ASCII letters, digits, hyphens and dots; labels of 1 to 63 bytes
// that do not start or end with a hyphen. Refused: an IP literal (no ruling allows one), a
// wildcard, an underscore, a control or non-ASCII byte, a trailing dot (RFC 6066 3 forbids it in
// SNI), a last label of digits only or of the form 0x followed by hex digits (it reads as an
// address to some parsers), and localhost or any name under it (RFC 6761). Spec is silent on the
// underscore, the trailing dot and the numeric last label; this is the stricter reading.
//
// These rules mirror the policy's CanonicalHost (gateway/internal/policy/host.go: checkName,
// looksNumeric, isBlockedName), so the proxy never mints a leaf for, and sniff never reports, a
// name the policy refuses (plan ruling G19, A-8). The one difference is the trailing dot: the
// policy strips one, this check refuses it, so this check accepts a subset of the policy's names.
func CanonicalHostName(s string) (string, error) {
	if s == "" {
		return "", ErrHostEmpty
	}
	if len(s) > MaxHostNameLength {
		return "", ErrHostTooLong
	}
	if strings.HasPrefix(s, "[") {
		return "", ErrHostIP
	}
	if _, err := netip.ParseAddr(s); err == nil {
		return "", ErrHostIP
	}
	if strings.HasSuffix(s, ".") {
		return "", ErrHostTrailDot
	}
	b := []byte(s)
	labelStart := 0
	for i := 0; i <= len(b); i++ {
		if i == len(b) || b[i] == '.' {
			label := b[labelStart:i]
			if len(label) == 0 || len(label) > MaxLabelLength || label[0] == '-' || label[len(label)-1] == '-' {
				return "", ErrHostLabel
			}
			if i == len(b) && looksNumeric(b[labelStart:i]) {
				return "", ErrHostNumericTL
			}
			labelStart = i + 1
			continue
		}
		c := b[i]
		switch {
		case c >= 'a' && c <= 'z', c == '-', c >= '0' && c <= '9':
		case c >= 'A' && c <= 'Z':
			b[i] = c + ('a' - 'A')
		case c == '*':
			return "", ErrHostWildcard
		default:
			return "", ErrHostByte
		}
	}
	h := string(b)
	if h == "localhost" || strings.HasSuffix(h, ".localhost") {
		return "", ErrHostLocal
	}
	return h, nil
}

// looksNumeric reports a lowercase label of digits only, or 0x followed by hex digits (none or
// more), as the policy's looksNumeric does.
func looksNumeric(label []byte) bool {
	if len(label) >= 2 && label[0] == '0' && label[1] == 'x' {
		for _, c := range label[2:] {
			if (c < '0' || c > '9') && (c < 'a' || c > 'f') {
				return false
			}
		}
		return true
	}
	for _, c := range label {
		if c < '0' || c > '9' {
			return false
		}
	}
	return true
}
