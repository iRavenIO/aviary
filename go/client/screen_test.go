package client

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"os"
	"strings"
	"testing"
)

func throughScreen(t *testing.T, piece int, input []byte) []byte {
	t.Helper()
	var out bytes.Buffer
	s := NewScreen(&out)
	for len(input) > 0 {
		n := min(piece, len(input))
		if got, err := s.Write(input[:n]); got != n || err != nil {
			t.Fatal(got, err)
		}
		if len(s.held) > mostHeld {
			t.Fatalf("%d bytes are held", len(s.held))
		}
		input = input[n:]
	}
	return out.Bytes()
}

// The cases of the filter on a Mac.
func TestScreen(t *testing.T) {
	text, err := os.ReadFile("../../tests/fixtures/terminal-filter/cases.json")
	if err != nil {
		t.Fatal(err)
	}
	var cases []struct{ Name, Input, Expected string }
	if err := json.Unmarshal(text, &cases); err != nil || len(cases) < 60 {
		t.Fatal(len(cases), err)
	}
	for _, c := range cases {
		input, err := hex.DecodeString(c.Input)
		if err != nil {
			t.Fatal(err)
		}
		for _, piece := range []int{1, 2, 3, len(input) + 1} {
			if got := hex.EncodeToString(throughScreen(t, piece, input)); got != c.Expected {
				t.Errorf("%s, in pieces of %d: %s and not %s", c.Name, piece, got, c.Expected)
			}
		}
	}
}

func TestScreenHoldsLittle(t *testing.T) {
	a := strings.Repeat("a", 5000)
	for input, want := range map[string]string{
		"\x1b]52;c;" + a + "\x07after":                "after",
		"\x1b]0;" + a + "\x1b[1mok":                   "\x1b[1mok",
		"\x1b]0;" + a + "\x07":                        "",
		"\x1b]0;" + a[:3000] + "\x07":                 "\x1b]0;" + a[:256] + "\x07",
		"\x1b]2;" + strings.Repeat("é", 300) + "\x07": "\x1b]2;" + strings.Repeat("é", 256) + "\x07",
		"\x1b[" + strings.Repeat("1", 6000) + "mx":    "x",
		"\x1b(" + strings.Repeat(" ", 6000) + "Bx":    "x",
		"\x1bP" + a + "\x1b\\x":                       "x",
	} {
		for _, piece := range []int{1, 7, 1 << 20} {
			if got := throughScreen(t, piece, []byte(input)); string(got) != want {
				t.Errorf("%.20q in pieces of %d: %.60q", input, piece, got)
			}
		}
	}
}

// Whatever comes in, nothing goes out that is not text or a sequence of the two kinds, and how it is cut makes no difference.
func FuzzScreen(f *testing.F) {
	f.Add([]byte("\x1b]52;c;aGk=\x07\x9b21t\xc2\x9d"))
	f.Fuzz(func(t *testing.T, input []byte) {
		whole := throughScreen(t, len(input)+1, input)
		if !bytes.Equal(whole, throughScreen(t, 1, input)) {
			t.Error("the pieces make a difference")
		}
		if again := throughScreen(t, len(whole)+1, whole); !bytes.Equal(again, whole) {
			t.Errorf("%q passes as %q and then as %q", input, whole, again)
		}
		if bytes.Contains(whole, []byte("\x1b]52")) || bytes.Contains(whole, []byte("\x1bP")) {
			t.Errorf("%q", whole)
		}
	})
}
