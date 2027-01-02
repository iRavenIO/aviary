package exclude

import (
	"errors"
	"io"
	"os"
	"strings"
	"testing"
)

func TestNames(t *testing.T) {
	x, err := New([]string{"node_modules", "/build/out", "**/*.tmp", "./notes/"})
	if err != nil {
		t.Fatal(err)
	}
	for name, is := range map[string]bool{
		".env": true, "a/.ENV.local": true, ".env.example": false, "a/b.pem": true, "id_rsa.pub": true, "src/main.go": false,
		"a/node_modules": true, "a/node_modules/b/c.js": true, "build/out/x": true, "a/build/out": false, "x.tmp": true, "a/x.tmp": true,
		"notes/a": true, ".npmrc": false,
	} {
		if got := x.Name(name) != ""; got != is {
			t.Errorf("%s: %v", name, got)
		}
	}
	if !MayHoldToken("a/.NPMRC") || MayHoldToken("npmrc") {
		t.Error("the files with a token are others")
	}
	if _, err := New([]string{"[a"}); !errors.Is(err, ErrPattern) {
		t.Error(err)
	}
}

func TestATokenFileThatCannotBeReadCounts(t *testing.T) {
	x, err := New(nil)
	if err != nil {
		t.Fatal(err)
	}
	if x.Reason("a/.npmrc", func() (io.ReadCloser, error) { return nil, os.ErrPermission }) == "" {
		t.Error("it does not count")
	}
	big := strings.NewReader(strings.Repeat("a", 1<<20+1))
	if x.Reason(".pypirc", func() (io.ReadCloser, error) { return io.NopCloser(big), nil }) == "" {
		t.Error("a large one does not count")
	}
}
