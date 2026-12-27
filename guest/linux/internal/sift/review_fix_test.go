package sift

import (
	"strings"
	"testing"
)

// An overwritten write that holds an error is kept as its own line; any
// other overwritten write counts as left out.
func TestRedrawKeepsOverwrittenErrors(t *testing.T) {
	out, left, lost := genericLost("compiling 1\rerror: disk full\rcompiling 3\n")
	// The last write overlays the longer kept one, as a terminal shows it.
	if out != "error: disk full\ncompiling 3 full\n" || left != 1 || !lost {
		t.Fatalf("got %q %d %v", out, left, lost)
	}
	out, left, lost = genericLost("10%\r50%\r100%\n")
	if out != "100%\n" || left != 2 || !lost {
		t.Fatalf("progress: %q %d %v", out, left, lost)
	}
}

// An unterminated OSC eats at most its line; its text counts as left out, or
// is kept when it holds an error.
func TestUnterminatedOSC(t *testing.T) {
	out, left, lost := genericLost("a\x1b]0;title\nnext\n")
	if out != "a\nnext\n" || left != 1 || !lost {
		t.Fatalf("got %q %d %v", out, left, lost)
	}
	out, _, _ = genericLost("\x1b]0;fatal: bad object\nnext\n")
	if !strings.Contains(out, "fatal: bad object") || !strings.HasSuffix(out, "next\n") {
		t.Fatalf("error text eaten: %q", out)
	}
}

// Erase in line is applied inside the redraw, before other codes are removed.
func TestEraseInLine(t *testing.T) {
	cases := []struct{ in, want string }{
		{"downloading 99%\r\x1b[Kdone\n", "done\n"},
		{"downloading 99%\r\x1b[0Kdone\n", "done\n"},
		{"abcdef\r\x1b[2Kxy\n", "xy\n"},
		{"abcdef\x1b[3G\x1b[1K\n", "   def\n"},
		{"\x1b[31mred\x1b[0m\x1b[K\n", "red\n"},
	}
	for _, c := range cases {
		if out, _, _ := genericLost(c.in); out != c.want {
			t.Errorf("%q: got %q want %q", c.in, out, c.want)
		}
	}
	// Erased text with no carriage return is still text left out.
	if _, left, lost := genericLost("secret\x1b[2K\n"); left != 1 || !lost {
		t.Fatalf("erase not counted: %d %v", left, lost)
	}
}

// The flag comes from the passes, not from a search for the marker text.
func TestLostFlagIsNotTheMarkerText(t *testing.T) {
	// Colour only: nothing lost.
	if res := Sift(Input{Command: "make", Stdout: "\x1b[31mred\x1b[0m\n"}, Cap); !res.Changed || res.Lost {
		t.Fatalf("colour: %+v", res)
	}
	// Input that already holds the marker text and is not shortened: nothing lost.
	text := "[Aviary cut 5 bytes of this output]\n"
	if res := Sift(Input{Command: "make", Stdout: text}, Cap); res.Changed || res.Lost {
		t.Fatalf("marker in input: %+v", res)
	}
	// A long line cut: lost, though no line was left out.
	if res := Sift(Input{Command: "make", Stdout: strings.Repeat("a", 3000) + "\n"}, Cap); !res.Lost {
		t.Fatalf("long line: %+v", res)
	}
	if res := Sift(Input{Command: "make", Stdout: "x\nx\nx\n"}, Cap); !res.Lost || res.LinesLeftOut != 2 {
		t.Fatalf("repeat: %+v", res)
	}
}

// Two different long lines with equal cut forms are not a repeat.
func TestRepeatsCompareTheWholeLine(t *testing.T) {
	head, tail := strings.Repeat("h", 1500), strings.Repeat("t", 1500)
	var lines []string
	for _, mid := range []string{"A", "B", "C", "D"} {
		lines = append(lines, head+mid+tail)
	}
	out, left, _ := genericLost(strings.Join(lines, "\n") + "\n")
	if strings.Contains(out, "repeats") || left != 0 || strings.Count(out, "\n") != 4 {
		t.Fatalf("different lines joined: left %d, %d lines", left, strings.Count(out, "\n"))
	}
}

// When any part of the command reads, only the cap runs and no kept byte
// changes.
func TestReadingPartGetsTheCapOnly(t *testing.T) {
	text := "a\r\nb\x1b[31m\r\nx\nx\nx\n"
	for _, cmd := range []string{"cd x && cat f", "cat f | grep a", "git diff; make", "aviary-sift recall abcdefgh"} {
		if res := Sift(Input{Command: cmd, Stdout: text}, Smart); res.Changed || res.Stdout != text {
			t.Errorf("%q changed the text: %q", cmd, res.Stdout)
		}
	}
	long := strings.Repeat("ab\r\n", 20000)
	res := Sift(Input{Command: "cd x && cat f", Stdout: long}, Smart)
	head, tail, _ := cutPoints(long)
	if !strings.HasPrefix(res.Stdout, long[:head]) || !strings.HasSuffix(res.Stdout, long[tail:]) || !res.Lost {
		t.Fatal("the cap changed a kept byte")
	}
}

// Memory of a line made of many carriage returns does not grow with the
// number of writes.
func TestManyRedrawsInOneLine(t *testing.T) {
	in := strings.Repeat("ab\r", 1<<20) + "end\n"
	out, left, lost := genericLost(in)
	if out != "end\n" || left != 1<<20 || !lost {
		t.Fatalf("got %q %d", out, left)
	}
}
