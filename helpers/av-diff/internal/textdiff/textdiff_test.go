package textdiff

import (
	"bytes"
	"fmt"
	"math/rand"
	"os"
	"strings"
	"testing"
	"time"
)

// The time is checked only with AVIARY_TIMING=1 (tests/README.md).
var checksTime = os.Getenv("AVIARY_TIMING") == "1"

// apply rebuilds head from base and the hunks, checking every context and
// removed line against base and every hunk header against its lines.
func apply(t testing.TB, base []byte, hunks []Hunk) []byte {
	t.Helper()
	a, _ := splitLines(base)
	var out bytes.Buffer
	pos := 0     // next base line, 0-based
	headPos := 0 // lines written so far
	for hi, h := range hunks {
		start := h.BaseStart
		if h.BaseLines > 0 {
			start--
		}
		if start < pos {
			t.Fatalf("hunk %d starts at %d, before line %d", hi, start, pos)
		}
		for ; pos < start; pos++ {
			out.WriteString(string(a.line(pos)))
			headPos++
		}
		hs := h.HeadStart
		if h.HeadLines > 0 {
			hs--
		}
		if hs != headPos {
			t.Fatalf("hunk %d head start %d, want %d", hi, hs, headPos)
		}
		var nb, nh int
		for _, l := range h.Lines {
			switch l.Kind {
			case ' ', '-':
				if pos >= a.n() || string(a.line(pos)) != l.Text {
					t.Fatalf("hunk %d: base line %d does not match %q", hi, pos, l.Text)
				}
				pos++
				nb++
				if l.Kind == ' ' {
					out.WriteString(l.Text)
					nh++
					headPos++
				}
			case '+':
				out.WriteString(l.Text)
				nh++
				headPos++
			default:
				t.Fatalf("hunk %d: bad kind %q", hi, l.Kind)
			}
		}
		if nb != h.BaseLines || nh != h.HeadLines {
			t.Fatalf("hunk %d: counts %d,%d, header %d,%d", hi, nb, nh, h.BaseLines, h.HeadLines)
		}
	}
	for ; pos < a.n(); pos++ {
		out.WriteString(string(a.line(pos)))
	}
	return out.Bytes()
}

func check(t testing.TB, base, head []byte) []Hunk {
	t.Helper()
	hunks, ok := Diff(base, head)
	if !ok {
		t.Fatalf("Diff reported binary for text input")
	}
	if got := apply(t, base, hunks); !bytes.Equal(got, head) {
		t.Fatalf("applying hunks gives %q, want %q", got, head)
	}
	return hunks
}

func render(hunks []Hunk) string {
	var sb strings.Builder
	for _, h := range hunks {
		fmt.Fprintf(&sb, "@@ -%d,%d +%d,%d @@\n", h.BaseStart, h.BaseLines, h.HeadStart, h.HeadLines)
		for _, l := range h.Lines {
			sb.WriteByte(l.Kind)
			sb.WriteString(strings.TrimSuffix(l.Text, "\n"))
			sb.WriteByte('\n')
		}
	}
	return sb.String()
}

func lines(s ...string) []byte { return []byte(strings.Join(s, "\n") + "\n") }

func TestDiffTable(t *testing.T) {
	cases := []struct {
		name       string
		base, head []byte
		want       string
	}{
		{"both empty", nil, nil, ""},
		{"equal", lines("a", "b"), lines("a", "b"), ""},
		{"add to empty", nil, lines("a", "b"), "@@ -0,0 +1,2 @@\n+a\n+b\n"},
		{"remove all", lines("a", "b"), nil, "@@ -1,2 +0,0 @@\n-a\n-b\n"},
		{"change middle", lines("1", "2", "3", "4", "5", "6", "7", "8", "9"),
			lines("1", "2", "3", "4", "X", "6", "7", "8", "9"),
			"@@ -2,7 +2,7 @@\n 2\n 3\n 4\n-5\n+X\n 6\n 7\n 8\n"},
		{"insert at top", lines("a", "b", "c", "d", "e"), lines("N", "a", "b", "c", "d", "e"),
			"@@ -1,3 +1,4 @@\n+N\n a\n b\n c\n"},
		{"two hunks", lines("1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "12"),
			lines("X", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "Y"),
			"@@ -1,4 +1,4 @@\n-1\n+X\n 2\n 3\n 4\n@@ -9,4 +9,4 @@\n 9\n 10\n 11\n-12\n+Y\n"},
		{"merged hunk", lines("1", "2", "3", "4", "5", "6", "7", "8"),
			lines("X", "2", "3", "4", "5", "6", "7", "Y"),
			"@@ -1,8 +1,8 @@\n-1\n+X\n 2\n 3\n 4\n 5\n 6\n 7\n-8\n+Y\n"},
		{"no final newline", []byte("a\nb"), []byte("a\nb\n"), "@@ -1,2 +1,2 @@\n a\n-b\n+b\n"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			hunks := check(t, c.base, c.head)
			if got := render(hunks); got != c.want {
				t.Fatalf("got\n%s\nwant\n%s", got, c.want)
			}
		})
	}
}

