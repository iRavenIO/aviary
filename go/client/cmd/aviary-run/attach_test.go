package main

import (
	"bytes"
	"io"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/client/internal/stand"
)

// typist is a keyboard. It ends only with the test, as one does.
func typist(t *testing.T) *io.PipeWriter {
	t.Helper()
	r, w := io.Pipe()
	before, size, pause := keyboard, window, breath
	keyboard, window, breath = r, func() (int, int) { return 101, 33 }, 10*time.Millisecond
	t.Cleanup(func() { _ = w.Close(); keyboard, window, breath = before, size, pause })
	return w
}

func TestAttach(t *testing.T) {
	p := stand.New(t, fixtures)
	p.Live.Echo = true
	w := typist(t)
	go func() {
		_, _ = io.WriteString(w, "red \x1b[31mx\x1b[0m \x1b]52;c;aGk=\x07\x1b[21t")
		_, _ = io.WriteString(w, "\x04")
	}()
	code, out, trouble := call(t, "attach", "--place", p.File(p.Core), stand.Run)
	if code != 0 || !strings.Contains(out, "red \x1b[31mx\x1b[0m ") || strings.Contains(out, "]52") || strings.Contains(out, "21t") {
		t.Errorf("%d %q %s", code, out, trouble)
	}
	if got := p.Live.Typed(); !strings.HasPrefix(got, "red ") || !strings.HasSuffix(got, "\x04") {
		t.Errorf("the program got %q", got)
	}
	if !slices.ContainsFunc(p.Live.Heard(), func(s string) bool { return strings.Contains(s, "101") && strings.Contains(s, "33") }) {
		t.Errorf("no size: %q", p.Live.Heard())
	}
}

// A line that breaks is taken up again. What the program did not get is not typed twice, and the person hears of it.
func TestAttachAfterABreak(t *testing.T) {
	p := stand.New(t, fixtures)
	p.Live.Echo, p.Live.CutTyped, p.Live.LoseTyped = true, 8, 3
	w := typist(t)
	go func() {
		_, _ = io.WriteString(w, "12345678")
		for p.Live.Typed() != "12345" {
			time.Sleep(time.Millisecond)
		}
		time.Sleep(200 * time.Millisecond)
		_, _ = io.WriteString(w, "again\x04")
	}()
	code, out, trouble := call(t, "attach", "--place", p.File(p.Core), stand.Run)
	if code != 0 || p.Live.Typed() != "12345again\x04" || !strings.Contains(out, "12345again") || !strings.Contains(trouble, "may not have arrived") {
		t.Errorf("%d %q %q %s", code, out, p.Live.Typed(), trouble)
	}
}

func TestLeaving(t *testing.T) {
	p := stand.New(t, fixtures)
	p.Live.Echo = true
	w := typist(t)
	go func() { _, _ = io.WriteString(w, "ab"); _, _ = io.WriteString(w, "c\x1dnot this") }()
	code, _, trouble := call(t, "attach", "--place", p.File(p.Core), stand.Run)
	if code != 0 || !strings.Contains(trouble, "the run goes on") || strings.Contains(p.Live.Typed(), "not") {
		t.Errorf("%d %q %s", code, p.Live.Typed(), trouble)
	}
}

func TestKeys(t *testing.T) {
	for input, want := range map[string]string{
		"abc":                            "abc",
		"ab\x1dc":                        "ab!",
		"\x1b[93;5uc":                    "!",
		"x\x1b[93;5:1uc":                 "x!",
		"\x1b[27;5;93~":                  "!",
		"\x1b[200~a\x1db\x1b[201~c\x1dd": "\x1b[200~a\x1db\x1b[201~c!",
		"\x1b[A\x1b[9":                   "\x1b[A\x1b[9",
	} {
		for _, piece := range []int{1, 3, 100} {
			var k keys
			var got bytes.Buffer
			left := false
			for b := []byte(input); len(b) > 0 && !left; {
				n := min(piece, len(b))
				if piece == 1 && b[0] == 0x1b && len(b) > 1 {
					n = 2 // a terminal writes a key in one go, and a lone escape is not held
				}
				var pass []byte
				pass, left = k.feed(b[:n])
				got.Write(pass)
				b = b[n:]
			}
			if left {
				got.WriteByte('!')
			} else {
				got.Write(k.rest())
			}
			if got.String() != want {
				t.Errorf("%q in pieces of %d: %q", input, piece, got.String())
			}
		}
	}
}

func TestTheCallsOfALiveRun(t *testing.T) {
	p := stand.New(t, fixtures)
	place := p.File(p.Core)
	for _, c := range []struct {
		args        []string
		code        int
		heard, says string
	}{
		{[]string{"change", "--set", `run.network.allow=["a.example.com"]`, stand.Run}, 0, `/settings {"settings":{"run.network.allow":["a.example.com"]}}`, "settings"},
		{[]string{"change", stand.Run}, exitUsage, "", "--set"},
		{[]string{"change", "--set", "run.network.mode=blocked", stand.Run}, exitUsage, "", "no JSON"},
		{[]string{"requests", stand.Run}, 0, "/access-requests ", "new.example.com:443"},
		{[]string{"answer", stand.Run, "req_1", "once"}, 0, `/access-requests/req_1/answer {"answer":"once"}`, "once"},
		{[]string{"answer", stand.Run, "../x", "once"}, exitFailed, "", ""},
		{[]string{"answer", stand.Run, "req_1"}, exitUsage, "", "deny"},
		{[]string{"control", stand.Run, "mode", "plan"}, 0, `/controls {"control":"mode","value":"plan"}`, "plan"},
	} {
		code, out, trouble := call(t, append([]string{c.args[0], "--place", place}, c.args[1:]...)...)
		if code == exitUnavailable && c.code == exitFailed {
			code = exitFailed
		}
		if code != c.code || !strings.Contains(out+trouble, c.says) || c.heard != "" && !strings.Contains(strings.Join(p.Live.Heard(), "\n"), c.heard) {
			t.Errorf("%v: %d %s %s; the place heard %q", c.args, code, out, trouble, p.Live.Heard())
		}
		tame(t, out+trouble)
	}
	if heard := strings.Join(p.Live.Heard(), "\n"); strings.Contains(heard, "x/answer") {
		t.Error(heard)
	}
}
