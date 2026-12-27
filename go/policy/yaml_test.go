package policy

import (
	"errors"
	"os/exec"
	"strings"
	"testing"
	"unicode"
)

// TestYAMLValues reads texts with a known value. The answers come from YAML 1.2 with the core schema.
func TestYAMLValues(t *testing.T) {
	for _, c := range []struct{ name, file, want string }{
		{"empty", "", `null`},
		{"comment only", "# a\n", `null`},
		{"byte order mark", "\ufeffa: 1", `{"a":1}`},
		{"line ends of Windows", "a: 1\r\nb:\r\n  - x\r\n", `{"a":1,"b":["x"]}`},
		{"directive", "%YAML 1.2\n---\na: 1\n...\n", `{"a":1}`},
		{"numbers", "[1, -0, +2, 010, 0o10, 0x1F, 1.5, .5, 1., 1e3, 9007199254740992]", `[1,0,2,10,8,31,1.5,0.5,1,1000,9007199254740992]`},
		{"words that are texts", "[yes, on, 1_000, 1:30, 0b1, -0x1, 2026-12-24, '', nUll, .e1]", `["yes","on","1_000","1:30","0b1","-0x1","2026-12-24","","nUll",".e1"]`},
		{"words", "[~, null, NULL, True, FALSE, ]", `[null,null,null,true,false]`},
		{"quotes", `["a\tb\x41\u00e9\U0001F600\/", 'it''s', "true"]`, `["a\tbA` + "\u00e9\U0001F600" + `/","it's","true"]`},
		{"long quotes", "a: \"one\n  two\n\n  three\\\n  four\"", `{"a":"one two\nthreefour"}`},
		{"long text", "a: one\n  two\n\n  three\nb: 1", `{"a":"one two\nthree","b":1}`},
		{"list at the column of its key", "a:\n- 1\n- b: 2\n  c: 3\n-\n  - 4\nd: 5", `{"a":[1,{"b":2,"c":3},[4]],"d":5}`},
		{"list in a list", "- - 1\n  - 2\n- 3", `[[1,2],3]`},
		{"values without a text", "a:\nb: ~\nc:\n  d:", `{"a":null,"b":null,"c":{"d":null}}`},
		{"brackets", "a: {b: [1, {c: d}], \"e\":2, f, ? g : h}\ni: [x: 1, y]", `{"a":{"b":[1,{"c":"d"}],"e":2,"f":null,"g":"h"},"i":[{"x":1},"y"]}`},
		{"brackets over lines", "a: [1,\n  2, # two\n  3]\nb: {\n}", `{"a":[1,2,3],"b":{}}`},
		{"colons and marks inside a text", "a: http://x.test:80/#b\nb: c#d\nc: -x", `{"a":"http://x.test:80/#b","b":"c#d","c":"-x"}`},
		{"question mark", "? a\n: 1\n? b\n", `{"a":1,"b":null}`},
		{"line text", "a: |\n  x\n   y\n\n  z\nb: |-\n  x\nc: |+\n  x\n\n", `{"a":"x\n y\n\nz\n","b":"x","c":"x\n\n"}`},
		{"folded text", "a: >\n  x\n  y\n\n  z\n   more\n  end\n", `{"a":"x y\nz\n more\nend\n"}`},
		{"line text with its indentation", "a: |1\n  x\n", `{"a":" x\n"}`},
		{"tags", "[!!str 1, !!int 2, !!float 3, !!bool true, !!null ~, !<tag:yaml.org,2002:str> 4, !!seq [], !!map {}]", `["1",2,3,true,null,"4",[],{}]`},
		{"key of a number", "a: {1: x, true: y}", `{"a":{"1":"x","true":"y"}}`},
	} {
		v, err := ReadSettings([]byte(c.file))
		if err != nil {
			t.Errorf("%s: %v", c.name, err)
			continue
		}
		t.Run(c.name, func(t *testing.T) { same(t, v, []byte(c.want)) })
	}
}

