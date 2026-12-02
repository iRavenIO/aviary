package ignore

import (
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"testing/fstest"
)

func load(t testing.TB, files map[string]string) *Matcher {
	t.Helper()
	fsys := fstest.MapFS{}
	for name, content := range files {
		fsys[name] = &fstest.MapFile{Data: []byte(content), Mode: 0o644}
	}
	m, err := Load(fsys)
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	return m
}

type probe struct {
	path  string
	isDir bool
	want  bool
}

func expect(t *testing.T, m *Matcher, probes []probe) {
	t.Helper()
	for _, p := range probes {
		if got := m.Ignored(p.path, p.isDir); got != p.want {
			t.Errorf("Ignored(%q, dir=%v) = %v, want %v", p.path, p.isDir, got, p.want)
		}
	}
}

func TestGrammar(t *testing.T) {
	cases := []struct {
		name   string
		files  map[string]string
		probes []probe
	}{
		{"comment and blank", map[string]string{".gitignore": "# x.log\n\n   \nx.txt\n"}, []probe{
			{"x.log", false, false}, {"x.txt", false, true}, {"# x.log", false, false},
		}},
		{"escaped hash and bang", map[string]string{".gitignore": "\\#notes\n\\!bang\n"}, []probe{
			{"#notes", false, true}, {"!bang", false, true}, {"bang", false, false},
		}},
		{"basename anywhere", map[string]string{".gitignore": "*.log\n"}, []probe{
			{"a.log", false, true}, {"deep/er/b.log", false, true}, {"a.logx", false, false},
		}},
		{"star does not cross slash", map[string]string{".gitignore": "a/*.c\n"}, []probe{
			{"a/x.c", false, true}, {"a/b/x.c", false, false}, {"b/a/x.c", false, false},
		}},
		{"question mark", map[string]string{".gitignore": "file?.txt\n"}, []probe{
			{"file1.txt", false, true}, {"file.txt", false, false}, {"file12.txt", false, false},
		}},
		{"brackets", map[string]string{".gitignore": "x[0-9].o\ny[!a].o\nz[[:upper:]].o\nw[]].o\n"}, []probe{
			{"x5.o", false, true}, {"xa.o", false, false}, {"yb.o", false, true}, {"ya.o", false, false},
			{"zQ.o", false, true}, {"zq.o", false, false}, {"w].o", false, true},
		}},
		{"unclosed bracket never matches", map[string]string{".gitignore": "a[b\n"}, []probe{
			{"a[b", false, false}, {"ab", false, false},
		}},
		{"anchored leading slash", map[string]string{".gitignore": "/build\n"}, []probe{
			{"build", true, true}, {"build/x", false, true}, {"src/build", true, false},
		}},
		{"anchored middle slash", map[string]string{".gitignore": "doc/frotz\n"}, []probe{
			{"doc/frotz", false, true}, {"a/doc/frotz", false, false},
		}},
		{"trailing slash dir only", map[string]string{".gitignore": "cache/\n"}, []probe{
			{"cache", true, true}, {"cache", false, false}, {"a/cache", true, true}, {"a/cache/f", false, true},
		}},
		{"leading double star", map[string]string{".gitignore": "**/foo\n**/x/bar\n"}, []probe{
			{"foo", false, true}, {"a/b/foo", false, true}, {"x/bar", false, true}, {"q/x/bar", false, true},
			{"bar", false, false},
		}},
		{"trailing double star", map[string]string{".gitignore": "abc/**\n"}, []probe{
			{"abc", true, false}, {"abc/x", false, true}, {"abc/x/y", false, true},
		}},
		{"middle double star", map[string]string{".gitignore": "a/**/b\n"}, []probe{
			{"a/b", false, true}, {"a/x/b", false, true}, {"a/x/y/b", false, true}, {"a/x/c", false, false},
		}},
		{"double star not alone is star", map[string]string{".gitignore": "a**b\n"}, []probe{
			{"axxb", false, true}, {"ab", false, true},
		}},
		{"negation later wins", map[string]string{".gitignore": "*.log\n!keep.log\n"}, []probe{
			{"a.log", false, true}, {"keep.log", false, false}, {"d/keep.log", false, false},
		}},
		{"earlier negation loses", map[string]string{".gitignore": "!keep.log\n*.log\n"}, []probe{
			{"keep.log", false, true},
		}},
		{"case sensitive", map[string]string{".gitignore": "Secret.txt\n"}, []probe{
			{"Secret.txt", false, true}, {"secret.txt", false, false},
		}},
		{"trailing spaces", map[string]string{".gitignore": "a.txt   \nb\\ \n"}, []probe{
			{"a.txt", false, true}, {"b ", false, true}, {"b", false, false},
		}},
		{"crlf and bom", map[string]string{".gitignore": "\xEF\xBB\xBFone\r\ntwo\r\n"}, []probe{
			{"one", false, true}, {"two", false, true},
		}},
		{"nested file is relative", map[string]string{".gitignore": "", "sub/.gitignore": "/out\nlocal.txt\n"}, []probe{
			{"sub/out", true, true}, {"out", true, false}, {"sub/x/local.txt", false, true}, {"local.txt", false, false},
		}},
		{"deeper file wins", map[string]string{".gitignore": "*.gen\n", "sub/.gitignore": "!*.gen\n"}, []probe{
			{"a.gen", false, true}, {"sub/a.gen", false, false}, {"sub/d/a.gen", false, false},
		}},
		{"deeper ignore wins over shallow negation", map[string]string{".gitignore": "!*.tmp\n", "sub/.gitignore": "*.tmp\n"}, []probe{
			{"a.tmp", false, false}, {"sub/a.tmp", false, true},
		}},
		{"exclude file lowest", map[string]string{".git/info/exclude": "*.bak\nlocal/\n", ".gitignore": "!keep.bak\n"}, []probe{
			{"a.bak", false, true}, {"keep.bak", false, false}, {"local/x", false, true},
		}},
		{"re-include refused under ignored folder", map[string]string{".gitignore": "logs/\n!logs/keep.txt\n"}, []probe{
			{"logs/keep.txt", false, true}, {"logs/a.txt", false, true},
		}},
		{"re-include refused from nested file", map[string]string{".gitignore": "vendor/\n", "vendor/.gitignore": "!*\n"}, []probe{
			{"vendor/a.go", false, true},
		}},
		{"re-include works when only files ignored", map[string]string{".gitignore": "logs/*\n!logs/keep.txt\n"}, []probe{
			{"logs/keep.txt", false, false}, {"logs/a.txt", false, true},
		}},
		{"gitignore inside .git is not read", map[string]string{".git/.gitignore": "*\n", "sub/.git/.gitignore": "*\n"}, []probe{
			{"a.txt", false, false}, {"sub/a.txt", false, false},
		}},
		{"unclean paths never ignored", map[string]string{".gitignore": "*\n"}, []probe{
			{"", false, false}, {"/abs", false, false}, {"a/../b", false, false}, {"a//b", false, false},
		}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) { expect(t, load(t, c.files), c.probes) })
	}
}