// The last line of a file with no final newline keeps its text without one.
func TestNoFinalNewlineTextKeepsEnding(t *testing.T) {
	hunks := check(t, []byte("a\nb"), []byte("a\nc"))
	last := hunks[0].Lines[len(hunks[0].Lines)-1]
	if last.Kind != '+' || last.Text != "c" {
		t.Fatalf("last line %q %q", last.Kind, last.Text)
	}
}

func TestIsBinary(t *testing.T) {
	cases := []struct {
		name string
		in   []byte
		want bool
	}{
		{"empty", nil, false},
		{"text", []byte("hello\n"), false},
		{"nul first", []byte{0, 'a'}, true},
		{"nul at 8191", append(bytes.Repeat([]byte{'a'}, BinarySniff-1), 0), true},
		{"nul at 8192", append(bytes.Repeat([]byte{'a'}, BinarySniff), 0), false},
	}
	for _, c := range cases {
		if got := IsBinary(c.in); got != c.want {
			t.Errorf("%s: IsBinary = %v, want %v", c.name, got, c.want)
		}
	}
}

func TestDiffRefusesBinaryAndOversize(t *testing.T) {
	text := lines("a")
	bin := []byte("a\x00b\n")
	for name, pair := range map[string][2][]byte{
		"binary base":    {bin, text},
		"binary head":    {text, bin},
		"base too big":   {make([]byte, MaxSide+1), text},
		"too many lines": {bytes.Repeat([]byte{'\n'}, MaxLines+1), text},
	} {
		if h, ok := Diff(pair[0], pair[1]); ok || h != nil {
			t.Errorf("%s: Diff = %v, %v; want nil, false", name, h, ok)
		}
	}
	// A big NUL-free side within the limits still diffs.
	big := bytes.Repeat([]byte("x\n"), 1000)
	check(t, big, append(big, 'y'))
}

func randomText(r *rand.Rand, n, alphabet int) []byte {
	var b bytes.Buffer
	for range n {
		fmt.Fprintf(&b, "%d\n", r.Intn(alphabet))
	}
	if r.Intn(4) == 0 && b.Len() > 0 {
		b.Truncate(b.Len() - 1)
	}
	return b.Bytes()
}

func TestDiffProperty(t *testing.T) {
	r := rand.New(rand.NewSource(1))
	for i := range 2000 {
		base := randomText(r, r.Intn(40), 1+r.Intn(6))
		head := randomText(r, r.Intn(40), 1+r.Intn(6))
		if i%3 == 0 {
			head = mutate(r, base)
		}
		check(t, base, head)
	}
}

// TestDiffMinimal checks that the edit count matches a plain dynamic program
// on small inputs, so the middle snake search is really Myers and not only the
// fallback.
func TestDiffMinimal(t *testing.T) {
	r := rand.New(rand.NewSource(2))
	for range 500 {
		base := randomText(r, r.Intn(25), 1+r.Intn(4))
		head := randomText(r, r.Intn(25), 1+r.Intn(4))
		hunks := check(t, base, head)
		edits := 0
		for _, h := range hunks {
			for _, l := range h.Lines {
				if l.Kind != ' ' {
					edits++
				}
			}
		}
		a, _ := splitLines(base)
		b, _ := splitLines(head)
		if want := a.n() + b.n() - 2*lcs(a, b); edits != want {
			t.Fatalf("edits %d, minimal %d\nbase %q\nhead %q", edits, want, base, head)
		}
	}
}

