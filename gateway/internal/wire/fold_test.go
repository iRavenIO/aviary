package wire

import (
	"strings"
	"testing"
)

// The fold words are a closed list, checked as the cache words are.
func TestFoldReasonChecked(t *testing.T) {
	for _, w := range FoldReasons {
		e := goodContext(func(e *Event) {
			e.Attrs.Strings[AttrFoldReason] = w
			e.Attrs.Ints[AttrFoldedTurns] = 3
			e.Attrs.Ints[AttrFoldedBytes] = 40000
		})
		if _, err := DecodeRecord(rawEncode(t, e)); err != nil {
			t.Errorf("%s: %v", w, err)
		}
	}
	bad := map[string]func(*Event){
		"word unknown":  func(e *Event) { e.Attrs.Strings[AttrFoldReason] = "Kept" },
		"word empty":    func(e *Event) { e.Attrs.Strings[AttrFoldReason] = "" },
		"word a number": func(e *Event) { e.Attrs.Ints[AttrFoldReason] = 1 },
		"word 1 kB":     func(e *Event) { e.Attrs.Strings[AttrFoldReason] = strings.Repeat("k", 1000) },
	}
	for name, f := range bad {
		e := goodContext(f)
		if _, err := Encode(e); err == nil {
			t.Errorf("%s: encoded", name)
		}
		if _, err := DecodeRecord(rawEncode(t, e)); err == nil {
			t.Errorf("%s: decoded", name)
		}
	}
}

// Start.Fold is optional and left out when false.
func TestStartFoldRoundTrip(t *testing.T) {
	st := Start{Mode: ModeOpen}
	b, err := Encode(st)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(b), "fold") {
		t.Fatalf("a start without the fold names it: %s", b)
	}
	st.Fold = FoldModel
	if b, err = Encode(st); err != nil || !strings.Contains(string(b), `"fold":"model"`) {
		t.Fatalf("%s %v", b, err)
	}
	m, err := DecodeControl(b)
	if err != nil {
		t.Fatal(err)
	}
	if got, ok := m.(Start); !ok || got.Fold != FoldModel {
		t.Fatalf("decoded %+v", m)
	}
}

// An empty or unknown mode is off and does not refuse the start.
func TestFoldModeOf(t *testing.T) {
	cases := map[string]string{"": FoldOff, "off": FoldOff, "rules": FoldRules, "model": FoldModel,
		"Rules": FoldOff, " model": FoldOff, "true": FoldOff, "model\x00": FoldOff}
	for in, want := range cases {
		if got := FoldModeOf(in); got != want {
			t.Errorf("FoldModeOf(%q) = %q, want %q", in, got, want)
		}
		b, err := Encode(Start{Mode: ModeOpen, Fold: in})
		if err != nil {
			t.Fatalf("%q: %v", in, err)
		}
		if _, err := DecodeControl(b); err != nil {
			t.Errorf("%q: start refused: %v", in, err)
		}
	}
}
