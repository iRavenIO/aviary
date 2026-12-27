package sift

import (
	"math/rand"
	"strings"
	"testing"
	"unicode/utf8"
)

func TestGenericGolden(t *testing.T) {
	long := strings.Repeat("a", 2500)
	cases := []struct {
		name, in, want string
		left           int
	}{
		{"empty", "", "", 0},
		{"plain", "one\ntwo\n", "one\ntwo\n", 0},
		{"no final newline", "one\ntwo", "one\ntwo", 0},
		{"only newline", "\n", "\n", 0},
		{"csi colour", "\x1b[31mred\x1b[0m text\n", "red text\n", 0},
		{"csi erase then cursor", "a\x1b[2K\x1b[1Gb\n", "b\n", 1},
		{"osc with bel", "\x1b]0;title\x07after\n", "after\n", 0},
		{"osc with st", "\x1b]8;;http://x\x1b\\link\x1b]8;;\x1b\\\n", "link\n", 0},
		{"osc without end stops at the line", "\x1b]0;title\nnext\n", "\nnext\n", 1},
		{"single esc forms", "\x1b7a\x1b8b\x1b=c\x1bMd\n", "abcd\n", 0},
		{"lone esc at end", "abc\x1b", "abc", 0},
		{"other c0 removed", "a\x07b\x08c\x0bd\ne\tf\n", "abcd\ne\tf\n", 0},
		{"redraw keeps the last state", "10%\r50%\r100%\ndone\n", "100%\ndone\n", 2},
		{"redraw shorter overlays", "hello\rhi\n", "hillo\n", 1},
		{"redraw at the end of the text", "abc\r", "abc", 0},
		{"crlf is a plain end", "a\r\nb\r\n", "a\nb\n", 0},
		{"redraw with multibyte", "héllo\rü\n", "üéllo\n", 1},
		{"two equal lines stay", "x\nx\ny\n", "x\nx\ny\n", 0},
		{"three equal lines", "x\nx\nx\ny\n", "x\n[Aviary: the line above repeats 2 more times]\ny\n", 2},
		{"a long run", strings.Repeat("ok\n", 100), "ok\n[Aviary: the line above repeats 99 more times]\n", 99},
		{"run at the end without newline", "a\nx\nx\nx", "a\nx\n[Aviary: the line above repeats 2 more times]", 2},
		{"blank lines joined", "a\n\n\n\nb\n", "a\n\nb\n", 2},
		{"one blank stays", "a\n\nb\n", "a\n\nb\n", 0},
		{"blank run at the start", "\n\n\na\n", "\na\n", 2},
		{"blank run at the end", "a\n\n\n", "a\n\n", 1},
		{"long line", long + "\n", cutLine(long) + "\n", 0},
		{"nul left alone", "a\x00\x1b[31mb\n\n\n\n", "a\x00\x1b[31mb\n\n\n\n", 0},
		{"not utf-8 left alone", "a\xff\x1b[31mb\n", "a\xff\x1b[31mb\n", 0},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got, left := generic(c.in)
			if got != c.want || left != c.left {
				t.Fatalf("generic(%q)\n got %q (%d)\nwant %q (%d)", c.in, got, left, c.want, c.left)
			}
		})
	}
}

func TestLongLineKeepsStartAndEndOnRuneBoundaries(t *testing.T) {
	// Three-byte runes put the cut points inside a character.
	line := strings.Repeat("€", 1500)
	out, _ := generic(line)
	if !utf8.ValidString(out) {
		t.Fatalf("the cut split a character")
	}
	if !strings.HasPrefix(out, "€€€") || !strings.HasSuffix(out, "€€€") {
		t.Fatalf("start or end lost: %q", out[:20])
	}
	if !strings.Contains(out, "[Aviary cut ") || len(out) >= len(line) {
		t.Fatalf("not shortened with a count: %d bytes", len(out))
	}
	if again, _ := generic(out); again != out {
		t.Fatalf("a cut line is cut again")
	}
}

