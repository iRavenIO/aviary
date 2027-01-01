package tree

import (
	"errors"
	"io/fs"
	"net"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/helpers/av-diff/internal/hidden"
	"github.com/iRavenIO/aviary/helpers/av-diff/internal/secretfile"
	"github.com/iRavenIO/aviary/helpers/av-diff/internal/textdiff"
	"github.com/iRavenIO/aviary/helpers/av-diff/internal/wire"
)

// The time is checked only with AVIARY_TIMING=1 (tests/README.md).
var checksTime = os.Getenv("AVIARY_TIMING") == "1"

var fixed = time.Date(2026, 1, 2, 3, 4, 5, 123456789, time.UTC)

type trees struct {
	t          *testing.T
	base, head string
}

func newTrees(t *testing.T) *trees {
	t.Helper()
	d := t.TempDir()
	tr := &trees{t: t, base: filepath.Join(d, "base"), head: filepath.Join(d, "head")}
	for _, p := range []string{tr.base, tr.head} {
		if err := os.Mkdir(p, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	return tr
}

// write creates a file with a fixed modification time, so equal files pass the size and time test.
func write(t *testing.T, root, rel, content string, mode os.FileMode) {
	t.Helper()
	p := filepath.Join(root, rel)
	if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(content), mode); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(p, mode); err != nil {
		t.Fatal(err)
	}
	if err := os.Chtimes(p, fixed, fixed); err != nil {
		t.Fatal(err)
	}
}

// both writes the same file into both trees.
func (tr *trees) both(rel, content string) {
	write(tr.t, tr.base, rel, content, 0o644)
	write(tr.t, tr.head, rel, content, 0o644)
}

func realChecks() Checks {
	return Checks{IsBinary: textdiff.IsBinary, TextHidden: hidden.InText, NameHidden: hidden.InName,
		HoldsToken: secretfile.HoldsToken}
}

func (tr *trees) compare(start wire.Start) ([]wire.Change, wire.Summary) {
	tr.t.Helper()
	start.V = wire.Version
	chs, sum, err := Compare(Options{Base: tr.base, Head: tr.head, Start: start, Checks: realChecks()})
	if err != nil {
		tr.t.Fatal(err)
	}
	return chs, sum
}

func byPath(chs []wire.Change) map[string]wire.Change {
	m := map[string]wire.Change{}
	for _, c := range chs {
		key := c.Path
		if key == "" {
			key = "b64:" + c.PathBase64
		}
		m[key] = c
	}
	return m
}

func has(c wire.Change, f string) bool { return hasFlag(c.Flags, f) }

// withTimeout fails the test when f blocks, as opening a FIFO would.
func withTimeout(t *testing.T, f func()) {
	t.Helper()
	done := make(chan struct{})
	go func() { defer close(done); f() }()
	select {
	case <-done:
	case <-time.After(20 * time.Second):
		t.Fatal("blocked: something opened a FIFO or followed a link")
	}
}

func TestEveryKind(t *testing.T) {
	tr := newTrees(t)
	tr.both("same.txt", "same\n")
	write(t, tr.base, "mod.txt", "old\n", 0o644)
	write(t, tr.head, "mod.txt", "new content\n", 0o644)
	write(t, tr.base, "run.sh", "#!/bin/sh\n", 0o644)
	write(t, tr.head, "run.sh", "#!/bin/sh\n", 0o755)
	must(t, os.Chtimes(filepath.Join(tr.head, "run.sh"), fixed, fixed.Add(time.Second)))
	write(t, tr.base, "gone.txt", "gone\n", 0o644)
	write(t, tr.base, "old/name.txt", "moved content\n", 0o644)
	write(t, tr.head, "new/name.txt", "moved content\n", 0o644)
	write(t, tr.head, "add.txt", "added\n", 0o644)
	write(t, tr.base, "kind", "was a file\n", 0o644)
	if err := os.Symlink("same.txt", filepath.Join(tr.head, "kind")); err != nil {
		t.Fatal(err)
	}
	must(t, os.MkdirAll(filepath.Join(tr.head, "empty/folder"), 0o755))

	chs, sum := tr.compare(wire.Start{})
	m := byPath(chs)
	want := map[string]string{
		"mod.txt": wire.KindModified, "run.sh": wire.KindModeChanged, "gone.txt": wire.KindDeleted,
		"new/name.txt": wire.KindRenamed, "add.txt": wire.KindAdded, "kind": wire.KindTypeChanged,
	}
	if len(m) != len(want) {
		t.Fatalf("got %d records %+v", len(m), chs)
	}
	for p, k := range want {
		if m[p].Kind != k {
			t.Errorf("%s: kind %q, want %q", p, m[p].Kind, k)
		}
	}
	if m["new/name.txt"].From != "old/name.txt" {
		t.Errorf("rename from %q", m["new/name.txt"].From)
	}
	if !has(m["run.sh"], wire.FlagExecutableAdded) {
		t.Error("run.sh lacks executableAdded")
	}
	k := m["kind"]
	if !has(k, wire.FlagSymlink) || !has(k, wire.FlagNotAppliable) || k.Reason != ReasonTypeChanged {
		t.Errorf("typeChanged record %+v", k)
	}
	mod := m["mod.txt"]
	if len(mod.BaseHash) != 64 || len(mod.HeadHash) != 64 || mod.BaseHash == mod.HeadHash {
		t.Errorf("hashes %q %q", mod.BaseHash, mod.HeadHash)
	}
	if sum.Changes != 6 || sum.Renamed != 1 || sum.TypeChanged != 1 || sum.NotAppliable != 1 {
		t.Errorf("summary %+v", sum)
	}
	for i := 1; i < len(chs); i++ {
		if chs[i-1].Path >= chs[i].Path {
			t.Fatalf("not sorted: %q then %q", chs[i-1].Path, chs[i].Path)
		}
	}
	again, _ := tr.compare(wire.Start{})
	if !reflect.DeepEqual(chs, again) {
		t.Fatal("two runs differ")
	}
}

func TestFakedEqualTimeAndSizeHidesChange(t *testing.T) {
	tr := newTrees(t)
	write(t, tr.base, "a.txt", "aaaa", 0o644)
	write(t, tr.head, "a.txt", "bbbb", 0o644) // same size, mode and time: H9 says unchanged
	write(t, tr.base, "b.txt", "same", 0o644)
	write(t, tr.head, "b.txt", "same", 0o644)
	must(t, os.Chtimes(filepath.Join(tr.head, "b.txt"), fixed, fixed.Add(time.Nanosecond)))
	write(t, tr.base, "c.txt", "cccc", 0o644)
	write(t, tr.head, "c.txt", "dddd", 0o644)
	must(t, os.Chtimes(filepath.Join(tr.head, "c.txt"), fixed, fixed.Add(time.Nanosecond)))
	chs, _ := tr.compare(wire.Start{})
	if len(chs) != 1 || chs[0].Path != "c.txt" || chs[0].Kind != wire.KindModified {
		t.Fatalf("got %+v; want only c.txt modified (a.txt hidden by H9, b.txt equal hash)", chs)
	}
}

func TestSymlinkOutsideIsReportedNeverRead(t *testing.T) {
	tr := newTrees(t)
	outside := filepath.Join(t.TempDir(), "secret-fifo")
	if err := syscall.Mkfifo(outside, 0o600); err != nil {
		t.Fatal(err)
	}
	must(t, os.Symlink(outside, filepath.Join(tr.head, "out")))
	must(t, os.Symlink("../../etc", filepath.Join(tr.head, "up")))
	must(t, os.MkdirAll(filepath.Join(tr.base, "d"), 0o755))
	write(t, tr.base, "d/f", "x", 0o644)
	must(t, os.Symlink(outside, filepath.Join(tr.base, "linkdir")))
	var chs []wire.Change
	withTimeout(t, func() { chs, _ = tr.compare(wire.Start{}) })
	m := byPath(chs)
	for _, p := range []string{"out", "up"} {
		c := m[p]
		if c.Kind != wire.KindAdded || !has(c, wire.FlagSymlink) || !has(c, wire.FlagNotAppliable) ||
			c.HeadHash != "" || c.HeadType != wire.EntrySymlink {
			t.Errorf("%s: %+v", p, c)
		}
	}
	if m["linkdir"].Kind != wire.KindDeleted || !has(m["linkdir"], wire.FlagSymlink) {
		t.Errorf("linkdir: %+v", m["linkdir"])
	}
}

func TestFIFOAndSocketAreSpecialAndDoNotBlock(t *testing.T) {
	d, err := os.MkdirTemp("/tmp", "avd")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(d) })
	tr := &trees{t: t, base: filepath.Join(d, "b"), head: filepath.Join(d, "h")}
	must(t, os.Mkdir(tr.base, 0o755))
	must(t, os.Mkdir(tr.head, 0o755))
	if err := syscall.Mkfifo(filepath.Join(tr.head, "fifo"), 0o644); err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("unix", filepath.Join(tr.head, "sock"))
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = ln.Close() }()
	write(t, tr.base, "wasfile", "x\n", 0o644)
	must(t, syscall.Mkfifo(filepath.Join(tr.head, "wasfile"), 0o644))
	var chs []wire.Change
	withTimeout(t, func() { chs, _ = tr.compare(wire.Start{}) })
	m := byPath(chs)
	for _, p := range []string{"fifo", "sock"} {
		c := m[p]
		if c.Kind != wire.KindAdded || !has(c, wire.FlagSpecial) || !has(c, wire.FlagNotAppliable) ||
			c.HeadType != wire.EntrySpecial || c.HeadHash != "" {
			t.Errorf("%s: %+v", p, c)
		}
	}
	if c := m["wasfile"]; c.Kind != wire.KindTypeChanged || !has(c, wire.FlagSpecial) {
		t.Errorf("wasfile: %+v", c)
	}
}

