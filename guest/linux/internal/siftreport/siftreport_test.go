package siftreport

import (
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

func TestEncodeParse(t *testing.T) {
	data := Encode(Report{Rule: "go-test", BytesIn: 100, BytesOut: 10, LinesLeftOut: 4})
	m, ok := Parse(data)
	want := proto.SiftReport{Rule: "go-test", Calls: 1, BytesIn: 100, BytesOut: 10, LinesLeftOut: 4}
	if !ok || m != want {
		t.Fatalf("parsed %+v, %v from %s", m, ok, data)
	}
}

// The sender never sends what the reader refuses: numbers are clamped and an unknown rule
// becomes generic.
func TestEncodeClamps(t *testing.T) {
	for _, r := range []Report{
		{Rule: "go-test", BytesIn: 10, BytesOut: 20, LinesLeftOut: -3},
		{Rule: "made-up", BytesIn: proto.SiftBytesMax * 4, BytesOut: -1, LinesLeftOut: 1 << 40},
		{Rule: "", BytesIn: -5},
	} {
		if _, ok := Parse(Encode(r)); !ok {
			t.Errorf("%+v: the reader refuses %s", r, Encode(r))
		}
	}
	if m, _ := Parse(Encode(Report{Rule: "made-up", BytesIn: 1})); m.Rule != "generic" {
		t.Errorf("an unknown rule is sent as %q", m.Rule)
	}
}

func TestRuleOf(t *testing.T) {
	for _, c := range []struct {
		rule string
		cap  bool
		want string
	}{
		{"go-test", false, "go-test"}, {"", false, "generic"}, {"", true, "cap"},
		{"made-up", false, "generic"}, {"repeat", false, "generic"}, {"cap", false, "generic"},
	} {
		if got := RuleOf(c.rule, c.cap); got != c.want {
			t.Errorf("RuleOf(%q, %v) = %q, want %q", c.rule, c.cap, got, c.want)
		}
	}
}

// Negative: every malformed datagram is refused.
func TestParseRefuses(t *testing.T) {
	for _, d := range []string{
		"", "{", "[]", "null", `"go-test"`, "\xff",
		`{"rule":"go-test","bytesIn":1,"bytesOut":0}`,
		`{"rule":"go-test","bytesIn":1,"bytesOut":0,"linesLeftOut":0,"x":0}`,
		`{"rule":"rm","bytesIn":1,"bytesOut":0,"linesLeftOut":0}`,
		`{"rule":"go-test","bytesIn":-1,"bytesOut":0,"linesLeftOut":0}`,
		`{"rule":"go-test","bytesIn":16777217,"bytesOut":0,"linesLeftOut":0}`,
		`{"rule":"go-test","bytesIn":9223372036854775808,"bytesOut":0,"linesLeftOut":0}`,
		`{"rule":"go-test","bytesIn":5,"bytesOut":6,"linesLeftOut":0}`,
		`{"rule":"go-test","bytesIn":5,"bytesOut":1,"linesLeftOut":16777217}`,
		`{"rule":"go-test","bytesIn":5.0,"bytesOut":1,"linesLeftOut":0}`,
		`{"rule":"go-test","bytesIn":"5","bytesOut":1,"linesLeftOut":0}`,
		`{"rule":null,"bytesIn":5,"bytesOut":1,"linesLeftOut":0}`,
		`{"RULE":"go-test","bytesIn":5,"bytesOut":1,"linesLeftOut":0}`,
		`{"rule":"go-test","bytesIn":5,"bytesOut":1,"linesLeftOut":0,"pad":"` + strings.Repeat("x", 600) + `"}`,
	} {
		if m, ok := Parse([]byte(d)); ok {
			t.Errorf("accepted %q as %+v", d, m)
		}
	}
}

// Negative: no socket, an empty path and a socket that is not a datagram socket all return
// without a panic or an error the hook could see.
func TestSendNeverFails(t *testing.T) {
	Send("", Report{Rule: "go-test"})
	Send(t.TempDir()+"/none.sock", Report{Rule: "go-test", BytesIn: 1})
	Send(t.TempDir(), Report{Rule: "go-test", BytesIn: 1})
}