func TestPatternCap(t *testing.T) {
	var sb strings.Builder
	for i := range MaxPatterns + 10 {
		sb.WriteString("n")
		sb.WriteString(strings.Repeat("x", i%5))
		sb.WriteString("\n")
	}
	sb.WriteString("last\n")
	m := load(t, map[string]string{".gitignore": sb.String()})
	if !m.Truncated() || m.count != MaxPatterns {
		t.Fatalf("truncated=%v count=%d", m.Truncated(), m.count)
	}
	if m.Ignored("last", false) {
		t.Fatal("pattern past the cap was kept")
	}
}

func TestFileCap(t *testing.T) {
	// MaxFileBytes-2 bytes of comments, then "in\n" whose newline is the
	// first byte past the cap: the cut line is dropped.
	head := strings.Repeat("#\n", MaxFileBytes/2-1)
	m := load(t, map[string]string{".gitignore": head + "in\nbeyond\n"})
	if m.Ignored("in", false) {
		t.Fatal("line cut by the cap was read")
	}
	if m.Ignored("beyond", false) {
		t.Fatal("line past 1 MiB was read")
	}
	small := load(t, map[string]string{".gitignore": strings.Repeat("#\n", 1000) + "kept\n"})
	if !small.Ignored("kept", false) {
		t.Fatal("line under the cap was not read")
	}
}

func TestLongPatternDropped(t *testing.T) {
	m := load(t, map[string]string{".gitignore": strings.Repeat("a", maxPatternBytes+1) + "\nb\n"})
	if m.Ignored(strings.Repeat("a", maxPatternBytes+1), false) || !m.Ignored("b", false) {
		t.Fatal("long line handling")
	}
}