func TestFileToFolderAndBack(t *testing.T) {
	tr := newTrees(t)
	write(t, tr.base, "x", "same bytes\n", 0o644)
	write(t, tr.head, "x/b", "same bytes\n", 0o644) // equal hash, but nested: no rename
	write(t, tr.base, "y/a", "folder file\n", 0o644)
	write(t, tr.head, "y", "now a file\n", 0o644)
	chs, sum := tr.compare(wire.Start{})
	m := byPath(chs)
	want := map[string]string{"x": wire.KindDeleted, "x/b": wire.KindAdded, "y": wire.KindAdded,
		"y/a": wire.KindDeleted}
	for p, k := range want {
		if m[p].Kind != k {
			t.Errorf("%s: %q, want %q", p, m[p].Kind, k)
		}
	}
	if len(chs) != 4 || sum.TypeChanged != 0 || sum.Renamed != 0 {
		t.Fatalf("got %+v", chs)
	}
}

func TestEmptyFilesAreNotRenames(t *testing.T) {
	tr := newTrees(t)
	write(t, tr.base, "a", "", 0o644)
	write(t, tr.head, "b", "", 0o644)
	_, sum := tr.compare(wire.Start{})
	if sum.Renamed != 0 || sum.Added != 1 || sum.Deleted != 1 {
		t.Fatalf("summary %+v", sum)
	}
}

