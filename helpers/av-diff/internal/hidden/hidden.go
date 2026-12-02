// Package hidden finds and shows hidden characters in file content and names
// written by the agent (ruling H15, scenario S-3).
//
// Hidden characters are:
//   - bidirectional controls: U+061C, U+200E, U+200F, U+202A to U+202E and
//     U+2066 to U+2069 (the Unicode Bidi_Control set);
//   - control characters: C0 (U+0000 to U+001F), DEL (U+007F) and C1
//     (U+0080 to U+009F);
//   - the zero-width characters U+200B to U+200D, U+2060 and U+FEFF.
//
// In text, tab, line feed and carriage return are allowed, and a U+FEFF at the
// very start (a byte order mark) is allowed. In a name, nothing is allowed.
package hidden

import (
	"fmt"
	"strings"
	"unicode"
	"unicode/utf8"
)

// isHidden reports whether r is a hidden character, before the exceptions for
// text are applied.
func isHidden(r rune) bool {
	switch {
	case r < 0x20, r == 0x7F, r >= 0x80 && r <= 0x9F:
		return true
	case r == 0x061C, r == 0x200E, r == 0x200F:
		return true
	case r >= 0x202A && r <= 0x202E, r >= 0x2066 && r <= 0x2069:
		return true
	case r >= 0x200B && r <= 0x200D, r == 0x2060, r == 0xFEFF:
		return true
	}
	return false
}

// InText reports whether b holds a hidden character. b is file content that
// starts at the start of the file: a U+FEFF at offset 0 is a byte order mark
// and is not flagged. Tab, line feed and carriage return are not flagged.
// Bytes that are not valid UTF-8 are not flagged: a file in another encoding
// is not hidden text.
func InText(b []byte) bool {
	for i := 0; i < len(b); {
		c := b[i]
		if c < utf8.RuneSelf {
			if (c < 0x20 && c != '\t' && c != '\n' && c != '\r') || c == 0x7F {
				return true
			}
			i++
			continue
		}
		r, size := utf8.DecodeRune(b[i:])
		if r != utf8.RuneError || size > 1 {
			if isHidden(r) && (r != 0xFEFF || i != 0) {
				return true
			}
		}
		i += size
	}
	return false
}

// InName reports whether the path or name s holds a hidden character, a
// control character of any kind (tab and line feed included) or a byte that
// is not valid UTF-8.
// Spec is silent on invalid UTF-8 in names: it is flagged, because its display
// form cannot be the raw name.
func InName(s string) bool {
	for i, r := range s {
		if r == utf8.RuneError {
			if _, size := utf8.DecodeRuneInString(s[i:]); size == 1 {
				return true
			}
		}
		if isHidden(r) {
			return true
		}
	}
	return false
}

// Display returns s with every hidden or control character, every other
// character that is not printable, and every backslash written as a marker:
// `\u{202E}` for a character, `\x{FF}` for a byte that is not valid UTF-8 and
// `\u{005C}` for a backslash, so that a raw name cannot pose as a marker. The
// result holds printable characters only (unicode.IsPrint).
func Display(s string) string {
	var sb strings.Builder
	sb.Grow(len(s))
	for i := 0; i < len(s); {
		r, size := utf8.DecodeRuneInString(s[i:])
		switch {
		case r == utf8.RuneError && size <= 1:
			fmt.Fprintf(&sb, `\x{%02X}`, s[i])
		case r == '\\' || isHidden(r) || !unicode.IsPrint(r):
			fmt.Fprintf(&sb, `\u{%04X}`, r)
		default:
			sb.WriteString(s[i : i+size])
		}
		i += size
	}
	return sb.String()
}
