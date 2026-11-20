package manifest

import (
	"context"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

type fakeRunner struct {
	out  string
	err  error
	args []string
}

func (f *fakeRunner) Run(_ context.Context, name string, args ...string) ([]byte, error) {
	f.args = append([]string{name}, args...)
	return []byte(f.out), f.err
}

func TestParsePackages(t *testing.T) {
	got, err := ParsePackages("zlib1g\t1:1.3\tarm64\nbash\t5.2\tarm64\n\n")
	if err != nil {
		t.Fatal(err)
	}
	want := []Package{{"bash", "5.2", "arm64"}, {"zlib1g", "1:1.3", "arm64"}}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
}

func TestParsePackagesRejectsBadLine(t *testing.T) {
	if _, err := ParsePackages("bash 5.2\n"); err == nil {
		t.Fatal("want an error for a line without tabs")
	}
}

func TestPackagesUsesDpkgQuery(t *testing.T) {
	r := &fakeRunner{out: "bash\t5.2\tarm64\n"}
	c := &Collector{Root: t.TempDir(), Runner: r}
	pkgs, err := c.Packages(context.Background())
	if err != nil || len(pkgs) != 1 {
		t.Fatalf("pkgs %v err %v", pkgs, err)
	}
	if r.args[0] != "dpkg-query" || !strings.Contains(strings.Join(r.args, " "), "${Package}") {
		t.Fatalf("unexpected command %v", r.args)
	}
}

func TestPackagesError(t *testing.T) {
	c := &Collector{Root: t.TempDir(), Runner: &fakeRunner{err: errors.New("boom")}}
	if _, err := c.Packages(context.Background()); err == nil {
		t.Fatal("want an error")
	}
}

func write(t *testing.T, path string, mode fs.FileMode) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(path, mode); err != nil {
		t.Fatal(err)
	}
}

func TestSetuidFiles(t *testing.T) {
	root := t.TempDir()
	write(t, filepath.Join(root, "usr/bin/su"), 0o755|fs.ModeSetuid)
	write(t, filepath.Join(root, "usr/bin/wall"), 0o755|fs.ModeSetgid)
	write(t, filepath.Join(root, "usr/bin/both"), 0o755|fs.ModeSetuid|fs.ModeSetgid)
	write(t, filepath.Join(root, "usr/bin/ls"), 0o755)
	if err := os.Symlink("su", filepath.Join(root, "usr/bin/link")); err != nil {
		t.Fatal(err)
	}
	c := &Collector{Root: root, Runner: &fakeRunner{}}
	got, err := c.SetuidFiles(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	want := []SpecialFile{
		{"/usr/bin/both", "6755", true, true},
		{"/usr/bin/su", "4755", true, false},
		{"/usr/bin/wall", "2755", false, true},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %+v, want %+v", got, want)
	}
}

func TestSetuidFilesDoesNotCrossMounts(t *testing.T) {
	root := t.TempDir()
	write(t, filepath.Join(root, "usr/bin/su"), 0o755|fs.ModeSetuid)
	write(t, filepath.Join(root, "mnt/data/evil"), 0o755|fs.ModeSetuid)
	c := &Collector{
		Root:   root,
		Runner: &fakeRunner{},
		// Pretend that "mnt" is another mount.
		SameDevice: func(_, other fs.FileInfo) bool { return other.Name() != "mnt" },
	}
	got, err := c.SetuidFiles(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 1 || got[0].Path != "/usr/bin/su" {
		t.Fatalf("got %+v", got)
	}
}

func TestSameDeviceOnOneFolder(t *testing.T) {
	d := t.TempDir()
	a, _ := os.Lstat(d)
	if !sameDevice(a, a) {
		t.Fatal("a folder is on its own device")
	}
}

func TestCollect(t *testing.T) {
	root := t.TempDir()
	write(t, filepath.Join(root, "bin/su"), 0o755|fs.ModeSetuid)
	c := &Collector{Root: root, Runner: &fakeRunner{out: "a\t1\tall\n"}}
	m, err := c.Collect(context.Background())
	if err != nil || len(m.Packages) != 1 || len(m.Setuid) != 1 {
		t.Fatalf("%+v %v", m, err)
	}
}