func lcs(a, b *side) int {
	n, m := a.n(), b.n()
	dp := make([][]int, n+1)
	for i := range dp {
		dp[i] = make([]int, m+1)
	}
	for i := n - 1; i >= 0; i-- {
		for j := m - 1; j >= 0; j-- {
			if bytes.Equal(a.line(i), b.line(j)) {
				dp[i][j] = dp[i+1][j+1] + 1
			} else {
				dp[i][j] = max(dp[i+1][j], dp[i][j+1])
			}
		}
	}
	return dp[0][0]
}

func mutate(r *rand.Rand, base []byte) []byte {
	ls := strings.SplitAfter(string(base), "\n")
	out := make([]string, 0, len(ls)+4)
	for _, l := range ls {
		switch r.Intn(8) {
		case 0:
		case 1:
			out = append(out, l, "new\n")
		case 2:
			out = append(out, "changed\n")
		default:
			out = append(out, l)
		}
	}
	return []byte(strings.Join(out, ""))
}

// TestDiffLargeScattered diffs two 5 MB sides with scattered edits.
func TestDiffLargeScattered(t *testing.T) {
	r := rand.New(rand.NewSource(3))
	var base bytes.Buffer
	for base.Len() < 5<<20 {
		fmt.Fprintf(&base, "line %08d %040d\n", r.Int63(), r.Int63())
	}
	ls := strings.SplitAfter(base.String(), "\n")
	for range 1000 {
		ls[r.Intn(len(ls))] = fmt.Sprintf("edited %d\n", r.Int63())
	}
	head := []byte(strings.Join(ls, ""))
	start := time.Now()
	hunks := check(t, base.Bytes(), head)
	if el := time.Since(start); checksTime && el > 20*time.Second {
		t.Fatalf("5 MB diff took %v", el)
	}
	if len(hunks) == 0 {
		t.Fatal("no hunks")
	}
}

// TestDiffLargeUnrelated diffs two unrelated 5 MB sides: the edit distance is
// far over MaxEditDistance, so Diff must take the fallback quickly.
func TestDiffLargeUnrelated(t *testing.T) {
	r := rand.New(rand.NewSource(4))
	mk := func() []byte {
		var b bytes.Buffer
		for b.Len() < 5<<20 {
			fmt.Fprintf(&b, "%d %d\n", r.Int63(), r.Int63())
		}
		return b.Bytes()
	}
	base, head := mk(), mk()
	start := time.Now()
	hunks := check(t, base, head)
	if el := time.Since(start); checksTime && el > 20*time.Second {
		t.Fatalf("5 MB unrelated diff took %v", el)
	}
	if len(hunks) != 1 {
		t.Fatalf("fallback gave %d hunks, want 1", len(hunks))
	}
}

// TestDiffRepetitiveWorstCase uses few distinct lines, which makes the
// snakes long; the work bound must keep it fast.
func TestDiffRepetitiveWorstCase(t *testing.T) {
	r := rand.New(rand.NewSource(5))
	base := randomText(r, 300000, 2)
	head := randomText(r, 300000, 2)
	start := time.Now()
	check(t, base, head)
	if el := time.Since(start); checksTime && el > 20*time.Second {
		t.Fatalf("repetitive diff took %v", el)
	}
}

func FuzzDiff(f *testing.F) {
	f.Add([]byte("a\nb\nc\n"), []byte("a\nc\nd"))
	f.Add([]byte(""), []byte("x"))
	f.Add([]byte("1\n2\n3\n4\n5\n6\n7\n8\n"), []byte("1\n2\nX\n4\n5\n6\n7\nY\n"))
	f.Add([]byte("a\x00"), []byte("a"))
	f.Fuzz(func(t *testing.T, base, head []byte) {
		hunks, ok := Diff(base, head)
		if !ok {
			if !IsBinary(base) && !IsBinary(head) {
				t.Fatalf("text input refused")
			}
			return
		}
		if got := apply(t, base, hunks); !bytes.Equal(got, head) {
			t.Fatalf("round trip failed")
		}
	})
}