func TestOddNames(t *testing.T) {
	tr := newTrees(t)
	names := []string{"..a", "a..", "...", "new\nline", "bidi\u202Eevil.txt", "zw\u200Bsp", "tab\tname"}
	for _, n := range names {
		write(t, tr.head, n, "x "+n, 0o644)
	}
	bad := "bad\xff\xfename"
	badOK := os.WriteFile(filepath.Join(tr.head, bad), []byte("bad"), 0o644) == nil
	chs, _ := tr.compare(wire.Start{})
	m := byPath(chs)
	for _, n := range names {
		c, ok := m[n]
		if !ok || c.Kind != wire.KindAdded {
			t.Errorf("%q: %+v", n, c)
			continue
		}
		wantHidden := n != "..a" && n != "a.." && n != "..."
		if has(c, wire.FlagHiddenChars) != wantHidden {
			t.Errorf("%q: hiddenChars %v", n, has(c, wire.FlagHiddenChars))
		}
	}
	if badOK {
		c, ok := m["b64:YmFk//5uYW1l"]
		if !ok || c.Path != "" || c.Reason != ReasonBadName || !has(c, wire.FlagHiddenChars) {
			t.Errorf("invalid UTF-8 name: %+v", chs)
		}
	} else {
		t.Log("this volume refuses names that are not valid UTF-8; that case was not exercised")
	}
}