// TestSymlinkGitignoreNotFollowed is the security negative test: an ignore
// file that is a symlink, or reached through a symlinked folder, is not read.
func TestSymlinkGitignoreNotFollowed(t *testing.T) {
	outside := t.TempDir()
	target := filepath.Join(outside, "evil")
	if err := os.WriteFile(target, []byte("*\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	root := t.TempDir()
	must := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	must(os.Symlink(target, filepath.Join(root, ".gitignore")))
	must(os.MkdirAll(filepath.Join(root, "sub"), 0o755))
	must(os.Symlink(target, filepath.Join(root, "sub", ".gitignore")))
	// .git is a symlink to a folder whose info/exclude ignores everything.
	must(os.MkdirAll(filepath.Join(outside, "gitdir", "info"), 0o755))
	must(os.WriteFile(filepath.Join(outside, "gitdir", "info", "exclude"), []byte("*\n"), 0o644))
	must(os.Symlink(filepath.Join(outside, "gitdir"), filepath.Join(root, ".git")))
	// A symlinked folder holding a .gitignore is not walked.
	must(os.MkdirAll(filepath.Join(outside, "linked"), 0o755))
	must(os.WriteFile(filepath.Join(outside, "linked", ".gitignore"), []byte("*\n"), 0o644))
	must(os.Symlink(filepath.Join(outside, "linked"), filepath.Join(root, "linked")))

	m, err := Load(os.DirFS(root))
	if err != nil {
		t.Fatal(err)
	}
	for _, p := range []string{"a.txt", "sub/a.txt", "linked/a.txt"} {
		if m.Ignored(p, false) {
			t.Errorf("%s ignored through a symlinked ignore file", p)
		}
	}
	if len(m.lists) != 0 || m.exclude != nil {
		t.Errorf("lists %d, exclude %v; want none", len(m.lists), m.exclude != nil)
	}

	// Control: the same content as regular files is read.
	plain := t.TempDir()
	must(os.WriteFile(filepath.Join(plain, ".gitignore"), []byte("*\n"), 0o644))
	m, err = Load(os.DirFS(plain))
	must(err)
	if !m.Ignored("a.txt", false) {
		t.Fatal("regular .gitignore was not read")
	}
}

func TestFifoGitignoreSkipped(t *testing.T) {
	root := t.TempDir()
	if err := mkfifo(filepath.Join(root, ".gitignore")); err != nil {
		t.Skipf("mkfifo: %v", err)
	}
	m, err := Load(os.DirFS(root))
	if err != nil {
		t.Fatal(err)
	}
	if m.Ignored("a", false) {
		t.Fatal("fifo read")
	}
}

func TestConcurrent(t *testing.T) {
	m := load(t, map[string]string{".gitignore": "build/\n*.o\n"})
	var wg sync.WaitGroup
	for i := range 8 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for j := range 200 {
				_ = m.Ignored("build/x/y.c", false)
				_ = m.Ignored("src/a.o", i%2 == j%2)
			}
		}()
	}
	wg.Wait()
}

func TestNilMatcher(t *testing.T) {
	var m *Matcher
	if m.Ignored("a", false) {
		t.Fatal("nil matcher ignored a path")
	}
}

func FuzzIgnore(f *testing.F) {
	f.Add("*.log\n!keep.log\n/build/\n**/x/**\n[a-z]?\n", "a/b/keep.log", true)
	f.Add("a/**/b\n\\#c\n[[:alpha:]]\n", "a/x/b", false)
	f.Add("[\n\\\n[!]\n[a-\n", "[", false)
	f.Fuzz(func(t *testing.T, rules, p string, isDir bool) {
		fsys := fstest.MapFS{
			".gitignore":        &fstest.MapFile{Data: []byte(rules)},
			"d/.gitignore":      &fstest.MapFile{Data: []byte(rules)},
			".git/info/exclude": &fstest.MapFile{Data: []byte(rules)},
		}
		m, err := Load(fsys)
		if err != nil {
			t.Fatal(err)
		}
		got := m.Ignored(p, isDir)
		for _, s := range strings.Split(p, "/") {
			if s == "" || s == "." || s == ".." {
				if got {
					t.Fatalf("unclean path %q ignored", p)
				}
				return
			}
		}
		// A path under an ignored folder is ignored whatever the rules say.
		if i := strings.LastIndexByte(p, '/'); i > 0 && m.Ignored(p[:i], true) && !got {
			t.Fatalf("%q not ignored under ignored folder", p)
		}
	})
}
