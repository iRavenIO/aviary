package proto

import (
	"slices"
	"strings"
	"testing"
	"unicode/utf8"
)

// Root on request (next version plan, stage R): the kind root, the local
// line root-release and the optional grant of accessAnswer.

func TestRootAccessFrames(t *testing.T) {
	req := AccessRequest{ID: accessID, Kind: AccessKindRoot, Target: AccessTargetRoot, Reason: "apt-get install -y jq"}
	out, err := Marshal(req)
	if err != nil {
		t.Fatal(err)
	}
	if back, err := DecodeGuestControl(out); err != nil || back != req {
		t.Fatalf("decoded %#v, %v", back, err)
	}
	for _, grant := range []string{"", AccessGrantOnce, AccessGrantSession} {
		ans := AccessAnswer{ID: accessID, Allowed: true, Grant: grant}
		out, err := Marshal(ans)
		if err != nil {
			t.Fatal(err)
		}
		if back, err := DecodeHostControl(out); err != nil || back != ans {
			t.Fatalf("grant %q: decoded %#v, %v", grant, back, err)
		}
	}
	// A host before stage R sends no grant; the frame stays as it was.
	out, err = Marshal(AccessAnswer{ID: accessID, Allowed: true})
	if err != nil || string(out) != `{"allowed":true,"id":"`+accessID+`","type":"accessAnswer"}` {
		t.Fatalf("encoded %s, %v", out, err)
	}
}

// Negative: a root request with another target or a port, a release as a
// frame, and an unknown or ill-typed grant are refused.
func TestRootAccessRefusals(t *testing.T) {
	for _, s := range []string{
		`{"type":"accessRequest","id":"a","kind":"root","target":"admin","port":0,"reason":""}`,
		`{"type":"accessRequest","id":"a","kind":"root","target":"root","port":22,"reason":""}`,
		`{"type":"accessRequest","id":"a","kind":"root-release","target":"root","port":0,"reason":""}`,
	} {
		if _, err := DecodeGuestControl([]byte(s)); err == nil {
			t.Errorf("taken: %s", s)
		}
	}
	for _, s := range []string{
		`{"type":"accessAnswer","id":"a","allowed":true,"grant":"always"}`,
		`{"type":"accessAnswer","id":"a","allowed":true,"grant":"project"}`,
		`{"type":"accessAnswer","id":"a","allowed":true,"grant":""}`,
		`{"type":"accessAnswer","id":"a","allowed":true,"grant":1}`,
		`{"type":"accessAnswer","id":"a","allowed":true,"grant":"once","grant":"session"}`,
	} {
		if _, err := DecodeHostControl([]byte(s)); err == nil {
			t.Errorf("taken: %s", s)
		}
	}
	for _, s := range []string{
		`{"kind":"root","target":"admin"}`, `{"kind":"root","target":"root","port":1}`,
		`{"kind":"root-release","target":"x"}`, `{"kind":"root-release","target":"root","port":1}`,
	} {
		if _, err := DecodeAccessLine([]byte(s)); err == nil {
			t.Errorf("line taken: %s", s)
		}
	}
	for _, s := range []string{`{"kind":"root","target":"root","argv":["ls"]}`, `{"kind":"root-release","target":"root"}`} {
		if _, err := DecodeAccessLine([]byte(s)); err != nil {
			t.Errorf("line refused: %s: %v", s, err)
		}
	}
}