func TestOverTheFileLimit(t *testing.T) {
	tr := newTrees(t)
	for i := range 10 {
		write(t, tr.head, "f"+string(rune('a'+i)), "x", 0o644)
	}
	_, _, err := Compare(Options{Base: tr.base, Head: tr.head,
		Start: wire.Start{V: 1, Limits: wire.Limits{MaxFiles: 5}}, Checks: realChecks()})
	le, ok := IsLimit(err)
	if !ok || le.Limit != wire.LimitFiles || le.Max != 5 {
		t.Fatalf("got %v", err)
	}
}

func TestOverThePathLimit(t *testing.T) {
	tr := newTrees(t)
	write(t, tr.head, strings.Repeat("d/", 40)+"f", "x", 0o644)
	_, _, err := Compare(Options{Base: tr.base, Head: tr.head,
		Start: wire.Start{V: 1, Limits: wire.Limits{MaxPathBytes: 64}}, Checks: realChecks()})
	if le, ok := IsLimit(err); !ok || le.Limit != wire.LimitPathBytes {
		t.Fatalf("got %v", err)
	}
}

func TestGitFolderIsSkippedAndNothingRuns(t *testing.T) {
	tr := newTrees(t)
	marker := filepath.Join(t.TempDir(), "ran")
	cfg := "[filter \"evil\"]\n\tclean = touch " + marker + "\n\tsmudge = touch " + marker + "\n"
	write(t, tr.head, ".git/config", cfg, 0o644)
	write(t, tr.head, ".git/hooks/post-checkout", "#!/bin/sh\ntouch "+marker+"\n", 0o755)
	write(t, tr.head, ".git/info/attributes", "* filter=evil\n", 0o644)
	write(t, tr.head, "sub/.git", "gitdir: ../.git/modules/sub\n", 0o644)
	write(t, tr.head, ".GIT/x", "case\n", 0o644)
	write(t, tr.base, ".gitattributes", "*.txt text\n", 0o644)
	write(t, tr.head, ".gitattributes", "* filter=evil diff=evil\n", 0o644)
	write(t, tr.head, "a.txt", "text\n", 0o644)
	chs, _ := tr.compare(wire.Start{})
	m := byPath(chs)
	if len(chs) != 2 || m[".gitattributes"].Kind != wire.KindModified || m["a.txt"].Kind != wire.KindAdded {
		t.Fatalf("got %+v", chs)
	}
	if _, err := os.Stat(marker); !errors.Is(err, fs.ErrNotExist) {
		t.Fatal("a filter or hook ran")
	}
}

func TestExcludedNamesAreListedByNameOnly(t *testing.T) {
	tr := newTrees(t)
	start := wire.Start{Exclude: []wire.Pattern{
		{Pattern: ".env", Reason: "an environment file", FilesOnly: true},
		{Pattern: ".env.*", Reason: "an environment file", FilesOnly: true},
		{Pattern: ".env.example", Keep: true},
		{Pattern: "secrets/", Reason: "matches the exclude pattern secrets/"},
	}}
	write(t, tr.base, ".env", "TOKEN=base\n", 0o600) // in the baseline, kept out of the workspace
	write(t, tr.head, ".env", "TOKEN=agent\n", 0o600)
	write(t, tr.head, "app/.ENV.local", "K=v\n", 0o600)
	write(t, tr.head, ".env.example", "K=\n", 0o644)
	write(t, tr.head, "secrets/k", "key\n", 0o644)
	write(t, tr.base, "secrets/old", "old key\n", 0o644)
	write(t, tr.head, ".npmrc", "//registry/:_authToken=abc\n", 0o644)
	write(t, tr.head, "ok/.npmrc", "registry=https://example.invalid/\n", 0o644)
	chs, sum := tr.compare(start)
	m := byPath(chs)
	for _, p := range []string{".env", "app/.ENV.local", "secrets/k", ".npmrc"} {
		c := m[p]
		if c.Kind != wire.KindAdded || c.HeadHash != "" || c.HeadSize != nil || c.HeadMode != nil ||
			!has(c, wire.FlagNotAppliable) || c.Reason == "" {
			t.Errorf("%s: %+v", p, c)
		}
	}
	for _, p := range []string{".env.example", "ok/.npmrc"} {
		if c := m[p]; c.Kind != wire.KindAdded || len(c.HeadHash) != 64 || has(c, wire.FlagNotAppliable) {
			t.Errorf("%s: %+v", p, c)
		}
	}
	if _, ok := m["secrets/old"]; ok {
		t.Error("an excluded base path was reported deleted")
	}
	if sum.Excluded != 4 || len(chs) != 6 {
		t.Errorf("summary %+v records %d", sum, len(chs))
	}
}

