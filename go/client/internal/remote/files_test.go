package remote

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestAProjectIsPackedAndItsChangesAreTaken(t *testing.T) {
	t.Parallel()
	d, dir := start(t), t.TempDir()
	if err := errors.Join(os.WriteFile(filepath.Join(dir, "a"), []byte("one"), 0o600), os.Symlink("/etc", filepath.Join(dir, "out"))); err != nil {
		t.Fatal(err)
	}
	var made packed
	d.answer("pack", m{"dir": dir, "file": "files.tar.gz"}, &made)
	if made.Bytes == 0 || made.Digest == "" || made.Left["out"] == "" {
		t.Errorf("%+v", made)
	}
	d.refused("pack", m{"dir": dir, "file": "files.tar.gz"}, "failed") // it is there
	d.refused("pack", m{"dir": dir, "file": "../a"}, "failed")
	// It is an archive, and not one of changes.
	d.refused("take-changes", m{"dir": dir, "file": "files.tar.gz"}, "failed")
	d.refused("take-changes", m{"dir": dir, "file": "none.tar.gz"}, "failed")
}