// Review S2: the command of a request for root is a list; argument borders
// survive the line.
func TestRootAccessLineArgv(t *testing.T) {
	a, err := DecodeAccessLine([]byte(`{"kind":"root","target":"root","argv":["sh","-c","a b","c"]}`))
	if err != nil || !slices.Equal(a.Argv, []string{"sh", "-c", "a b", "c"}) {
		t.Fatalf("argv %q, %v", a.Argv, err)
	}
	r, err := DecodeAccessLine([]byte(`{"kind":"root-release","target":"root","argv":["/usr/bin/id"]}`))
	if err != nil || !slices.Equal(r.Argv, []string{"/usr/bin/id"}) {
		t.Fatalf("release argv %q, %v", r.Argv, err)
	}
	many := `"x"` + strings.Repeat(`,"x"`, AccessArgvEntries)
	// Negative: root without a command, a command on another kind, a word
	// that is not a string, too many words.
	for _, s := range []string{
		`{"kind":"root","target":"root"}`,
		`{"kind":"root","target":"root","reason":"apt-get install jq"}`,
		`{"kind":"root","target":"root","argv":[]}`,
		`{"kind":"root","target":"root","argv":"ls"}`,
		`{"kind":"root","target":"root","argv":["ls",1]}`,
		`{"kind":"host","target":"example.com","argv":["ls"]}`,
		`{"kind":"root","target":"root","argv":[` + many + `]}`,
	} {
		if _, err := DecodeAccessLine([]byte(s)); err == nil {
			t.Errorf("line taken: %s", s)
		}
	}
}

// Review S2: format characters (bidi controls, zero-width characters) become
// visible escapes, and a cut text ends with the cut mark.
func TestCleanAccessReasonFormatAndCut(t *testing.T) {
	if got := CleanAccessReason("rm \u202Efdp.exe\u200Bx\u2066y\uFEFF"); got != `rm \u{202E}fdp.exe\u{200B}x\u{2066}y\u{FEFF}` {
		t.Fatalf("got %q", got)
	}
	whole := strings.Repeat("a", AccessReasonBytes)
	if got := CleanAccessReason(whole); got != whole {
		t.Fatal("a text at the bound was cut")
	}
	got := CleanAccessReason(whole + "b")
	if len(got) != AccessReasonBytes || !strings.HasSuffix(got, AccessReasonCutMark) || !utf8.ValidString(got) {
		t.Fatalf("%d bytes: %q", len(got), got[len(got)-10:])
	}
	// An escape is never split by the cut.
	esc := CleanAccessReason(strings.Repeat("a", AccessReasonBytes-len(AccessReasonCutMark)-3) + "\u202E" + strings.Repeat("a", 20))
	if strings.Contains(esc, `\u`) || !strings.HasSuffix(esc, AccessReasonCutMark) || len(esc) > AccessReasonBytes {
		t.Fatalf("split escape: %q", esc[len(esc)-20:])
	}
}

// Re-review R-S1: fullRoot is an optional member, sent only when true and
// only for root.
func TestRootAccessFullRootFlag(t *testing.T) {
	req := AccessRequest{ID: accessID, Kind: AccessKindRoot, Target: AccessTargetRoot, Reason: "/usr/bin/bash build.sh", FullRoot: true}
	out, err := Marshal(req)
	if err != nil || !strings.Contains(string(out), `"fullRoot":true`) {
		t.Fatalf("encoded %s, %v", out, err)
	}
	if back, err := DecodeGuestControl(out); err != nil || back != req {
		t.Fatalf("decoded %#v, %v", back, err)
	}
	req.FullRoot = false
	if out, err = Marshal(req); err != nil || strings.Contains(string(out), "fullRoot") {
		t.Fatalf("encoded %s, %v", out, err)
	}
	// Negative: the flag on another kind, or not a boolean, is refused.
	if _, err := Marshal(AccessRequest{ID: accessID, Kind: "host", Target: "example.com", FullRoot: true}); err == nil {
		t.Fatal("fullRoot on a host request was sent")
	}
	for _, bad := range []string{
		`{"type":"accessRequest","id":"a","kind":"host","target":"example.com","port":0,"reason":"","fullRoot":true}`,
		`{"type":"accessRequest","id":"a","kind":"root","target":"root","port":0,"reason":"","fullRoot":"yes"}`,
	} {
		if _, err := DecodeGuestControl([]byte(bad)); err == nil {
			t.Errorf("accepted %s", bad)
		}
	}
}