// TestYAMLRefuses has the files that two readers could take in two ways, and the ones that cost more
// than they say. A policy that one program reads as open and another one as closed must be refused.
func TestYAMLRefuses(t *testing.T) {
	deep := strings.Repeat("[", MaxDepth+1) + strings.Repeat("]", MaxDepth+1)
	for name, file := range map[string]string{
		"same key twice":             "a: 1\na: 2",
		"same key in other quotes":   "{a: 1, \"\\x61\": 2}",
		"same key, other spelling":   "\u00e9: 1\ne\u0301: 2",
		"a merge of maps":            "a: &x {b: 1}\nc:\n  <<: *x",
		"anchor":                     "a: &x 1",
		"alias":                      "a: *x",
		"own tag":                    "a: !secret x",
		"tag that does not fit":      "a: !!int x",
		"tag of a list on a map":     "a: !!seq {}",
		"list as key":                "? [a]\n: 1",
		"map as key":                 "{{a: 1}: 2}",
		"two documents":              "a: 1\n---\nb: 2",
		"text behind the end":        "a: 1\n...\nb: 2",
		"other version":              "%YAML 1.1\n---\na: 1",
		"tab as indentation":         "a:\n\tb: 1",
		"infinite":                   "a: .inf",
		"no number":                  "a: .nan",
		"too large a number":         "a: 9007199254740993",
		"too large a real number":    "a: 1e300",
		"text that is not UTF-8":     "a: \xff",
		"half of a pair":             `a: "\ud83d"`,
		"control character":          "a: \x01",
		"line end only YAML 1.1 has": "a: 1\u2028b: 2",
		"bracket left open":          "a: [1",
		"quote left open":            "a: 'x",
		"brackets of two kinds":      "a: [1}",
		"two commas":                 "a: [1,,2]",
		"no comma":                   "a: [\"x\" \"y\"]",
		"key over two lines":         "a\nb: 1",
		"value beside a map":         "a: 1\n  b: 2",
		"second colon":               "a: b: c",
		"list on the line of a key":  "a: - 1",
		"reserved mark":              "a: @x",
		"unknown escape":             `a: "\q"`,
		"end of document in quotes":  "a: \"x\n---\ny\"",
		"wrong mark of a line text":  "a: |x\n  b",
		"less indentation":           "a:\n    b: 1\n  c: 2",
		"question mark in brackets":  "a: [?x]",
		"colon in brackets":          "a: [:x]",
		"no blank behind a colon":    "a: {b:}",
		"line text without a column": "|\nx",
		"too deep":                   deep,
		"long key":                   strings.Repeat("k", 1025) + ": 1",
		"too long a file":            "a: 1\n" + strings.Repeat("#", MaxFile),
	} {
		v, err := ReadSettings([]byte(file))
		var bad *InvalidError
		if !errors.As(err, &bad) || bad.Step != StepYAML || len(bad.Faults) == 0 || bad.Error() == "" {
			have, _ := v.MarshalJSON()
			t.Errorf("%s: read as %s, error %v", name, have, err)
		}
	}
	if _, err := ReadSettings([]byte(deep[1 : len(deep)-1])); err != nil {
		t.Errorf("the deepest allowed value: %v", err)
	}
}

// TestUnicodeTables fails when Go gets a newer edition of Unicode than the tables have.
func TestUnicodeTables(t *testing.T) {
	if unicodeEdition != unicode.Version {
		t.Errorf("the tables have Unicode %s and Go has %s; run make_unicode.py", unicodeEdition, unicode.Version)
	}
	for _, c := range []struct{ a, b string }{
		{"\u00e9", "e\u0301"}, {"\uac01", "\u1100\u1161\u11a8"}, {"\u212b", "A\u030a"}, {"a\u0323\u0307", "a\u0307\u0323"}, {"\u1e69", "s\u0323\u0307"},
	} {
		if !sameText(c.a, c.b) || normal(normal(c.a)) != normal(c.a) {
			t.Errorf("%+q and %+q are not one text", c.a, c.b)
		}
	}
	if sameText("ﬁ", "fi") || sameText("K", "k") {
		t.Error("two texts are taken for one")
	}
	python, err := exec.LookPath("python3")
	if err != nil {
		t.Skip("no python3 for the comparison of every character")
	}
	const program = `
import sys, unicodedata as u
print(u.unidata_version)
for c in range(0x110000):
    if not 0xD800 <= c < 0xE000:
        n = u.normalize("NFD", chr(c))
        if n != chr(c): print("%x %s" % (c, n.encode().hex()))`
	out, err := exec.Command(python, "-I", "-c", program).Output()
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSpace(string(out)), "\n")
	if lines[0] != unicodeEdition {
		t.Skipf("python3 has Unicode %s", lines[0])
	}
	want := map[rune]string{}
	for _, line := range lines[1:] {
		var char rune
		var hex string
		if _, err := scan(line, &char, &hex); err != nil {
			t.Fatal(err)
		}
		want[char] = hex
	}
	for char := rune(0); char <= unicode.MaxRune; char++ {
		if char >= 0xD800 && char < 0xE000 {
			continue
		}
		expected, changed := want[char]
		if !changed {
			expected = hexOf(string(char))
		}
		if have := hexOf(normal(string(char))); have != expected {
			t.Fatalf("U+%04X becomes %s, not %s", char, have, expected)
		}
	}
}
