package proto

import (
	"fmt"
	"reflect"
	"strings"
	"testing"
)

// Desktop SSH plan 9.4: directRoots entries may carry "writable".

func TestDirectRootsWritableRoundTrip(t *testing.T) {
	run := rootsRun("/Users/dev/a", "/Users/dev/b")
	run.DirectRoots[0].Writable = []string{"/Users/dev/a/proj", "/Users/dev/a"}
	out, err := Marshal(run)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(out), `"writable":["/Users/dev/a/proj","/Users/dev/a"]`) {
		t.Fatalf("wire form: %s", out)
	}
	back, err := DecodeHostControl(out)
	if err != nil || !reflect.DeepEqual(back, HostControl(run)) {
		t.Fatalf("round trip: %#v, %v", back, err)
	}
	// With none, the key is not on the wire.
	plain, _ := Marshal(rootsRun("/Users/dev/a"))
	if strings.Contains(string(plain), "writable") {
		t.Fatalf("writable on the wire without a list: %s", plain)
	}
}

// Negative: every rule of writable is refused by Validate and by Marshal.
func TestDirectRootsWritableRefusals(t *testing.T) {
	with := func(w ...string) ConfigureRun {
		m := rootsRun("/Users/dev/a", "/Users/dev/b")
		m.DirectRoots[0].Writable = w
		return m
	}
	many := []string{}
	for i := range MaxWritablePerRoot + 1 {
		many = append(many, fmt.Sprintf("/Users/dev/a/f%02d", i))
	}
	cases := map[string]ConfigureRun{
		"outside the root":  with("/Users/dev/c"),
		"in a sibling root": with("/Users/dev/b/x"),
		"beside the root":   with("/Users/dev/ab"),
		"relative":          with("proj"),
		"dot dot":           with("/Users/dev/a/../b"),
		"trailing slash":    with("/Users/dev/a/proj/"),
		"NUL":               with("/Users/dev/a/p\x00"),
		"65 folders":        with(many...),
	}
	for name, m := range cases {
		refusedMessage(t, m, name)
	}
	ok := with(many[:MaxWritablePerRoot]...)
	if err := ok.Validate(); err != nil {
		t.Fatalf("%d folders: %v", MaxWritablePerRoot, err)
	}
	// Present but empty, and a wrong kind, are refused when decoded.
	out, _ := Marshal(with("/Users/dev/a/p"))
	for name, text := range map[string]string{
		"empty":  strings.Replace(string(out), `"writable":["/Users/dev/a/p"]`, `"writable":[]`, 1),
		"string": strings.Replace(string(out), `"writable":["/Users/dev/a/p"]`, `"writable":"/Users/dev/a/p"`, 1),
		"number": strings.Replace(string(out), `"writable":["/Users/dev/a/p"]`, `"writable":[1]`, 1),
	} {
		if _, err := DecodeHostControl([]byte(text)); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

// The path request of a Desktop folder names an absolute guest path; a
// relative one is as before, and an unclean absolute one is refused.
func TestAccessPathAbsoluteTarget(t *testing.T) {
	good := AccessRequest{ID: "a", Kind: AccessKindPath, Target: "/Users/dev/a/proj", Reason: "Claude Desktop wants to change files in /Users/dev/a/proj"}
	if err := good.Validate(); err != nil {
		t.Fatal(err)
	}
	for _, target := range []string{"/", "/Users/../etc", "/Users//x", "/Users/x/", "/Users/x\n"} {
		if err := (AccessRequest{ID: "a", Kind: AccessKindPath, Target: target}).Validate(); err == nil {
			t.Errorf("%q accepted", target)
		}
	}
}
