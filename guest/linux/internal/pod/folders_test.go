package pod

import (
	"os"
	"path/filepath"
	"testing"
)

// The cluster gives a folder in which everybody may write. Before the first program nobody but root may.
func TestTheFoldersOfRootAreClosed(t *testing.T) {
	root, outside := t.TempDir(), t.TempDir()
	open := []string{"run", "etc/claude-code", "etc/ssl/certs"}
	for _, f := range open {
		if err := os.MkdirAll(filepath.Join(root, f), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(filepath.Join(root, f), 0o777); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Chmod(outside, 0o777); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(root, "etc", "elsewhere")); err != nil {
		t.Fatal(err)
	}
	if err := closeFolders(root); err != nil {
		t.Fatal(err)
	}
	mode := func(path string) os.FileMode {
		info, err := os.Stat(path)
		if err != nil {
			t.Fatal(err)
		}
		return info.Mode().Perm()
	}
	for _, f := range open {
		if m := mode(filepath.Join(root, f)); m != 0o755 {
			t.Errorf("%s has the mode %o", f, m)
		}
	}
	if m := mode(outside); m != 0o777 {
		t.Errorf("a link was followed: %o", m)
	}
}
