package link

import (
	"bytes"
	"errors"
	"io"
	"reflect"
	"strings"
	"testing"
)

func TestFilesMessagesArriveAsSent(t *testing.T) {
	for _, m := range []Message{
		Put{Path: "/work"}, Get{Path: "/work/a", WithoutGit: true, MaxBytes: 9}, Base{Path: "/work"}, Live{Path: "/work", Phase: LiveLast},
		Clone{
			Path: "/work", URL: "https://git.example:8443/a/b.git", Ref: "feature/x", Commit: strings.Repeat("a", 40), Depth: 1,
			Exclude: []string{"*.pem"},
		},
		Result{Form: PatchForm, MaxBytes: 1}, Done{}, Cloned{Commit: strings.Repeat("0", 64), Excluded: 1, NoList: true},
		Failed{Code: FailedTooLarge, Error: "why"}, Data{[]byte("\x00{}")}, End{Digest: strings.Repeat("0", 96)},
		Entries{
			Entries: []Entry{{Path: "a", Kind: FileEntry, Size: 3, Executable: true}, {Path: "b", Kind: LinkEntry, Target: "a"}},
			Notes:   []Note{{"x", "y"}},
		},
	} {
		var b bytes.Buffer
		if err := WriteMessage(&b, m); err != nil {
			t.Fatalf("%T: %v", m, err)
		}
		from, _ := m.kind().sender()
		if from == 0 {
			from = GuestSide
		}
		if got, err := ReadMessage(&b, FilesChannel, from); err != nil || !reflect.DeepEqual(got, m) {
			t.Errorf("got %+v, %v; want %+v", got, err, m)
		}
	}
	if _, err := ReadMessage(bytes.NewReader(raw(kindData, "x")), ControlChannel, KeeperSide); !errors.Is(err, ErrChannel) {
		t.Errorf("data on control: %v", err)
	}
	if _, err := ReadMessage(bytes.NewReader(raw(kindPut, `{"path":"/"}`)), FilesChannel, GuestSide); !errors.Is(err, ErrChannel) {
		t.Errorf("a put from the guest: %v", err)
	}
}

func TestPathsAndTargets(t *testing.T) {
	for path, ok := range map[string]bool{
		"a": true, "a/b c/ü": true, "..a/b..": true, "a\\b": true,
		"": false, "/a": false, "a/": false, "a//b": false, ".": false, "a/./b": false, "..": false, "a/../b": false,
		"a\x00": false, "\xff": false, strings.Repeat("a", 256): false,
		strings.Repeat("a/", MaxFileDepth-1) + "a": true, strings.Repeat("a/", MaxFileDepth) + "a": false,
	} {
		if ValidPath(path) != ok {
			t.Errorf("path %.40q: %v", path, !ok)
		}
	}
	for _, c := range []struct {
		path, target string
		ok           bool
	}{
		{"a", "b", true},
		{"d/a", "../b", true},
		{"d/e/a", "../../b/c", true},
		{"d/a", ".", true},
		{"a", "", false},
		{"a", "/etc/passwd", false},
		{"a", "..", false},
		{"a", "../b", false},
		{"d/a", "../../b", false},
		{"d/e/a", "./.././../../b", false},
		{"p/q/s", "sh/../..", false}, // sh may be a link to the top
		{"a", "b/..", false},
		{"a", "b\x00", false},
	} {
		if ValidTarget(c.path, c.target) != c.ok {
			t.Errorf("%s -> %q: %v", c.path, c.target, !c.ok)
		}
	}
}

func TestATreeIsRefused(t *testing.T) {
	file := func(p string) Entry { return Entry{Path: p, Kind: FileEntry} }
	for name, all := range map[string][]Entry{
		"twice":                {file("a"), file("a")},
		"below a file":         {file("a"), file("a/b")},
		"below a link":         {{Path: "a", Kind: LinkEntry, Target: "."}, file("a/b/c")},
		"a file over a folder": {file("a/b"), file("a")},
		"a link over a folder": {file("a/b/c"), {Path: "a", Kind: LinkEntry, Target: "x"}},
		"there and deleted":    {file("a"), {Path: "a", Kind: DeletedEntry}},
		"deleted and there":    {{Path: "a", Kind: DeletedEntry}, file("a/b")},
		"a folder with bytes":  {{Path: "a", Kind: FolderEntry, Size: 1}},
		"a file with a target": {{Path: "a", Kind: FileEntry, Target: "b"}},
		"a device":             {{Path: "a", Kind: "device"}},
		"less than nothing":    {{Path: "a", Kind: FileEntry, Size: -1}},
		"too much together":    {{Path: "a", Kind: FileEntry, Size: 60}, {Path: "b", Kind: FileEntry, Size: 41}},
	} {
		tree := NewTree(100)
		var err error
		for _, e := range all {
			err = tree.Add(e)
		}
		if !errors.Is(err, ErrChannel) && !errors.Is(err, ErrTooLarge) {
			t.Errorf("%s: %v", name, err)
		}
	}
	// Few entries can name many folders.
	tree := NewTree(0)
	long := strings.Repeat("a/", MaxFileDepth-1)
	var err error
	for i := 0; i < 1<<16 && err == nil; i++ {
		err = tree.Add(file(strings.Repeat("b", 1+i%200) + strings.Repeat("c", i/200%50) + "/" + long[:len(long)-2] + string(rune('a'+i%26))))
	}
	if !errors.Is(err, ErrTooLarge) && !errors.Is(err, ErrChannel) {
		t.Errorf("many folders: %v", err)
	}
}

