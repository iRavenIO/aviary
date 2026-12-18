package proto

import (
	"fmt"
	"reflect"
	"strings"
	"testing"
)

// Guest protocol 12, directRoots (desktop SSH plan, D5b): the rules are those
// of DirectRootMount in ControlMessage.swift.

func rootsRun(roots ...string) ConfigureRun {
	return runWith(func(r *ConfigureRun) {
		r.FilesystemMode = FilesystemModeDirect
		r.VMLocalFolders = []string{}
		for i, p := range roots {
			r.DirectRoots = append(r.DirectRoots, DirectRoot{Subpath: DirectRootSubpath(i), MountPath: p})
		}
		r.MountPath = roots[0]
		r.WorkingFolder = roots[0]
	})
}

func TestDirectRootsRoundTrip(t *testing.T) {
	run := rootsRun("/Users/dev/a", "/Users/dev/b/c")
	out, err := Marshal(run)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(out), `"directRoots":[{"mountPath":"/Users/dev/a","subpath":"root0"}`) {
		t.Fatalf("wire form: %s", out)
	}
	back, err := DecodeHostControl(out)
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(back, HostControl(run)) {
		t.Fatalf("%#v decodes back as %#v", run, back)
	}
	// With none, the key is not on the wire.
	if out, err := Marshal(directRun(nil)); err != nil || strings.Contains(string(out), "directRoots") {
		t.Fatalf("no roots: %s, %v", out, err)
	}
}

// Negative: every rule of directRoots is refused by Validate and by Marshal.
func TestDirectRootsRefusals(t *testing.T) {
	many := []string{}
	for i := range MaxDirectRoots + 1 {
		many = append(many, fmt.Sprintf("/Users/dev/r%02d", i))
	}
	badSubpath := rootsRun("/Users/dev/a", "/Users/dev/b")
	badSubpath.DirectRoots[1].Subpath = "root2"
	notFirst := rootsRun("/Users/dev/a", "/Users/dev/b")
	notFirst.MountPath = "/Users/dev/b"
	notFirst.WorkingFolder = "/Users/dev/b"
	workingOutside := rootsRun("/Users/dev/a", "/Users/dev/b")
	workingOutside.WorkingFolder = "/Users/dev/ab"
	isolated := rootsRun("/Users/dev/a")
	isolated.FilesystemMode = FilesystemModeIsolated
	withVolumes := rootsRun("/Users/dev/a")
	withVolumes.Volumes = []Volume{{Subpath: VolumeSubpath(0), MountPath: "/Users/dev/v"}}
	cases := map[string]ConfigureRun{
		"33 roots":          rootsRun(many...),
		"wrong sub-folder":  badSubpath,
		"not below /Users/": rootsRun("/etc/x"),
		"/Users/ itself":    rootsRun("/Users/"),
		"/Users":            rootsRun("/Users"),
		"relative":          rootsRun("Users/dev/a"),
		"trailing slash":    rootsRun("/Users/dev/a/"),
		"dot dot":           rootsRun("/Users/dev/../../etc"),
		"nested roots":      rootsRun("/Users/dev/a", "/Users/dev/a/b"),
		"equal roots":       rootsRun("/Users/dev/a", "/Users/dev/a"),
		"first is not path": notFirst,
		"working outside":   workingOutside,
		"not direct":        isolated,
		"with volumes":      withVolumes,
		"NUL":               rootsRun("/Users/dev/a\x00b"),
		"too long":          rootsRun("/Users/" + strings.Repeat("q", PathBytes)),
	}
	for name, m := range cases {
		refusedMessage(t, m, name)
	}
	// The limits are accepted, the working folder may be in a later root.
	ok := rootsRun(many[:MaxDirectRoots]...)
	if err := ok.Validate(); err != nil {
		t.Fatalf("%d roots: %v", MaxDirectRoots, err)
	}
	later := rootsRun("/Users/dev/a", "/Users/dev/b")
	later.WorkingFolder = "/Users/dev/b/src"
	if err := later.Validate(); err != nil {
		t.Fatalf("working folder in the second root: %v", err)
	}
}

func TestDirectRootsPresentButEmpty(t *testing.T) {
	out, err := Marshal(rootsRun("/Users/dev/a"))
	if err != nil {
		t.Fatal(err)
	}
	empty := strings.Replace(string(out), `"directRoots":[{"mountPath":"/Users/dev/a","subpath":"root0"}]`, `"directRoots":[]`, 1)
	if empty == string(out) {
		t.Fatalf("test setup: %s", out)
	}
	if _, err := DecodeHostControl([]byte(empty)); err == nil {
		t.Fatal("an empty directRoots was accepted")
	}
}
