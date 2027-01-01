package archive

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/go/link"
)

type item struct {
	tar.Header
	content string
}

func file(name, content string) item {
	return item{tar.Header{Name: name, Typeflag: tar.TypeReg, Mode: 0o644, Size: int64(len(content))}, content}
}

func other(kind byte, name, target string) item {
	return item{tar.Header{Name: name, Typeflag: kind, Mode: 0o755, Linkname: target}, ""}
}

func pack(t testing.TB, all ...item) []byte {
	t.Helper()
	var b bytes.Buffer
	z := gzip.NewWriter(&b)
	w := tar.NewWriter(z)
	for _, i := range all {
		if err := w.WriteHeader(&i.Header); err != nil {
			t.Fatal(err)
		}
		if _, err := io.WriteString(w, i.content); err != nil {
			t.Fatal(err)
		}
	}
	if err := errors.Join(w.Close(), z.Close()); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func small() Most { return Most{Bytes: 1000, Entries: 20, Names: 20_000} }

// unpack gives the list in one line, and the folder of the spool must be empty before and after.
func unpack(t *testing.T, b []byte, most Most) (*link.Tree, *Spool, error) {
	t.Helper()
	dir := t.TempDir()
	s, err := NewSpool(dir, most.Bytes)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = s.Close() })
	tree, err := Unpack(context.Background(), bytes.NewReader(b), s, most)
	if left, _ := os.ReadDir(dir); len(left) != 0 {
		t.Errorf("the spool has a name: %v", left)
	}
	return tree, s, err
}

func TestUnpack(t *testing.T) {
	run := file("./bin/run", "#!/bin/sh\n")
	run.Mode = 0o755
	tree, s, err := unpack(t, pack(t,
		item{tar.Header{Typeflag: tar.TypeXGlobalHeader, Name: "pax_global_header", PAXRecords: map[string]string{"comment": "x"}}, ""},
		other(tar.TypeDir, "./", ""), run, other(tar.TypeDir, "bin/", ""), other(tar.TypeDir, "bin", ""),
		other(tar.TypeDir, "deep/er/", ""), other(tar.TypeDir, "deep/", ""),
		file("a", "one"), file("empty", ""), other(tar.TypeSymlink, "bin/l", "../a"),
	), small())
	if err != nil {
		t.Fatal(err)
	}
	var got []string
	for _, e := range tree.Entries {
		content := ""
		if e.Kind == link.FileEntry {
			r, err := s.Open(e.Path)
			if err != nil {
				t.Fatal(err)
			}
			b, _ := io.ReadAll(r)
			content = string(b)
		}
		got = append(got, strings.TrimSpace(fmt.Sprintf("%s %s %v %s%s", e.Kind, e.Path, e.Executable, e.Target, content)))
	}
	want := "folder bin false|folder deep false|folder deep/er false|file bin/run true #!/bin/sh|file a false one|file empty false|link bin/l false ../a"
	if strings.Join(got, "|") != want {
		t.Errorf("got  %s\nwant %s", strings.Join(got, "|"), want)
	}
}

