package patch

import (
	"context"
	"errors"
	"fmt"
	"hash"
	"hash/crc32"
	"os"
	"os/exec"
	"slices"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/go/link"
)

func write(t testing.TB, path, content string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
}

// Each kind of change in one patch, which git applies. The tests of the guest's podfiles do the same with many trees.
func TestGitTakesThePatch(t *testing.T) {
	dir := t.TempDir()
	write(t, dir+"/was", "one\ntwo\n")
	write(t, dir+"/now", "one\n2\n")
	write(t, dir+"/data", "\x00\x01")
	file := func(path string) link.Entry { return link.Entry{Path: path, Kind: link.FileEntry} }
	changes := []Change{
		{Was: file("a text"), Now: file("a text"), WasFile: dir + "/was", NowFile: dir + "/now"},
		{Was: file("gone"), WasFile: dir + "/was"},
		{Now: file("new/data"), NowFile: dir + "/data"},
		{Now: link.Entry{Path: "link", Kind: link.LinkEntry, Target: "a text"}},
	}
	tree := t.TempDir()
	write(t, tree+"/a text", "one\ntwo\n")
	write(t, tree+"/gone", "one\ntwo\n")
	size, err := Write(context.Background(), dir+"/p", changes, 1<<20, Hash(false))
	if b, _ := os.ReadFile(dir + "/p"); err != nil || size != int64(len(b)) {
		t.Fatalf("%d bytes for %d, %v", size, len(b), err)
	}
	cmd := exec.Command("git", "apply", dir+"/p")
	cmd.Dir = tree
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("git does not take it: %s", out)
	}
	for name, want := range map[string]string{"a text": "one\n2\n", "new/data": "\x00\x01", "link": "one\n2\n"} {
		if got, err := os.ReadFile(tree + "/" + name); err != nil || string(got) != want {
			t.Errorf("%s: %q, %v", name, got, err)
		}
	}
	if _, err := os.Lstat(tree + "/gone"); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("gone: %v", err)
	}
	if _, err := Write(context.Background(), dir+"/small", changes, 100, Hash(false)); !errors.Is(err, link.ErrTooLarge) {
		t.Errorf("more than the limit: %v", err)
	}
}

func TestAnEditThatIsTooLong(t *testing.T) {
	var a, b []string
	for i := range 3000 {
		a, b = append(a, fmt.Sprintf("a%d\n", i)), append(b, fmt.Sprintf("b%d\n", i))
	}
	a, b = append([]string{"x\n"}, append(a, "y\n")...), append([]string{"x\n"}, append(b, "y\n")...)
	if got := compare(context.Background(), a, b); !slices.Equal(got, []edit{{1, 3001, 1, 3001}}) {
		t.Errorf("%v", got)
	}
}

func TestNobodyWaitsForTheComparison(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	x, y := []string{"a", "b", "c", "d"}, []string{"a", "x", "c", "d", "y"}
	if got := compare(ctx, x, y); len(got) != 1 {
		t.Errorf("it went on comparing: %v", got)
	}
}

// A program can make two files that have one name in git's hash. Here every file has the same name.
func TestAChangeBehindOneName(t *testing.T) {
	dir := t.TempDir()
	write(t, dir+"/a", "one\n")
	write(t, dir+"/b", "two\n")
	e := link.Entry{Path: "x", Kind: link.FileEntry, Size: 4}
	_, err := Write(context.Background(), dir+"/p", []Change{{e, e, dir + "/a", dir + "/b"}}, 1<<20,
		func() hash.Hash { return blind{crc32.NewIEEE()} })
	if b, _ := os.ReadFile(dir + "/p"); err != nil || !strings.Contains(string(b), "-one\n+two\n") {
		t.Errorf("%q, %v", b, err)
	}
}

type blind struct{ hash.Hash }

func (blind) Sum([]byte) []byte { return make([]byte, 20) }
