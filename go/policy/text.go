package policy

import (
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"
)

// sameText compares two texts under canonical equivalence of Unicode (contract, section 1).
func sameText(a, b string) bool { return a == b || normal(a) == normal(b) }

// decomposition is the full canonical decomposition of a character.
type decomposition struct {
	from rune
	to   string
}

// markRange gives the canonical combining class of the marks from lo to hi.
type markRange struct {
	lo, hi rune
	class  uint8
}

// normal brings a text to Normalization Form D, so that texts are equal under canonical equivalence
// exactly when the results have the same bytes. The standard library has no such function.
func normal(text string) string {
	if plainText(text) {
		return text
	}
	runes := make([]rune, 0, len(text))
	for _, r := range text {
		runes = decompose(runes, r)
	}
	// Marks behind one character stand in the order of their class. The sort keeps the order of equal
	// classes.
	for i := 0; i < len(runes); {
		from := i
		for i < len(runes) && markClass(runes[i]) != 0 {
			i++
		}
		if i-from > 1 {
			slices.SortStableFunc(runes[from:i], func(a, b rune) int {
				return int(markClass(a)) - int(markClass(b))
			})
		}
		if i == from {
			i++
		}
	}
	return string(runes)
}

// plainText is true when no character of the text changes: every one is below U+00C0.
func plainText(text string) bool {
	for i := range len(text) {
		if text[i] >= 0xC3 {
			return false
		}
	}
	return true
}

func decompose(out []rune, r rune) []rune {
	const (
		firstSyllable, lastSyllable = 0xAC00, 0xD7A3
		firstL, firstV, firstT      = 0x1100, 0x1161, 0x11A7
		countV, countT              = 21, 28
	)
	if r < 0xC0 {
		return append(out, r)
	}
	if r >= firstSyllable && r <= lastSyllable {
		at := r - firstSyllable
		out = append(out, firstL+at/(countV*countT), firstV+at%(countV*countT)/countT)
		if t := at % countT; t != 0 {
			out = append(out, firstT+t)
		}
		return out
	}
	at, found := slices.BinarySearchFunc(decompositions, r, func(d decomposition, r rune) int {
		return int(d.from) - int(r)
	})
	if !found {
		return append(out, r)
	}
	return append(out, []rune(decompositions[at].to)...)
}

func markClass(r rune) uint8 {
	if r < 0x300 {
		return 0
	}
	at, found := slices.BinarySearchFunc(markClasses, r, func(m markRange, r rune) int {
		switch {
		case m.hi < r:
			return -1
		case m.lo > r:
			return 1
		}
		return 0
	})
	if !found {
		return 0
	}
	return markClasses[at].class
}

// lower is the lower case mapping of Unicode with no language. It differs from strings.ToLower in the
// one character whose lower case is two characters, the capital I with a dot.
func lower(text string) string {
	return strings.ToLower(strings.ReplaceAll(text, "\u0130", "i\u0307"))
}

// joins says whether the text begins with a mark that belongs to the character in front of it.
func joins(text string) bool {
	r, _ := utf8.DecodeRuneInString(text)
	return unicode.Is(unicode.M, r) || r == 0x200C || r == 0x200D ||
		r >= 0x1F3FB && r <= 0x1F3FF || r >= 0xE0020 && r <= 0xE007F
}