func TestAHostileArchive(t *testing.T) {
	good := pack(t, file("a", strings.Repeat("x", 500)))
	wrong := bytes.Clone(good)
	wrong[len(wrong)-6] ^= 1 // the check sum
	for name, b := range map[string][]byte{
		"an absolute name":          pack(t, file("/etc/passwd", "x")),
		"a name that climbs":        pack(t, file("a/../../b", "x")),
		"only ..":                   pack(t, other(tar.TypeDir, "../", "")),
		"a part that is empty":      pack(t, file("a//b", "x")),
		"a dot in the middle":       pack(t, file("a/./b", "x")),
		"not UTF-8":                 pack(t, file("a\xff", "x")),
		"a long part":               pack(t, file(strings.Repeat("a", 256), "x")),
		"a long name":               pack(t, file(strings.Repeat("abcdefg/", 600)+"a", "x")),
		"too deep":                  pack(t, file(strings.Repeat("a/", 128)+"a", "x")),
		"a link to the root":        pack(t, other(tar.TypeSymlink, "l", "/etc")),
		"a link that leads out":     pack(t, other(tar.TypeSymlink, "d/l", "../../x")),
		"a link that comes back":    pack(t, other(tar.TypeSymlink, "l", "a/../../x")),
		"a link without a target":   pack(t, other(tar.TypeSymlink, "l", "")),
		"a file through a link":     pack(t, other(tar.TypeSymlink, "l", "d"), file("l/x", "x")),
		"a file below a file":       pack(t, file("a", "x"), file("a/b", "x")),
		"a hard link":               pack(t, file("a", "x"), other(tar.TypeLink, "b", "a")),
		"a device":                  pack(t, other(tar.TypeBlock, "sda", "")),
		"a terminal":                pack(t, other(tar.TypeChar, "tty", "")),
		"a pipe":                    pack(t, other(tar.TypeFifo, "p", "")),
		"a path twice":              pack(t, file("a", "x"), file("a", "y")),
		"a file and a folder":       pack(t, file("a", "x"), other(tar.TypeDir, "a", "")),
		"two cases":                 pack(t, file("Makefile", "x"), file("makefile", "x")),
		"two cases of a folder":     pack(t, file("Src/a", "x"), file("src/b", "x")),
		"no gzip":                   []byte("hello"),
		"nothing":                   nil,
		"cut":                       good[:len(good)/2],
		"cut before the check sum":  good[:len(good)-8],
		"a wrong check sum":         wrong,
		"something behind the gzip": append(bytes.Clone(good), "more"...),
	} {
		if tree, _, err := unpack(t, b, Most{Bytes: 1000, Entries: 20, Names: 20_000}); !errors.Is(err, ErrArchive) || tree != nil {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func TestWhyAnArchiveIsRefused(t *testing.T) {
	for name, c := range map[string]struct {
		b    []byte
		want error
	}{
		"a path out":     {pack(t, file("../a", "x")), ErrPath},
		"a link out":     {pack(t, other(tar.TypeSymlink, "l", "/etc")), ErrLink},
		"a hard link":    {pack(t, file("a", "x"), other(tar.TypeLink, "b", "a")), ErrHardLink},
		"a device":       {pack(t, other(tar.TypeBlock, "sda", "")), ErrKind},
		"a path twice":   {pack(t, file("a", "x"), file("a", "y")), ErrTwice},
		"two cases":      {pack(t, file("A", "x"), file("a", "x")), ErrCase},
		"no gzip":        {[]byte("hello"), ErrUnread},
		"too many bytes": {pack(t, file("a", strings.Repeat("x", 1001))), ErrTooLarge},
	} {
		if _, _, err := unpack(t, c.b, small()); !errors.Is(err, c.want) || errors.Is(err, ErrArchive) == errors.Is(err, ErrTooLarge) {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func TestATarWithoutGzip(t *testing.T) {
	r, err := gzip.NewReader(bytes.NewReader(pack(t, file("a", "one"), other(tar.TypeDir, "d/", ""), file("d/b", strings.Repeat("\x00", 512)))))
	if err != nil {
		t.Fatal(err)
	}
	plain, err := io.ReadAll(r)
	if err != nil {
		t.Fatal(err)
	}
	open := func(b []byte) (*link.Tree, error) {
		s, err := NewSpool(t.TempDir(), 1000)
		if err != nil {
			t.Fatal(err)
		}
		defer func() { _ = s.Close() }()
		return UnpackTar(context.Background(), bytes.NewReader(b), s, small())
	}
	if tree, err := open(plain); err != nil || len(tree.Entries) != 3 {
		t.Errorf("%v, %v", tree, err)
	}
	// Cut anywhere, also between two entries or inside the mark at the end.
	for n := range len(plain) {
		if tree, err := open(plain[:n]); !errors.Is(err, ErrUnreadTar) || tree != nil {
			t.Fatalf("cut after %d of %d bytes: %v", n, len(plain), err)
		}
	}
	if _, err := open([]byte(strings.Repeat("hello", 1000))); !errors.Is(err, ErrUnreadTar) {
		t.Errorf("no tar: %v", err)
	}
}

func TestTheLimitsOfAnArchive(t *testing.T) {
	var many []item
	for i := range 21 {
		many = append(many, file(fmt.Sprint(i), ""))
	}
	var folders []item
	for range 21 {
		folders = append(folders, other(tar.TypeDir, "same", ""))
	}
	var long []item
	for i := range 6 {
		long = append(long, file(fmt.Sprint(i)+"/"+strings.Repeat(strings.Repeat("n", 250)+"/", 15)+"a", ""))
	}
	// 10 MB of nothing behind the last file, in a few bytes.
	var bomb bytes.Buffer
	z := gzip.NewWriter(&bomb)
	w := tar.NewWriter(z)
	_ = w.WriteHeader(&tar.Header{Name: "a", Typeflag: tar.TypeReg})
	_ = w.Close()
	_, _ = z.Write(make([]byte, 10<<20))
	_ = z.Close()
	for name, b := range map[string][]byte{
		"one large file":       pack(t, file("a", strings.Repeat("x", 1001))),
		"many that are large":  pack(t, file("a", strings.Repeat("x", 600)), file("b", strings.Repeat("x", 600))),
		"many files":           pack(t, many...),
		"one folder and again": pack(t, folders...),
		"many long names":      pack(t, long...),
		"zeros at the end":     bomb.Bytes(),
	} {
		if _, s, err := unpack(t, b, small()); !errors.Is(err, ErrTooLarge) {
			t.Errorf("%s: %v", name, err)
		} else if s.size > small().Bytes+1 {
			t.Errorf("%s: %d bytes were written", name, s.size)
		}
	}
	if _, _, err := unpack(t, pack(t, file("a", strings.Repeat("x", 400)), file("b", strings.Repeat("x", 600))), small()); err != nil {
		t.Errorf("as much as the limit: %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	s, err := NewSpool(t.TempDir(), 10)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = s.Close() }()
	if _, err := Unpack(ctx, bytes.NewReader(pack(t, file("a", "x"))), s, small()); !errors.Is(err, context.Canceled) {
		t.Errorf("given up: %v", err)
	}
}

// The limit of a spool holds for all that is kept in it, whoever fills it.
func TestTheSpoolIsFull(t *testing.T) {
	s, err := NewSpool(t.TempDir(), 5)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = s.Close() }()
	if _, err := s.Add("a", strings.NewReader("one")); err != nil || s.Left() != 2 {
		t.Fatalf("%v, %d left", err, s.Left())
	}
	if n, err := s.Add("b", strings.NewReader("a lot more")); !errors.Is(err, ErrTooLarge) || n != 3 {
		t.Errorf("%d bytes, %v", n, err)
	}
	if _, err := s.Open("b"); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("a file that did not fit can be read: %v", err)
	}
}

// What Writer writes, Unpack takes.
func TestWriter(t *testing.T) {
	write := func() []byte {
		var b bytes.Buffer
		w := NewWriter(&b)
		long := strings.Repeat("ü", 120)
		if err := errors.Join(
			w.Entry("d", link.Entry{Kind: link.FolderEntry}, nil),
			w.Entry("d/"+long, link.Entry{Kind: link.FileEntry, Size: 3, Executable: true}, strings.NewReader("abcdef")),
			w.Entry("l", link.Entry{Kind: link.LinkEntry, Target: "d"}, nil),
			w.Close(),
		); err != nil {
			t.Fatal(err)
		}
		return b.Bytes()
	}
	b := write()
	tree, _, err := unpack(t, b, small())
	if err != nil || len(tree.Entries) != 3 || !tree.Entries[1].Executable || tree.Entries[1].Size != 3 || tree.Entries[2].Target != "d" {
		t.Errorf("%+v, %v", tree, err)
	}
	if !bytes.Equal(b, write()) {
		t.Error("the same files give another archive")
	}
}

func FuzzUnpack(f *testing.F) {
	f.Add([]byte("hello"))
	f.Add([]byte(strings.Repeat("a", 1024)))
	f.Fuzz(func(t *testing.T, plain []byte) {
		var b bytes.Buffer
		z := gzip.NewWriter(&b)
		_, _ = z.Write(plain)
		_ = z.Close()
		s, err := NewSpool(t.TempDir(), 1000)
		if err != nil {
			t.Fatal(err)
		}
		defer func() { _ = s.Close() }()
		tree, err := Unpack(context.Background(), &b, s, small())
		if err != nil {
			return
		}
		for _, e := range tree.Entries {
			if !link.ValidPath(e.Path) || e.Kind == link.LinkEntry && !link.ValidTarget(e.Path, e.Target) || e.Kind == link.DeletedEntry {
				t.Errorf("%+v", e)
			}
		}
	})
}
