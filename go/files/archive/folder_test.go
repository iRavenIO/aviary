package archive

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"errors"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"testing"
)

// folder makes a folder out of names: a value with "-> " is a link, a name with a slash at its end a folder.
func folder(t *testing.T, all map[string]string) string {
	t.Helper()
	dir := t.TempDir()
	for name, text := range all {
		at := filepath.Join(dir, name)
		if err := os.MkdirAll(filepath.Dir(at), 0o700); err != nil {
			t.Fatal(err)
		}
		var err error
		switch {
		case name[len(name)-1] == '/':
			err = os.MkdirAll(at, 0o700)
		case len(text) > 3 && text[:3] == "-> ":
			err = os.Symlink(text[3:], at)
		default:
			err = os.WriteFile(at, []byte(text), 0o600)
		}
		if err != nil {
			t.Fatal(err)
		}
	}
	return dir
}

func there(t *testing.T, dir string) map[string]string {
	t.Helper()
	all := map[string]string{}
	err := filepath.WalkDir(dir, func(at string, d fs.DirEntry, err error) error {
		if err != nil || at == dir {
			return err
		}
		name := at[len(dir)+1:]
		switch {
		case d.IsDir():
			all[name+"/"] = ""
		case d.Type() == fs.ModeSymlink:
			to, err := os.Readlink(at)
			all[name] = "-> " + to
			return err
		default:
			b, err := os.ReadFile(at)
			all[name] = string(b)
			return err
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return all
}

func root(t *testing.T, dir string) *os.Root {
	t.Helper()
	r, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = r.Close() })
	return r
}

func TestAFolderIsPacked(t *testing.T) {
	t.Parallel()
	from := folder(t, map[string]string{"a": "one", "b/c": "two", "b/in": "-> ../a", "out": "-> ../../etc", "empty/": ""})
	if err := os.Chmod(filepath.Join(from, "a"), 0o700); err != nil {
		t.Fatal(err)
	}
	var b bytes.Buffer
	left, err := PackFolder(t.Context(), root(t, from), &b, DefaultMost())
	if err != nil || len(left) != 1 || left["out"] == "" {
		t.Fatal(left, err)
	}
	s, err := NewSpool(t.TempDir(), 1<<20)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = s.Close() }()
	tree, err := Unpack(t.Context(), &b, s, DefaultMost())
	if err != nil || len(tree.Entries) != 5 {
		t.Fatal(tree, err)
	}
	for _, e := range tree.Entries {
		if e.Executable != (e.Path == "a") {
			t.Error(e)
		}
	}
	small := DefaultMost()
	small.Bytes = 5
	if _, err := PackFolder(t.Context(), root(t, from), &b, small); !errors.Is(err, ErrTooLarge) {
		t.Error(err)
	}
	over, stop := context.WithCancel(t.Context())
	stop()
	if _, err := PackFolder(over, root(t, from), &b, DefaultMost()); !errors.Is(err, context.Canceled) {
		t.Error(err)
	}
}

// changes makes an archive of its entries in their order.
func changes(t *testing.T, all ...tar.Header) *bytes.Buffer {
	t.Helper()
	var b bytes.Buffer
	z := gzip.NewWriter(&b)
	w := tar.NewWriter(z)
	for _, h := range all {
		text := h.Uname // where the text stands in this test
		h.Uname, h.Size, h.Mode = "", int64(len(text)), 0o600
		if h.Typeflag == 0 {
			h.Typeflag = tar.TypeReg
		}
		if err := w.WriteHeader(&h); err != nil {
			t.Fatal(err)
		}
		if _, err := w.Write([]byte(text)); err != nil {
			t.Fatal(err)
		}
	}
	if err := errors.Join(w.Close(), z.Close()); err != nil {
		t.Fatal(err)
	}
	return &b
}

func TestTheChangesOfARunAreTaken(t *testing.T) {
	t.Parallel()
	to := folder(t, map[string]string{"a": "one", "b/c": "two", "gone/x": "x", "gone/y": "y", "link": "-> b", "stays": "s", "was": "file"})
	in := changes(t,
		tar.Header{Name: "deleted.json", Uname: `["gone","gone/x","gone/y","never/was","link/c"]`},
		tar.Header{Name: "files/a", Uname: "new"},
		tar.Header{Name: "files/link/c", Uname: "in a folder now"}, // link was a link, and is not followed
		tar.Header{Name: "files/was/", Typeflag: tar.TypeDir},
		tar.Header{Name: "files/to", Typeflag: tar.TypeSymlink, Linkname: "b/c"},
	)
	if err := TakeChanges(t.Context(), in, t.TempDir(), root(t, to), DefaultMost()); err != nil {
		t.Fatal(err)
	}
	want := map[string]string{"a": "new", "b/": "", "b/c": "two", "link/": "", "link/c": "in a folder now", "stays": "s", "was/": "", "to": "-> b/c"}
	if got := there(t, to); !maps.Equal(got, want) {
		t.Errorf("%v", got)
	}
}

func TestHostileChangesAreRefused(t *testing.T) {
	t.Parallel()
	none := tar.Header{Name: "deleted.json", Uname: "[]"}
	for name, all := range map[string][]tar.Header{
		"no list":              {{Name: "files/a"}},
		"a list of other form": {{Name: "deleted.json", Uname: "{}"}},
		"a deletion outside":   {{Name: "deleted.json", Uname: `["../a"]`}},
		"all deleted":          {{Name: "deleted.json", Uname: `["."]`}},
		"a file beside":        {none, {Name: "other"}},
		"files as a file":      {none, {Name: "files"}},
		"a path outside":       {none, {Name: "files/../../a"}},
		"a link out":           {none, {Name: "files/a", Typeflag: tar.TypeSymlink, Linkname: "../x"}},
	} {
		to := folder(t, map[string]string{"stays": "s"})
		if err := TakeChanges(t.Context(), changes(t, all...), t.TempDir(), root(t, to), DefaultMost()); !errors.Is(err, ErrArchive) {
			t.Errorf("%s: %v", name, err)
		}
		if got := there(t, to); got["stays"] != "s" {
			t.Errorf("%s: %v", name, got)
		}
	}
}
