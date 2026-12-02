package main

import (
	"bytes"
	"encoding/json"
	"go/ast"
	"go/parser"
	"go/token"
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/helpers/av-diff/internal/wire"
)

func dirs(t *testing.T) (string, string) {
	t.Helper()
	d := t.TempDir()
	b, h := filepath.Join(d, "base"), filepath.Join(d, "head")
	must(t, os.Mkdir(b, 0o755))
	must(t, os.Mkdir(h, 0o755))
	return b, h
}

func put(t *testing.T, root, rel, content string) {
	t.Helper()
	p := filepath.Join(root, rel)
	must(t, os.MkdirAll(filepath.Dir(p), 0o755))
	if err := os.WriteFile(p, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

func call(t *testing.T, mode, base, head, stdin string) (int, []map[string]any, string) {
	t.Helper()
	var out, errOut bytes.Buffer
	code := run([]string{mode, "--base", base, "--head", head}, strings.NewReader(stdin), &out, &errOut)
	var recs []map[string]any
	for _, line := range strings.Split(strings.TrimSuffix(out.String(), "\n"), "\n") {
		if line == "" {
			continue
		}
		if len(line)+1 > wire.MaxRecordBytes {
			t.Fatalf("record of %d bytes", len(line))
		}
		var m map[string]any
		if err := json.Unmarshal([]byte(line), &m); err != nil {
			t.Fatalf("bad line %q: %v", line, err)
		}
		recs = append(recs, m)
	}
	return code, recs, errOut.String()
}

func TestTreeMode(t *testing.T) {
	b, h := dirs(t)
	put(t, b, "a.txt", "one\n")
	put(t, h, "a.txt", "two\n")
	put(t, h, "b.txt", "new\n")
	code, recs, stderr := call(t, "tree", b, h, `{"v":1}`)
	if code != exitOK || len(recs) != 3 {
		t.Fatalf("code %d recs %v stderr %q", code, recs, stderr)
	}
	if recs[0]["path"] != "a.txt" || recs[1]["path"] != "b.txt" || recs[2]["type"] != wire.TypeSummary {
		t.Fatalf("recs %v", recs)
	}
}

func TestTreeModeIgnoredFromBaseOnly(t *testing.T) {
	b, h := dirs(t)
	put(t, b, ".gitignore", "build/\n")
	put(t, h, ".gitignore", "build/\nsrc/\n")
	put(t, h, "build/out.o", "o")
	put(t, h, "src/main.go", "m")
	code, recs, _ := call(t, "tree", b, h, `{"v":1}`)
	if code != exitOK {
		t.Fatalf("code %d", code)
	}
	flags := map[string]string{}
	for _, r := range recs {
		if p, ok := r["path"].(string); ok {
			fl, _ := json.Marshal(r["flags"])
			flags[p] = string(fl)
		}
	}
	if !strings.Contains(flags["build/out.o"], "ignored") || strings.Contains(flags["src/main.go"], "ignored") {
		t.Fatalf("flags %v", flags)
	}
	if sum := recs[len(recs)-1]; sum["ignored"] != float64(1) {
		t.Fatalf("summary %v", sum)
	}
}

func TestTreeModeRefusesBadUse(t *testing.T) {
	b, h := dirs(t)
	for _, tc := range []struct {
		args  []string
		stdin string
	}{
		{[]string{"tree", "--base", b, "--head", h}, `{"v":1,"exec":"sh"}`},
		{[]string{"tree", "--base", b, "--head", h}, `not json`},
		{[]string{"tree", "--base", b}, `{"v":1}`},
		{[]string{"tree", "--base", b, "--head", h, "extra"}, `{"v":1}`},
		{[]string{"shell"}, ``},
		{nil, ``},
	} {
		var out, errOut bytes.Buffer
		if code := run(tc.args, strings.NewReader(tc.stdin), &out, &errOut); code != exitUsage || out.Len() != 0 {
			t.Errorf("%v %q: code %d out %q", tc.args, tc.stdin, code, out.String())
		}
	}
}

func TestTreeModeFileLimit(t *testing.T) {
	b, h := dirs(t)
	for i := range 8 {
		put(t, h, "f"+strconv.Itoa(i), "x")
	}
	code, recs, _ := call(t, "tree", b, h, `{"v":1,"limits":{"maxFiles":3}}`)
	if code != exitLimit || len(recs) != 1 || recs[0]["type"] != wire.TypeLimit || recs[0]["limit"] != wire.LimitFiles {
		t.Fatalf("code %d recs %v", code, recs)
	}
}

func TestTimeLimit(t *testing.T) {
	b, h := dirs(t)
	for i := range 2000 {
		put(t, h, "f"+strconv.Itoa(i), "x")
	}
	exited := make(chan int, 1)
	exit = func(code int) { exited <- code }
	durMu.Lock()
	testDuration = time.Nanosecond
	durMu.Unlock()
	defer func() {
		exit = os.Exit
		durMu.Lock()
		testDuration = 0
		durMu.Unlock()
	}()
	code, recs, _ := call(t, "tree", b, h, `{"v":1}`)
	if code != exitLimit || <-exited != exitLimit {
		t.Fatalf("code %d", code)
	}
	last := recs[len(recs)-1]
	if last["type"] != wire.TypeLimit || last["limit"] != wire.LimitTime {
		t.Fatalf("last record %v", last)
	}
	for _, r := range recs {
		if r["type"] == wire.TypeSummary {
			t.Fatal("a summary was written after the time limit")
		}
	}
}

func fileReq(p string) string {
	b, _ := json.Marshal(wire.FileRequest{V: 1, Path: p})
	return string(b)
}

func TestFileModeText(t *testing.T) {
	b, h := dirs(t)
	put(t, b, "d/a.txt", "one\ntwo\nthree\n")
	put(t, h, "d/a.txt", "one\n2\nthree\n")
	code, recs, stderr := call(t, "file", b, h, fileReq("d/a.txt"))
	if code != exitOK || len(recs) != 2 || recs[0]["type"] != wire.TypeHunk || recs[1]["type"] != wire.TypeEnd {
		t.Fatalf("code %d recs %v %q", code, recs, stderr)
	}
	end := recs[1]
	if end["binary"] != false || end["truncated"] != false || len(end["baseHash"].(string)) != 64 {
		t.Fatalf("end %v", end)
	}
	lines := recs[0]["lines"].([]any)
	var ops string
	for _, l := range lines {
		ops += l.(map[string]any)["op"].(string)
	}
	if !strings.Contains(ops, "-") || !strings.Contains(ops, "+") {
		t.Fatalf("ops %q", ops)
	}
}

func TestFileModeAddedAndBinary(t *testing.T) {
	b, h := dirs(t)
	put(t, h, "new.txt", "hello\n")
	code, recs, _ := call(t, "file", b, h, fileReq("new.txt"))
	if code != exitOK || recs[0]["headStart"] != float64(1) || recs[0]["baseStart"] != float64(0) {
		t.Fatalf("code %d recs %v", code, recs)
	}
	put(t, h, "bin", "a\x00b")
	code, recs, _ = call(t, "file", b, h, fileReq("bin"))
	if code != exitOK || len(recs) != 1 || recs[0]["binary"] != true {
		t.Fatalf("code %d recs %v", code, recs)
	}
}

func TestFileModeNeverFollowsOrBlocks(t *testing.T) {
	b, h := dirs(t)
	outside := t.TempDir()
	put(t, outside, "secret.txt", "secret\n")
	must(t, syscall.Mkfifo(filepath.Join(outside, "fifo"), 0o644))
	must(t, os.Symlink(filepath.Join(outside, "secret.txt"), filepath.Join(h, "link")))
	must(t, os.Symlink(outside, filepath.Join(h, "linkdir")))
	must(t, syscall.Mkfifo(filepath.Join(h, "fifo"), 0o644))
	must(t, os.Mkdir(filepath.Join(h, "folder"), 0o755))
	cases := map[string]string{
		"link": wire.EntrySymlink, "linkdir/secret.txt": "absent", "linkdir/fifo": "absent",
		"fifo": wire.EntrySpecial, "folder": "folder", "missing": "absent",
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		for p, reason := range cases {
			code, recs, _ := call(t, "file", b, h, fileReq(p))
			if code != exitOK || len(recs) != 1 || recs[0]["reason"] != reason {
				t.Errorf("%s: code %d recs %v", p, code, recs)
			}
		}
	}()
	select {
	case <-done:
	case <-time.After(20 * time.Second):
		t.Fatal("file mode blocked")
	}
}

func TestFileModeRefusesBadPaths(t *testing.T) {
	b, h := dirs(t)
	for _, p := range []string{"../etc/passwd", "/etc/passwd", "a//b", ".git/config", "sub/.GIT/hooks/x", ""} {
		var out, errOut bytes.Buffer
		code := run([]string{"file", "--base", b, "--head", h}, strings.NewReader(fileReq(p)), &out, &errOut)
		if code != exitUsage || out.Len() != 0 {
			t.Errorf("%q: code %d out %q", p, code, out.String())
		}
	}
}

func TestFileModeSplitsAndTruncates(t *testing.T) {
	b, h := dirs(t)
	put(t, h, "big.txt", strings.Repeat(strings.Repeat("x", 99)+"\n", 30_000)) // about 3 MB
	put(t, h, "long.txt", strings.Repeat("\u202E", 100_000)+"\n")
	code, recs, _ := call(t, "file", b, h, fileReq("big.txt"))
	if code != exitOK || len(recs) < 3 || recs[len(recs)-1]["truncated"] != true {
		t.Fatalf("big: code %d records %d", code, len(recs))
	}
	lines := 0
	for _, r := range recs[:len(recs)-1] {
		lines += int(r["headLines"].(float64))
	}
	if lines < 10_000 || lines >= 30_000 {
		t.Fatalf("big: %d lines sent", lines)
	}
	code, recs, _ = call(t, "file", b, h, fileReq("long.txt"))
	if code != exitOK || recs[len(recs)-1]["truncated"] != true {
		t.Fatalf("long: code %d recs %d", code, len(recs))
	}
}

// The helper must never start a process, open a socket or write a file (plan ruling H8,
// MC-8). This scan of every non-test source of the module fails on any such call.
func TestNoProcessNetworkOrWrite(t *testing.T) {
	badImports := map[string]bool{"os/exec": true, "net": true, "net/http": true, "net/rpc": true,
		"plugin": true, "unsafe": true, "os/signal": false}
	badNames := map[string]bool{
		"Create": true, "WriteFile": true, "Mkdir": true, "MkdirAll": true, "Remove": true,
		"RemoveAll": true, "Rename": true, "Symlink": true, "Link": true, "Chmod": true,
		"Chown": true, "Lchown": true, "Chtimes": true, "Truncate": true, "StartProcess": true,
		"ForkExec": true, "Exec": true, "Socket": true, "Dial": true, "Listen": true,
		"Syscall": true, "Syscall6": true, "RawSyscall": true, "O_WRONLY": true, "O_RDWR": true,
		"O_CREATE": true, "O_TRUNC": true, "O_APPEND": true, "O_CREAT": true, "Mkfifo": true,
	}
	root := filepath.Join("..", "..")
	scanned := 0
	err := filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() || !strings.HasSuffix(p, ".go") || strings.HasSuffix(p, "_test.go") {
			return err
		}
		f, err := parser.ParseFile(token.NewFileSet(), p, nil, parser.SkipObjectResolution)
		if err != nil {
			return err
		}
		scanned++
		for _, imp := range f.Imports {
			if path, _ := strconv.Unquote(imp.Path.Value); badImports[path] {
				t.Errorf("%s imports %s", p, path)
			}
		}
		// A bad name counts when it is called, or when it is taken from os or syscall.
		check := func(sel *ast.SelectorExpr) {
			if badNames[sel.Sel.Name] {
				t.Errorf("%s uses %s", p, sel.Sel.Name)
			}
		}
		ast.Inspect(f, func(n ast.Node) bool {
			switch n := n.(type) {
			case *ast.CallExpr:
				if sel, ok := n.Fun.(*ast.SelectorExpr); ok {
					check(sel)
				}
			case *ast.SelectorExpr:
				if x, ok := n.X.(*ast.Ident); ok && (x.Name == "os" || x.Name == "syscall") {
					check(n)
				}
			}
			return true
		})
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	if scanned < 8 {
		t.Fatalf("scanned only %d files", scanned)
	}
}

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}
