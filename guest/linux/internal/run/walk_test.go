//go:build unix

package run

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestOpenFolderBeneathNeverFollowsALink(t *testing.T) {
	outside := t.TempDir()
	root := t.TempDir()
	mk := func(p string) {
		if err := os.MkdirAll(filepath.Join(root, p), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	link := func(target, name string) {
		if err := os.Symlink(target, filepath.Join(root, name)); err != nil {
			t.Fatal(err)
		}
	}
	mk("real/node_modules")
	link(outside, "linked")
	link(outside, "node_modules")
	mk("sub")
	link(outside, "sub/dep")
	if err := os.WriteFile(filepath.Join(root, "target"), nil, 0o644); err != nil {
		t.Fatal(err)
	}

	for _, tc := range []struct {
		rel    string
		create bool
		ok     bool
	}{
		{"real/node_modules", false, true},
		{"node_modules", true, false},         // a link in the create place
		{"node_modules", false, false},        // a link
		{"linked/node_modules", false, false}, // a link in a parent
		{"sub/dep", true, false},              // a link, create is for the last component
		{"target", true, false},               // a file
		{"target/x", false, false},            // below a file
		{"absent", false, false},
		{"fresh", true, true}, // made
	} {
		f, err := openFolderBeneath(root, tc.rel, tc.create)
		if tc.ok {
			if err != nil {
				t.Errorf("%s: %v", tc.rel, err)
				continue
			}
			_ = f.Close()
			continue
		}
		if !errors.Is(err, ErrSkipTarget) {
			t.Errorf("%s: error %v, want ErrSkipTarget", tc.rel, err)
			if err == nil {
				_ = f.Close()
			}
		}
	}
	// Nothing was made or changed outside the root.
	if es, _ := os.ReadDir(outside); len(es) != 0 {
		t.Fatalf("the outside folder was changed: %v", es)
	}
	if st, err := os.Stat(filepath.Join(root, "fresh")); err != nil || !st.IsDir() {
		t.Fatal("the create case did not make the folder")
	}
}

func TestOpenFolderBeneathRefusesUncleanPaths(t *testing.T) {
	for _, rel := range []string{"", "..", "a/../b", "/a", "a//b", "./a"} {
		if _, err := openFolderBeneath(t.TempDir(), rel, false); err == nil {
			t.Errorf("%q accepted", rel)
		}
	}
}