func TestVMLocalAndAviaryFilesAreSkipped(t *testing.T) {
	tr := newTrees(t)
	write(t, tr.head, "node_modules/x/index.js", "x\n", 0o644)
	write(t, tr.head, "pkg/node_modules/y.js", "y\n", 0o644)
	write(t, tr.head, ".aviary/state", "s\n", 0o644)
	write(t, tr.head, "node_modules.txt", "file\n", 0o644)
	chs, _ := tr.compare(wire.Start{VMLocal: []string{"node_modules"}, AviaryFiles: []string{".aviary"}})
	if len(chs) != 1 || chs[0].Path != "node_modules.txt" {
		t.Fatalf("got %+v", chs)
	}
}

type prefixIgnorer struct{ dirs []string }

func (p prefixIgnorer) Ignored(path string, isDir bool) bool {
	for _, d := range p.dirs {
		if path == d {
			return true
		}
	}
	return false
}

func TestIgnoredUsesTheBaseIgnoreFiles(t *testing.T) {
	tr := newTrees(t)
	tr.both(".gitignore", "build\n")
	write(t, tr.head, ".gitignore", "build\nsrc\n", 0o644)
	write(t, tr.base, ".git/info/exclude", "cache\n", 0o644)
	write(t, tr.head, "build/out.o", "o\n", 0o644)
	write(t, tr.head, "src/main.go", "m\n", 0o644)
	write(t, tr.head, "cache/c", "c\n", 0o644)
	var seen map[string]string
	checks := realChecks()
	checks.LoadIgnore = func(fsys fs.FS) (Ignorer, error) {
		seen = map[string]string{}
		var dirs []string
		_ = fs.WalkDir(fsys, ".", func(p string, d fs.DirEntry, err error) error {
			if err == nil && !d.IsDir() {
				b, _ := fs.ReadFile(fsys, p)
				seen[p] = string(b)
				dirs = append(dirs, strings.Fields(string(b))...)
			}
			return nil
		})
		return prefixIgnorer{dirs}, nil
	}
	chs, sum, err := Compare(Options{Base: tr.base, Head: tr.head, Start: wire.Start{V: 1}, Checks: checks})
	if err != nil {
		t.Fatal(err)
	}
	if seen[".gitignore"] != "build\n" || seen[".git/info/exclude"] != "cache\n" || len(seen) != 2 {
		t.Fatalf("ignore files seen %q", seen)
	}
	m := byPath(chs)
	if !has(m["build/out.o"], wire.FlagIgnored) || !has(m["cache/c"], wire.FlagIgnored) ||
		has(m["src/main.go"], wire.FlagIgnored) || sum.Ignored != 2 {
		t.Fatalf("got %+v %+v", chs, sum)
	}
}

