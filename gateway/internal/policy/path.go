package policy

import (
	"errors"
	"strings"
	"unicode"
	"unicode/utf8"
)

// Path errors.
var (
	errNotOrigin     = errors.New("target does not start with /")
	errTargetChar    = errors.New("target has a control, space, non-ASCII or # character")
	errBackslash     = errors.New("path has a backslash")
	errSemicolon     = errors.New("path has a ;")
	errBadPercent    = errors.New("path has an invalid percent escape")
	errEncodedSep    = errors.New("path has an encoded /, \\, % or ;")
	errControl       = errors.New("path decodes to a control character")
	errNotUTF8       = errors.New("path does not decode to UTF-8")
	errEmptySegment  = errors.New("path has an empty segment (//)")
	errDotSegment    = errors.New("path has a . or .. segment")
	errPatternStart  = errors.New("it must start with /")
	errPatternSpace  = errors.New("it contains white space")
	errPatternDouble = errors.New("** may only end the pattern")
	errPatternEmpty  = errors.New("it has an empty segment (//)")
	errPatternStar   = errors.New("* must be a whole segment")
)

// CanonicalPath reads a request target in origin form (a path and an
// optional query) and returns the canonical path of spec 10.7 and its
// segments. The query is not part of matching and is not returned.
//
// Spec 10.7 removes dot segments and collapses repeated slashes; test S-5
// says they are rejected. Because the forwarded request keeps the original
// target (amendment B11), any rewrite here could differ from what the
// upstream server reads. The stricter reading is taken: such a path is
// refused, never rewritten. Refused are: //, . and .. segments (also
// encoded), an encoded / \ % or ; (no double decoding), a ; or \ anywhere
// in the path, an invalid escape, and control characters before or after
// decoding.
func CanonicalPath(target string) (string, []string, error) {
	for i := 0; i < len(target); i++ {
		c := target[i]
		if c <= 0x20 || c >= 0x7f || c == '#' {
			return "", nil, errTargetChar
		}
	}
	raw := target
	if i := strings.IndexByte(raw, '?'); i >= 0 {
		raw = raw[:i]
	}
	if !strings.HasPrefix(raw, "/") {
		return "", nil, errNotOrigin
	}
	if strings.ContainsRune(raw, '\\') {
		return "", nil, errBackslash
	}
	if strings.ContainsRune(raw, ';') {
		return "", nil, errSemicolon
	}
	segments := strings.Split(raw[1:], "/")
	decoded := make([]string, len(segments))
	for i, seg := range segments {
		d, err := decodeSegment(seg)
		if err != nil {
			return "", nil, err
		}
		if d == "" && i != len(segments)-1 {
			return "", nil, errEmptySegment
		}
		if d == "." || d == ".." {
			return "", nil, errDotSegment
		}
		decoded[i] = d
	}
	return "/" + strings.Join(decoded, "/"), decoded, nil
}

func unhex(c byte) (byte, bool) {
	switch {
	case c >= '0' && c <= '9':
		return c - '0', true
	case c >= 'a' && c <= 'f':
		return c - 'a' + 10, true
	case c >= 'A' && c <= 'F':
		return c - 'A' + 10, true
	}
	return 0, false
}

// decodeSegment percent-decodes one segment once.
func decodeSegment(s string) (string, error) {
	if !strings.ContainsRune(s, '%') {
		return s, nil
	}
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		if s[i] != '%' {
			b.WriteByte(s[i])
			continue
		}
		if i+2 >= len(s) {
			return "", errBadPercent
		}
		hi, ok1 := unhex(s[i+1])
		lo, ok2 := unhex(s[i+2])
		if !ok1 || !ok2 {
			return "", errBadPercent
		}
		c := hi<<4 | lo
		switch {
		case c == '/' || c == '\\' || c == '%' || c == ';':
			return "", errEncodedSep
		case c < 0x20 || c == 0x7f:
			return "", errControl
		}
		b.WriteByte(c)
		i += 2
	}
	out := b.String()
	if !utf8.ValidString(out) {
		return "", errNotUTF8
	}
	return out, nil
}

// parsePathPattern reads a path pattern of amendment B2, with the checks of
// NetworkChecks.pathPatternProblem on the Swift side: it starts with /;
// each segment is a literal without * or white space, or * (exactly one
// segment); ** (the remainder) may only be the last segment; only the last
// segment may be empty.
func parsePathPattern(p string) ([]string, error) {
	if !strings.HasPrefix(p, "/") {
		return nil, errPatternStart
	}
	segs := strings.Split(p[1:], "/")
	for i, s := range segs {
		last := i == len(segs)-1
		if strings.IndexFunc(s, unicode.IsSpace) >= 0 {
			return nil, errPatternSpace
		}
		switch s {
		case "*":
		case "**":
			if !last {
				return nil, errPatternDouble
			}
		case "":
			if !last {
				return nil, errPatternEmpty
			}
		default:
			if strings.ContainsRune(s, '*') {
				return nil, errPatternStar
			}
		}
	}
	return segs, nil
}

// matchPath matches decoded path segments against a parsed pattern. A
// literal matches only the same segment, case-sensitively. * matches exactly
// one non-empty segment.
// Spec is silent on whether ** matches nothing: the stricter reading is
// taken, ** needs at least one segment, so /a/** matches /a/ and /a/b but
// not /a.
func matchPath(pattern, segments []string) bool {
	for i, p := range pattern {
		if p == "**" {
			return len(segments) > i
		}
		if i >= len(segments) {
			return false
		}
		if p == "*" {
			if segments[i] == "" {
				return false
			}
			continue
		}
		if p != segments[i] {
			return false
		}
	}
	return len(segments) == len(pattern)
}