func TestAPassThatPanicsGivesItsInputBack(t *testing.T) {
	boom := func(string) (string, int, bool) { panic("boom") }
	out, left, lost := run(boom, "keep me")
	if out != "keep me" || left != 0 || lost {
		t.Fatalf("got %q %d", out, left)
	}
	fine := func(s string) (string, int, bool) { return strings.ToUpper(s), 1, true }
	if out, left, _ := run(fine, "ab"); out != "AB" || left != 1 {
		t.Fatalf("a good pass changed: %q %d", out, left)
	}
}

func TestARulePanicGivesTheGenericResult(t *testing.T) {
	defer SetRules(nil)
	SetRules(func(Program, Args, Input, string, string) (string, string, string, int, bool) {
		panic("rule")
	})
	res := Sift(Input{Command: "go test ./...", Stdout: "a\na\na\n"}, Smart)
	if res.Rule != "" || !strings.Contains(res.Stdout, "repeats 2 more times") {
		t.Fatalf("got %+v", res)
	}
}

func TestSiftPasses(t *testing.T) {
	big := strings.Repeat("line of output\n", 5000)
	t.Run("generic then cap", func(t *testing.T) {
		in := Input{Command: "make", Stdout: "\x1b[32mok\x1b[0m\n" + big}
		res := Sift(in, Cap)
		if !res.Changed || strings.Contains(res.Stdout, "\x1b") || res.BytesOut >= res.BytesIn {
			t.Fatalf("got %+v", res)
		}
		if res.LinesLeftOut < 4990 {
			t.Fatalf("lines left out: %d", res.LinesLeftOut)
		}
	})
	t.Run("read commands get the cap only", func(t *testing.T) {
		text := "\x1b[31mred\x1b[0m\nx\nx\nx\n"
		res := Sift(Input{Command: "cat file", Stdout: text}, Smart)
		if res.Stdout != text || res.Changed {
			t.Fatalf("cat output changed: %q", res.Stdout)
		}
		long := strings.Repeat("0123456789", 5000)
		res = Sift(Input{Command: "git diff", Stdout: long}, Smart)
		if !strings.Contains(res.Stdout, "[Aviary cut ") {
			t.Fatalf("the cap did not run")
		}
	})
	t.Run("switched off keeps the cap only", func(t *testing.T) {
		text := "x\nx\nx\n"
		res := Sift(Input{Command: "AVIARY_SIFT=0 make", Stdout: text}, Smart)
		if res.Stdout != text {
			t.Fatalf("got %q", res.Stdout)
		}
	})
	t.Run("stderr is shortened too", func(t *testing.T) {
		res := Sift(Input{Command: "make", Stderr: "e\ne\ne\ne\n"}, Smart)
		if !strings.Contains(res.Stderr, "repeats 3 more times") || res.LinesLeftOut != 3 {
			t.Fatalf("got %+v", res)
		}
	})
	t.Run("nothing to do", func(t *testing.T) {
		res := Sift(Input{Command: "ls", Stdout: "a\nb\n"}, Smart)
		if res.Changed || res.Stdout != "a\nb\n" || res.BytesIn != res.BytesOut {
			t.Fatalf("got %+v", res)
		}
	})
}

func TestRuleHookRuns(t *testing.T) {
	defer SetRules(nil)
	var gotProgram Program
	SetRules(func(p Program, a Args, in Input, stdout, stderr string) (string, string, string, int, bool) {
		gotProgram = p
		return "short\n", stderr, "test-rule", 7, true
	})
	res := Sift(Input{Command: "FOO=1 sudo -u x python -m pytest -q", Stdout: "long output\n"}, Smart)
	if gotProgram != "pytest" || res.Rule != "test-rule" || res.Stdout != "short\n" || res.LinesLeftOut != 7 {
		t.Fatalf("got %q %+v", gotProgram, res)
	}
	// The cap level and a compound command never reach the rules.
	gotProgram = ""
	Sift(Input{Command: "pytest", Stdout: "x\n"}, Cap)
	Sift(Input{Command: "pytest && echo", Stdout: "x\n"}, Smart)
	if gotProgram != "" {
		t.Fatalf("a rule ran: %q", gotProgram)
	}
}

