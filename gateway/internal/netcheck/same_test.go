package netcheck

import (
	"bytes"
	"os"
	"path/filepath"
	"testing"
)

// afterPackageClause returns the file from the line after "package netcheck".
func afterPackageClause(t *testing.T, path string) []byte {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	clause := []byte("\npackage netcheck\n")
	data = append([]byte("\n"), data...)
	i := bytes.Index(data, clause)
	if i < 0 {
		t.Fatalf("%s has no package clause", path)
	}
	return data[i+len(clause):]
}

// TestSameAsImageBuilder keeps this copy of the guard and its tests equal to
// the image builder's. The test runs from the package folder, so the other
// copy is three folders up.
func TestSameAsImageBuilder(t *testing.T) {
	other := filepath.Join("..", "..", "..", "imagebuilder", "internal", "netcheck")
	for _, name := range []string{"netcheck.go", "netcheck_test.go"} {
		mine := afterPackageClause(t, name)
		theirs := afterPackageClause(t, filepath.Join(other, name))
		if !bytes.Equal(mine, theirs) {
			t.Errorf("%s differs from %s; change both copies together", name, filepath.Join(other, name))
		}
	}
}