func sample(t testing.TB) (*Tree, map[string]string) {
	t.Helper()
	content := map[string]string{"a/one": "first", "empty": "", "z": strings.Repeat("0123456789", 60000)}
	tree := NewTree(0)
	for _, e := range []Entry{
		{Path: "a", Kind: FolderEntry},
		{Path: "a/one", Kind: FileEntry, Size: 5, Executable: true},
		{Path: "empty", Kind: FileEntry},
		{Path: "l", Kind: LinkEntry, Target: "a/one"},
		{Path: "z", Kind: FileEntry, Size: 600000},
		{Path: "old", Kind: DeletedEntry},
	} {
		if err := tree.Add(e); err != nil {
			t.Fatal(err)
		}
	}
	if err := tree.Note("bad\xffname\n", "why"); err != nil {
		t.Fatal(err)
	}
	return tree, content
}

func sent(t testing.TB) []byte {
	tree, content := sample(t)
	var b bytes.Buffer
	if err := SendFiles(&b, tree, func(e Entry) (io.ReadCloser, error) {
		return io.NopCloser(strings.NewReader(content[e.Path])), nil
	}); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func receiveFiles(b []byte, maxBytes int64) (*Tree, map[string]string, error) {
	got := map[string]string{}
	var tree *Tree
	err := ReadFiles(bytes.NewReader(b), GuestSide, maxBytes, func(t *Tree) error { tree = t; return nil },
		func(e Entry, r io.Reader) error {
			b, err := io.ReadAll(r)
			got[e.Path] = string(b)
			return err
		})
	return tree, got, err
}

func TestFilesArriveAsSent(t *testing.T) {
	want, content := sample(t)
	tree, got, err := receiveFiles(sent(t), 0)
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(tree.Entries, want.Entries) || !reflect.DeepEqual(got, content) {
		t.Errorf("got %+v", tree.Entries)
	}
	if len(tree.Notes) != 1 || tree.Notes[0].Path != `"bad\xffname\n"` {
		t.Errorf("notes %+v", tree.Notes)
	}
	// Whoever does not read a file does not shift the next one.
	seen := ""
	err = ReadFiles(bytes.NewReader(sent(t)), GuestSide, 0, func(*Tree) error { return nil }, func(e Entry, r io.Reader) error {
		if e.Path == "z" {
			b, _ := io.ReadAll(r)
			seen = string(b)
		}
		return nil
	})
	if err != nil || seen != content["z"] {
		t.Errorf("%d bytes, %v", len(seen), err)
	}
	if _, _, err := receiveFiles(sent(t), 600000); !errors.Is(err, ErrTooLarge) {
		t.Errorf("the limit of the reader: %v", err)
	}
}

func TestALongListGoesInParts(t *testing.T) {
	tree := NewTree(0)
	name := strings.Repeat("\x01", 250) // six bytes each in JSON
	for i := range 3000 {
		e := Entry{Path: name + string(rune('a'+i%26)) + string(rune('a'+i/26%26)) + string(rune('a'+i/676)), Kind: FolderEntry}
		if err := tree.Add(e); err != nil {
			t.Fatal(err)
		}
	}
	var b bytes.Buffer
	if err := SendFiles(&b, tree, nil); err != nil {
		t.Fatal(err)
	}
	got, _, err := receiveFiles(b.Bytes(), 0)
	if err != nil || !reflect.DeepEqual(got.Entries, tree.Entries) {
		t.Errorf("it came back otherwise: %v", err)
	}
}

func TestFilesThatBreakTheRules(t *testing.T) {
	write := func(all ...Message) []byte {
		var b bytes.Buffer
		for _, m := range all {
			if err := WriteMessage(&b, m); err != nil {
				t.Fatal(err)
			}
		}
		return b.Bytes()
	}
	one := Entries{Entries: []Entry{{Path: "a", Kind: FileEntry, Size: 3}}}
	good := End{Digest: "cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed8086072ba1e7cc2358baeca134c825a7"} // "abc"
	if _, _, err := receiveFiles(write(one, Data{[]byte("abc")}, good), 0); err != nil {
		t.Fatal("the transfer that the cases change is refused:", err)
	}
	for name, b := range map[string][]byte{
		"another digest":       write(one, Data{[]byte("abd")}, good),
		"fewer bytes":          write(one, Data{[]byte("ab")}, good),
		"more bytes":           write(one, Data{[]byte("abcd")}, good),
		"no end":               write(one, Data{[]byte("abc")}),
		"nothing":              nil,
		"a list after bytes":   write(one, Data{[]byte("a")}, one, Data{[]byte("bc")}, good),
		"a list after the end": write(one, Data{[]byte("abc")}, Entries{Notes: []Note{{"a", "b"}}}, good),
		"an empty list":        write(Entries{}, one, Data{[]byte("abc")}, good),
		"an answer inside":     write(one, Done{}),
		"cut off":              write(one, Data{[]byte("abc")}, good)[:60],
	} {
		if _, _, err := receiveFiles(b, 0); !errors.Is(err, ErrChannel) {
			t.Errorf("%s: %v", name, err)
		}
	}
	var failed *FailedError
	if _, _, err := receiveFiles(write(one, Data{[]byte("a")}, Failed{Code: FailedChanged}), 0); !errors.As(err, &failed) || failed.Code != FailedChanged {
		t.Errorf("failed in the middle: %v", err)
	}
}

func TestAFileThatChangesIsNotSent(t *testing.T) {
	for _, content := range []string{"ab", "abcd"} {
		tree := NewTree(0)
		if err := tree.Add(Entry{Path: "a", Kind: FileEntry, Size: 3}); err != nil {
			t.Fatal(err)
		}
		err := SendFiles(io.Discard, tree, func(Entry) (io.ReadCloser, error) { return io.NopCloser(strings.NewReader(content)), nil })
		if !errors.Is(err, ErrChanged) {
			t.Errorf("%q: %v", content, err)
		}
	}
}

func TestACloneIsRefused(t *testing.T) {
	good := Clone{Path: "/work", URL: "https://git.example/a.git"}
	if err := good.check(); err != nil {
		t.Fatal(err)
	}
	for name, change := range map[string]func(*Clone){
		"another protocol":     func(c *Clone) { c.URL = "ext::sh -c x/y" },
		"ssh":                  func(c *Clone) { c.URL = "ssh://git.example/a" },
		"http":                 func(c *Clone) { c.URL = "http://git.example/a" },
		"a user":               func(c *Clone) { c.URL = "https://u:p@git.example/a" },
		"a query":              func(c *Clone) { c.URL = "https://git.example/a?x" },
		"a space":              func(c *Clone) { c.URL = "https://git.example/a b" },
		"a line":               func(c *Clone) { c.URL = "https://git.example/a\nb" },
		"no path":              func(c *Clone) { c.URL = "https://git.example/" },
		"an option as ref":     func(c *Clone) { c.Ref = "--upload-pack=x" },
		"a refspec":            func(c *Clone) { c.Ref = "a:b" },
		"a range":              func(c *Clone) { c.Ref = "a..b" },
		"a short commit":       func(c *Clone) { c.Commit = "abcdef0" },
		"a commit as option":   func(c *Clone) { c.Commit = "-" + strings.Repeat("a", 39) },
		"a folder that climbs": func(c *Clone) { c.Path = "/work/.." },
	} {
		c := good
		change(&c)
		if err := WriteMessage(io.Discard, c); !errors.Is(err, ErrChannel) {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func FuzzFiles(f *testing.F) {
	f.Add(sent(f)[:2000])
	f.Add(raw(kindEntries, `{"entries":[{"path":"a","kind":"link","executable":false,"size":0,"target":"b"}],"notes":null}`))
	f.Fuzz(func(t *testing.T, b []byte) {
		tree, got, err := receiveFiles(b, 1<<20)
		if err != nil {
			return
		}
		total := 0
		for _, c := range got {
			total += len(c)
		}
		if int64(total) != tree.Bytes {
			t.Errorf("%d bytes for a list of %d", total, tree.Bytes)
		}
		for _, e := range tree.Entries {
			if !ValidPath(e.Path) || e.Kind == LinkEntry && !ValidTarget(e.Path, e.Target) {
				t.Errorf("%+v", e)
			}
		}
	})
}
