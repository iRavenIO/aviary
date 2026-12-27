package streamread

import (
	"strings"
	"testing"
)

// fakeSink records events and keeps a byte budget like a decoder does.
type fakeSink struct {
	off     bool
	budget  int
	held    int
	events  []string
	tooLong []string
	over    int
}

func (k *fakeSink) Off() bool { return k.off }
func (k *fakeSink) Hold(dst *[]byte, p []byte) bool {
	if k.held+len(p) > k.budget {
		return false
	}
	k.held += len(p)
	*dst = append(*dst, p...)
	return true
}
func (k *fakeSink) Give(n int)       { k.held -= n }
func (k *fakeSink) Drop(dst *[]byte) { k.held -= len(*dst); *dst = nil }
func (k *fakeSink) TooLong(r string) { k.tooLong = append(k.tooLong, r); k.off = true }
func (k *fakeSink) OverBudget()      { k.over++; k.off = true }
func (k *fakeSink) Event(d []byte)   { k.events = append(k.events, string(d)) }

func feed(s *SSE, k *fakeSink, parts ...string) {
	for _, p := range parts {
		s.Feed([]byte(p), k)
	}
}

func TestSSEFraming(t *testing.T) {
	cases := map[string][]string{
		"LF":                   {"data: a\n\ndata: b\n\n"},
		"CR LF":                {"data: a\r\n\r\ndata: b\r\n\r\n"},
		"CR":                   {"data: a\r\rdata: b\r\r"},
		"CR then LF in a part": {"data: a\r", "\n\r", "\ndata: b\n\n"},
		"byte by byte":         strings.Split("event: x\ndata: a\n: note\n\nid: 1\ndata:b\n\n", ""),
	}
	for name, parts := range cases {
		s := &SSE{MaxLine: 100}
		k := &fakeSink{budget: 1000}
		feed(s, k, parts...)
		if strings.Join(k.events, "|") != "a|b" {
			t.Errorf("%s: events %q", name, k.events)
		}
		if k.held != 0 || s.Pending() {
			t.Errorf("%s: held %d pending %v", name, k.held, s.Pending())
		}
	}
}

func TestSSEJoinsDataLines(t *testing.T) {
	s := &SSE{MaxLine: 100}
	k := &fakeSink{budget: 1000}
	feed(s, k, "data: a\ndata\ndata: b\n\n")
	if len(k.events) != 1 || k.events[0] != "a\n\nb" {
		t.Fatalf("events %q", k.events)
	}
}

func TestSSEPendingAtEnd(t *testing.T) {
	s := &SSE{MaxLine: 100}
	k := &fakeSink{budget: 1000}
	feed(s, k, "data: a\n")
	if !s.Pending() {
		t.Fatal("an open event is not pending")
	}
	s = &SSE{MaxLine: 100}
	feed(s, k, "data: a")
	if !s.Pending() {
		t.Fatal("an open line is not pending")
	}
}

// A line over the limit stops the reader, even when it comes in parts, and
// its bytes go back to the budget.
func TestSSERefusesLongLine(t *testing.T) {
	s := &SSE{MaxLine: 10}
	k := &fakeSink{budget: 1000}
	feed(s, k, "data: 1234", "56789\n\n")
	if len(k.tooLong) != 1 || !strings.Contains(k.tooLong[0], "line") || len(k.events) != 0 {
		t.Fatalf("tooLong %q events %q", k.tooLong, k.events)
	}
	if k.held != 0 {
		t.Fatalf("held %d after the refusal", k.held)
	}
	feed(s, k, "data: x\n\n")
	if len(k.events) != 0 {
		t.Fatal("the reader went on after a refusal")
	}
}

// Many short data lines can not build an event over the limit.
func TestSSERefusesLongEvent(t *testing.T) {
	s := &SSE{MaxLine: 10}
	k := &fakeSink{budget: 1000}
	feed(s, k, strings.Repeat("data: abcd\n", 5)+"\n")
	if len(k.tooLong) != 1 || !strings.Contains(k.tooLong[0], "event") || len(k.events) != 0 {
		t.Fatalf("tooLong %q events %q", k.tooLong, k.events)
	}
}

func TestSSEStopsWhenBudgetIsOut(t *testing.T) {
	s := &SSE{MaxLine: 100}
	k := &fakeSink{budget: 8}
	feed(s, k, "data: abcdefgh\n\n")
	if k.over != 1 || len(k.events) != 0 {
		t.Fatalf("over %d events %q", k.over, k.events)
	}
}

func TestSSEReset(t *testing.T) {
	s := &SSE{MaxLine: 100}
	k := &fakeSink{budget: 1000}
	feed(s, k, "data: a\ndata: b")
	s.Reset()
	if len(s.line) != 0 || s.data != nil {
		t.Fatal("Reset kept bytes")
	}
}

func FuzzSSE(f *testing.F) {
	f.Add([]byte("data: a\r\n\r\ndata: b\n\n"), 3)
	f.Fuzz(func(t *testing.T, data []byte, cut int) {
		s := &SSE{MaxLine: 64}
		k := &fakeSink{budget: 256}
		if cut < 0 || cut > len(data) {
			cut = len(data) / 2
		}
		s.Feed(data[:cut], k)
		s.Feed(data[cut:], k)
		if !k.off && !s.Pending() && k.held != 0 {
			t.Fatalf("held %d with nothing open", k.held)
		}
	})
}