func TestHiddenCharactersInNewLines(t *testing.T) {
	tr := newTrees(t)
	write(t, tr.head, "bidi.txt", "ok\nif x \u202E then\n", 0o644)
	write(t, tr.head, "bom.txt", "\uFEFFplain\n", 0o644)
	write(t, tr.head, "late-bom.txt", "a\n\uFEFFb\n", 0o644)
	write(t, tr.base, "old.txt", "has \u202E already\n", 0o644)
	write(t, tr.head, "old.txt", "has \u202E already\nclean new line\n", 0o644)
	write(t, tr.head, "bin.dat", "\x00\u202E", 0o644)
	chs, _ := tr.compare(wire.Start{})
	m := byPath(chs)
	want := map[string]bool{"bidi.txt": true, "bom.txt": false, "late-bom.txt": true, "old.txt": false,
		"bin.dat": false}
	for p, w := range want {
		if has(m[p], wire.FlagHiddenChars) != w {
			t.Errorf("%s: hiddenChars %v, want %v", p, !w, w)
		}
	}
	if !has(m["bin.dat"], wire.FlagBinary) {
		t.Error("bin.dat not binary")
	}
}

func TestLargeFlag(t *testing.T) {
	tr := newTrees(t)
	write(t, tr.head, "big.txt", strings.Repeat("a\n", LargeBytes/2+1), 0o644)
	chs, _ := tr.compare(wire.Start{})
	if len(chs) != 1 || !has(chs[0], wire.FlagLarge) {
		t.Fatalf("got %+v", chs)
	}
}

// A file swapped for a link or a FIFO between lstat and open is refused, never read.
func TestSwapAfterLstatIsRefused(t *testing.T) {
	d := t.TempDir()
	must(t, os.WriteFile(filepath.Join(d, "f"), []byte("data"), 0o644))
	must(t, os.WriteFile(filepath.Join(d, "other"), []byte("data"), 0o644))
	root, err := os.OpenRoot(d)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = root.Close() }()
	in, _ := Lstat(root, "f")
	must(t, os.Remove(filepath.Join(d, "f")))
	must(t, os.Symlink("other", filepath.Join(d, "f")))
	if _, _, err := ReadRegular(root, "f", in, 1<<20); !errors.Is(err, ErrChanged) {
		t.Fatalf("link swap: got %v", err)
	}
	must(t, os.Remove(filepath.Join(d, "f")))
	must(t, syscall.Mkfifo(filepath.Join(d, "f"), 0o644))
	withTimeout(t, func() {
		if _, _, err := ReadRegular(root, "f", in, 1<<20); !errors.Is(err, ErrChanged) {
			t.Errorf("FIFO swap: got %v", err)
		}
	})
}

func TestTenThousandChangedFiles(t *testing.T) {
	tr := newTrees(t)
	for i := range 10_000 {
		rel := filepath.Join("d"+string(rune('a'+i%20)), "f"+strconv.Itoa(i)+".txt")
		write(t, tr.base, rel, "base line "+strconv.Itoa(i)+"\n", 0o644)
		write(t, tr.head, rel, "head line "+strconv.Itoa(i)+"\nmore\n", 0o644)
	}
	begin := time.Now()
	chs, _ := tr.compare(wire.Start{})
	took := time.Since(begin)
	t.Logf("10,000 changed files compared in %v (race detector on: %v)", took, raceOn)
	if len(chs) != 10_000 {
		t.Fatalf("got %d changes", len(chs))
	}
	// Usually well under a second. The limit only finds a comparison that grows with the square of the files.
	limit := time.Minute
	if raceOn {
		limit = 5 * time.Minute
	}
	if checksTime && took > limit {
		t.Fatalf("took %v, over %v", took, limit)
	}
}

func TestInvalidUTF8NameTravelsAsBase64(t *testing.T) {
	c := &comparer{opts: &Options{Checks: realChecks()}}
	rec := c.finish("dir/bad\xff", "old\xfe", wire.Change{Kind: wire.KindRenamed}, false)
	ch := rec.ch
	if ch.Path != "" || ch.PathBase64 != "ZGlyL2JhZP8=" || ch.From != "" || ch.FromBase64 != "b2xk/g==" {
		t.Fatalf("paths %+v", ch)
	}
	if !has(ch, wire.FlagNotAppliable) || ch.Reason != ReasonBadName || !has(ch, wire.FlagHiddenChars) {
		t.Fatalf("flags %+v", ch)
	}
	long := c.finish(strings.Repeat("n", 256), "", wire.Change{Kind: wire.KindAdded}, false).ch
	if long.Reason != ReasonLongName {
		t.Fatalf("long name %+v", long)
	}
}

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}