// genText makes a text from the pieces that the generic pass treats.
func genText(r *rand.Rand) string {
	pieces := []string{
		"a", "b", "line", "\n", "\n", "\n", "\r", "\r\n", "\x1b[31m", "\x1b[0m", "\x1b]0;t\x07",
		"\x1b]8;;u\x1b\\", "\x1b", "\x07", "\t", " ", "é", "€", "\xf0\x9f\x98\x80", "x\nx\nx\n",
		"[Aviary: the line above repeats 2 more times]\n", strings.Repeat("z", 1200),
		strings.Repeat("y", 2100),
	}
	var b strings.Builder
	for n := r.Intn(30); n > 0; n-- {
		b.WriteString(pieces[r.Intn(len(pieces))])
	}
	return b.String()
}

func checkGenericProperties(t *testing.T, in string) {
	t.Helper()
	out, left := generic(in)
	if !utf8.ValidString(in) || strings.IndexByte(in, 0) >= 0 {
		if out != in {
			t.Fatalf("not left alone: %q", in)
		}
		return
	}
	if !utf8.ValidString(out) {
		t.Fatalf("output is not UTF-8 for %q", in)
	}
	// The output is no longer than the input plus its count lines.
	if len(out) > len(in)+64*left {
		t.Fatalf("output longer than input plus count lines: %d > %d+64*%d", len(out), len(in), left)
	}
	// Nothing else settles idempotence: the pass runs one round (repeats are compared on the
	// whole line), so a second run may still join count lines. It never grows the text.
	if again, _ := generic(out); len(again) > len(out) {
		t.Fatalf("a second run grew the text for %q", in)
	}
	if in == "" && out != "" {
		t.Fatalf("an empty input gave %q", out)
	}
}

func TestGenericPropertiesOnRandomText(t *testing.T) {
	r := rand.New(rand.NewSource(1))
	for i := 0; i < 3000; i++ {
		checkGenericProperties(t, genText(r))
	}
}

func FuzzGeneric(f *testing.F) {
	for _, s := range []string{"", "a\n", "x\nx\nx\n", "\x1b[31mred", "a\rb\r\n", "\n\n\n", "\x1b]0;t", "\xff"} {
		f.Add(s)
	}
	r := rand.New(rand.NewSource(2))
	for i := 0; i < 20; i++ {
		f.Add(genText(r))
	}
	f.Fuzz(func(t *testing.T, in string) { checkGenericProperties(t, in) })
}

// worstCases are inputs that would make a pass quadratic if it were.
func worstCases(size int) map[string]string {
	rep := func(unit string) string { return strings.Repeat(unit, size/len(unit)+1)[:size] }
	return map[string]string{
		"one giant line":            rep("a"),
		"equal lines":               rep("x\n"),
		"alternating equal lines":   rep("x\ny\n"),
		"only line feeds":           rep("\n"),
		"redraws in one line":       rep("ab\r"),
		"escape sequences":          rep("\x1b[31m\x1b[0m"),
		"escape without final byte": rep("\x1b[") + "end",
		"unterminated osc":          "\x1b]" + rep("o"),
		"long lines":                rep(strings.Repeat("l", 3000) + "\n"),
		"blank and spaces":          rep(" \n\n \n"),
		"control characters":        rep("\x01\x02\x03a"),
		"multibyte":                 rep("€"),
	}
}

func TestGenericIsLinearOnWorstCases(t *testing.T) {
	size := 16 << 20
	if testing.Short() {
		size = 1 << 20
	}
	for name, in := range worstCases(size) {
		t.Run(name, func(t *testing.T) {
			out, _ := generic(in)
			if len(out) > len(in)+4096 {
				t.Fatalf("output grew: %d -> %d", len(in), len(out))
			}
		})
	}
}

func BenchmarkGeneric16MiB(b *testing.B) {
	for name, in := range worstCases(16 << 20) {
		b.Run(name, func(b *testing.B) {
			b.SetBytes(int64(len(in)))
			for i := 0; i < b.N; i++ {
				generic(in)
			}
		})
	}
}
