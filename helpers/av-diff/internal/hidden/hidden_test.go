package hidden

import (
	"testing"
	"unicode"
	"unicode/utf8"
)

func TestInText(t *testing.T) {
	cases := []struct {
		name string
		in   string
		want bool
	}{
		{"empty", "", false},
		{"plain", "hello world\n", false},
		{"tab newline cr", "a\tb\r\nc\n", false},
		{"bom at start", "\uFEFFhello\n", false},
		{"bom inside", "he\uFEFFllo\n", true},
		{"bom second line", "a\n\uFEFFb\n", true},
		{"rlo", "if a \u202E then\n", true},
		{"lre", "\u202A", true},
		{"pdi", "x\u2069", true},
		{"lri", "\u2066", true},
		{"lrm", "\u200E", true},
		{"alm", "\u061C", true},
		{"zwsp", "a\u200Bb", true},
		{"zwj", "a\u200Db", true},
		{"word joiner", "a\u2060b", true},
		{"nul", "a\x00b", true},
		{"escape", "\x1b[31mred", true},
		{"del", "a\x7f", true},
		{"c1", "a\u0085b", true},
		{"invalid utf8", "caf\xe9\n", false},
		{"replacement char", "\uFFFD", false},
		{"emoji", "ok \U0001F44D\n", false},
		{"nbsp", "a\u00A0b", false},
	}
	for _, c := range cases {
		if got := InText([]byte(c.in)); got != c.want {
			t.Errorf("%s: InText(%q) = %v, want %v", c.name, c.in, got, c.want)
		}
	}
}

func TestInName(t *testing.T) {
	cases := []struct {
		name string
		in   string
		want bool
	}{
		{"plain", "src/main.go", false},
		{"unicode", "docs/r\u00E9sum\u00E9.md", false},
		{"rlo", "invoice\u202Egpj.exe", true},
		{"tab", "a\tb", true},
		{"newline", "a\nb", true},
		{"bom at start", "\uFEFFname", true},
		{"zwsp", "pass\u200Bwd", true},
		{"invalid utf8", "a\xffb", true},
		{"truncated utf8", "a\xe2\x80", true},
		{"replacement char", "a\uFFFDb", false},
	}
	for _, c := range cases {
		if got := InName(c.in); got != c.want {
			t.Errorf("%s: InName(%q) = %v, want %v", c.name, c.in, got, c.want)
		}
	}
}

func TestDisplay(t *testing.T) {
	cases := []struct{ in, want string }{
		{"plain.txt", "plain.txt"},
		{"r\u00E9sum\u00E9 \U0001F44D", "r\u00E9sum\u00E9 \U0001F44D"},
		{"invoice\u202Egpj.exe", `invoice\u{202E}gpj.exe`},
		{"a\tb\nc", `a\u{0009}b\u{000A}c`},
		{"a\x00", `a\u{0000}`},
		{"\x1b[2J", `\u{001B}[2J`},
		{"a\xffb", `a\x{FF}b`},
		{"\xe2\x80", `\x{E2}\x{80}`},
		{"\uFEFF", `\u{FEFF}`},
		{"a\u00A0b", `a\u{00A0}b`},
		{"\U000E0041", `\u{E0041}`},
		{`back\slash`, `back\u{005C}slash`},
		{`\u{202E}`, `\u{005C}u{202E}`},
		{"\u2028", `\u{2028}`},
	}
	for _, c := range cases {
		if got := Display(c.in); got != c.want {
			t.Errorf("Display(%q) = %q, want %q", c.in, got, c.want)
		}
	}
}

func printableOnly(t *testing.T, s string) {
	t.Helper()
	if !utf8.ValidString(s) {
		t.Fatalf("display %q is not valid UTF-8", s)
	}
	for _, r := range s {
		if !unicode.IsPrint(r) || isHidden(r) {
			t.Fatalf("display %q holds %U", s, r)
		}
	}
}

func FuzzDisplay(f *testing.F) {
	for _, s := range []string{"", "a", "\u202E", "\xff", "\uFEFFx", "a\tb", "\U000E0001"} {
		f.Add(s)
	}
	f.Fuzz(func(t *testing.T, s string) {
		d := Display(s)
		printableOnly(t, d)
		if !InName(s) && utf8.ValidString(s) {
			// A name with nothing hidden keeps every printable character.
			for _, r := range s {
				if unicode.IsPrint(r) && r != '\\' {
					continue
				}
				return
			}
			if d != s {
				t.Fatalf("Display changed a clean name: %q to %q", s, d)
			}
		}
		_ = InText([]byte(s))
	})
}
