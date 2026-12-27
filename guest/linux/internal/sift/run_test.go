package sift

import (
	"bytes"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestRewriteKeepsTheOriginalText(t *testing.T) {
	cases := map[string]string{
		"go test ./...":                  RunPath + " run -- go test ./...",
		"FOO=1 go test ./...":            "FOO=1 " + RunPath + " run -- go test ./...",
		`FOO="a b"  BAR='c' pytest -q x`: `FOO="a b"  BAR='c' ` + RunPath + ` run -- pytest -q x`,
		"git commit -m 'a b'":            RunPath + " run -- git commit -m 'a b'",
		"grep -r TODO '*.go'":            RunPath + " run -- grep -r TODO '*.go'",
		`grep -r "a b" .`:                RunPath + ` run -- grep -r "a b" .`,
		`grep -r \$x .`:                  RunPath + ` run -- grep -r \$x .`,
		"go -C x test ./...":             RunPath + " run -- go -C x test ./...",
		"git -C x commit -m y":           RunPath + " run -- git -C x commit -m y",
		"npx tsc --noEmit":               RunPath + " run -- npx tsc --noEmit",
		"  cargo test":                   RunPath + " run -- cargo test",
		"find . -name '*.go' 2>&1":       RunPath + " run -- find . -name '*.go' 2>&1",
		// A quoted name is no assignment for the shell: the whole text stays after --, and the
		// program FOO=1 is not found, as with the shell.
		`\FOO=1 go test`:  RunPath + ` run -- \FOO=1 go test`,
		`"FOO"=1 go test`: RunPath + ` run -- "FOO"=1 go test`,
	}
	if _, ok := Rewrite("FOO=1"); ok {
		t.Error("an assignment alone was rewritten")
	}
	for in, want := range cases {
		got, ok := Rewrite(in)
		if !ok || got != want {
			t.Errorf("%q: got %q %v, want %q", in, got, ok, want)
		}
	}
}

// Negative: every form that a shell reads again, that deletes or runs something else, that Codex
// would refuse, or that is not plainly one program, is left alone.
func TestRewriteRefuses(t *testing.T) {
	long := "go test " + strings.Repeat("a", RewriteBytes)
	for _, c := range []string{
		// compound forms
		"go test && rm -rf x", "go test || true", "go test; rm x", "go test | tee log", "go test &",
		"go test\nrm -rf x", "(go test)", "{ go test; }", "go test $(rm -rf x)", "go test `rm x`",
		"go test <(cat x)", "go test <<EOF", "go test <<< x", `go test "$(rm x)"`,
		// redirects
		"go test > out", "go test >> out", "go test < in", "go test 2> err", "go test &> all",
		// switches and readers
		"AVIARY_SIFT=0 go test", "cat x", "git diff", "aviary-sift recall abcdefgh",
		RunPath + " run -- go test", "go test aviary-sift",
		// privilege and keywords
		"sudo go test", "doas go test", "su -c 'go test'", "time go test", "pkexec go test",
		// forms Codex refuses or that run something else
		"find . -delete", "find . -exec rm {} ;", "find . -execdir rm {} +", "find . -ok rm {} ;",
		"find . -okdir rm {} ;", "find . -fprint out", "find . -fprint0 out", "find . -fprintf out %p",
		"find . -fls out", "rg --pre ./x foo", "rg --pre=./x foo", "git -c core.pager=x commit -m y",
		"git -ccore.editor=x commit", "rm -rf x", `env sh -c "rm -rf x"`, "sh -c 'go test'",
		"bash -c 'go test'", "xargs rm", "eval go test",
		// wrappers with options, unknown programs, bad text
		"npx --yes tsc", "unknown-tool x", "", "go test 'unclosed", "go test\x00", "go test\r",
		long,
	} {
		if got, ok := Rewrite(c); ok {
			t.Errorf("%q rewritten to %q", c, got)
		}
	}
}

func runIt(t *testing.T, o RunOptions, args ...string) (int, string, string) {
	t.Helper()
	var out, errOut bytes.Buffer
	o.Stdout, o.Stderr = &out, &errOut
	if o.Stdin == nil {
		o.Stdin = strings.NewReader("")
	}
	code := Run(args, o)
	return code, out.String(), errOut.String()
}

func TestRunPassesExitCodeStdinAndOutput(t *testing.T) {
	code, out, errOut := runIt(t, RunOptions{}, "--", "sh", "-c", "echo out; echo err >&2; exit 7")
	if code != 7 || out != "out\n" || errOut != "err\n" {
		t.Fatalf("%d %q %q", code, out, errOut)
	}
	code, out, _ = runIt(t, RunOptions{Stdin: strings.NewReader("from stdin\n")}, "--", "cat")
	if code != 0 || out != "from stdin\n" {
		t.Fatalf("stdin: %d %q", code, out)
	}
	// No shell of its own: the words reach the program as they are.
	_, out, _ = runIt(t, RunOptions{}, "--", "echo", "$HOME", "*", "a;b")
	if out != "$HOME * a;b\n" {
		t.Fatalf("a shell read the words: %q", out)
	}
	// The same environment and folder.
	t.Setenv("SIFT_TEST_VALUE", "v1")
	dir := t.TempDir()
	t.Chdir(dir)
	_, out, _ = runIt(t, RunOptions{}, "--", "sh", "-c", `echo "$SIFT_TEST_VALUE"; pwd -P`)
	real, _ := filepath.EvalSymlinks(dir)
	if out != "v1\n"+real+"\n" {
		t.Fatalf("env or folder: %q", out)
	}
	// A signal that ended the program gives 128+n.
	if code, _, _ := runIt(t, RunOptions{}, "--", "sh", "-c", "kill -9 $$"); code != 137 {
		t.Fatalf("signal status %d", code)
	}
}

func TestRunNotFound(t *testing.T) {
	code, _, errOut := runIt(t, RunOptions{}, "--", "aviary-no-such-program")
	if code != RunNotFound || !strings.Contains(errOut, "aviary-no-such-program: command not found") {
		t.Fatalf("%d %q", code, errOut)
	}
	p := filepath.Join(t.TempDir(), "plain")
	_ = os.WriteFile(p, []byte("x"), 0o644)
	if code, _, _ := runIt(t, RunOptions{}, "--", p); code != RunCannotExecute {
		t.Fatalf("not executable: %d", code)
	}
	for _, bad := range [][]string{{}, {"--"}, {"go", "test"}, {"--level", "max", "--", "true"}} {
		if code, _, _ := runIt(t, RunOptions{}, bad...); code != RunUsage {
			t.Errorf("%q: %d", bad, code)
		}
	}
}

// Negative: a program of the project folder is not run in place of the PATH lookup.
func TestRunProjectFileDoesNotChangeTheProgram(t *testing.T) {
	dir := t.TempDir()
	t.Chdir(dir)
	_ = os.WriteFile(filepath.Join(dir, "go"), []byte("#!/bin/sh\necho planted\n"), 0o755)
	t.Setenv("PATH", "/usr/bin:/bin")
	_, out, _ := runIt(t, RunOptions{}, "--", "go", "version")
	if strings.Contains(out, "planted") {
		t.Fatal("ran the project's file")
	}
	if got, _ := Rewrite("go test ./..."); !strings.HasPrefix(got, "/usr/local/bin/aviary-sift ") {
		t.Fatalf("rewrite does not name aviary-sift by its full path: %q", got)
	}
}

// fakeEngine is a rule that keeps the lines with "keep".
func fakeEngine(seen *Input) func(Input, Level) Result {
	return func(in Input, _ Level) Result {
		if seen != nil {
			*seen = in
		}
		var kept []string
		left := 0
		for _, l := range strings.SplitAfter(in.Stdout, "\n") {
			if strings.Contains(l, "keep") {
				kept = append(kept, l)
			} else if l != "" {
				left++
			}
		}
		out := strings.Join(kept, "")
		return Result{Stdout: out, Stderr: in.Stderr, Rule: "fake", LinesLeftOut: left, Changed: out != in.Stdout, Lost: left > 0}
	}
}

func TestRunSiftsWithARuleAndStores(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "aviary-sift")
	var seen Input
	code, out, _ := runIt(t, RunOptions{Dir: dir, Engine: fakeEngine(&seen)}, "--", "sh", "-c", "echo keep 1; echo drop; echo keep 2; exit 3")
	if code != 3 || seen.Exit == nil || *seen.Exit != 3 {
		t.Fatalf("the exit code did not reach the engine: %d %v", code, seen.Exit)
	}
	if seen.Command != "sh -c 'echo keep 1; echo drop; echo keep 2; exit 3'" {
		t.Fatalf("command %q", seen.Command)
	}
	if !strings.HasPrefix(out, "keep 1\nkeep 2\n[Aviary sifted this output: 1 lines left out. Full output: aviary-sift recall ") {
		t.Fatalf("out %q", out)
	}
	id := strings.TrimSuffix(out[strings.LastIndex(out, " ")+1:], "]\n")
	if got, err := NewStore(dir).Get(id); err != nil || got != "keep 1\ndrop\nkeep 2\n" {
		t.Fatalf("stored %q %v", got, err)
	}
}

// Negative: every case that is not "smart with a rule and a store" prints the raw output.
func TestRunRawCases(t *testing.T) {
	raw := "keep 1\ndrop\n"
	argv := []string{"--", "sh", "-c", "printf 'keep 1\\ndrop\\n'"}
	cases := map[string]RunOptions{
		"no store": {Engine: fakeEngine(nil)},
		"engine panics": {Dir: t.TempDir(), Engine: func(Input, Level) Result {
			panic("engine")
		}},
		"no rule": {Dir: t.TempDir(), Engine: func(in Input, _ Level) Result {
			return Result{Stdout: "generic only\n", Changed: true}
		}},
		"over the store's limit": {Dir: filepath.Join(t.TempDir(), "s"), Engine: fakeEngine(nil)},
	}
	for name, o := range cases {
		args := argv
		if name == "over the store's limit" {
			// 11 MiB of output: more than an entry holds whole.
			args = []string{"--", "sh", "-c", "head -c 11534336 /dev/zero | tr '\\0' 'x'; echo; echo keep"}
		}
		code, out, _ := runIt(t, o, args...)
		want := raw
		if name == "over the store's limit" {
			want = strings.Repeat("x", 11534336) + "\nkeep\n"
		}
		if code != 0 || out != want {
			t.Errorf("%s: %d, %d bytes", name, code, len(out))
		}
	}
	// Level cap: raw.
	_, out, _ := runIt(t, RunOptions{Dir: t.TempDir(), Engine: fakeEngine(nil)}, append([]string{"--level", "cap"}, argv...)...)
	if out != raw {
		t.Fatalf("cap: %q", out)
	}
}

// Over the collect limit, what was collected goes out raw and the rest streams through.
func TestRunOverTheCollectLimitIsRaw(t *testing.T) {
	called := false
	engine := func(in Input, l Level) Result { called = true; return fakeEngine(nil)(in, l) }
	code, out, errOut := runIt(t, RunOptions{Dir: t.TempDir(), Engine: engine, Collect: 100},
		"--", "sh", "-c", "i=0; while [ $i -lt 50 ]; do echo line $i; i=$((i+1)); done; echo e >&2")
	var want strings.Builder
	for i := range 50 {
		want.WriteString("line " + strconv.Itoa(i) + "\n")
	}
	if code != 0 || out != want.String() || errOut != "e\n" || called {
		t.Fatalf("%d %q %q engine %v", code, out, errOut, called)
	}
}

// With a terminal, the program runs with it as it is and nothing is sifted.
func TestRunWithATerminalSiftsNothing(t *testing.T) {
	f, err := os.Create(filepath.Join(t.TempDir(), "tty"))
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = f.Close() }()
	engine := func(Input, Level) Result { t.Error("the engine ran"); return Result{} }
	code := Run([]string{"--", "sh", "-c", "echo keep; echo drop; exit 4"}, RunOptions{
		Dir: t.TempDir(), Stdin: strings.NewReader(""), Stdout: f, Stderr: f, Engine: engine,
		Terminal: func(g *os.File) bool { return g == f },
	})
	data, _ := os.ReadFile(f.Name())
	if code != 4 || string(data) != "keep\ndrop\n" {
		t.Fatalf("%d %q", code, data)
	}
	// /dev/null is not a terminal.
	null, _ := os.Open(os.DevNull)
	defer func() { _ = null.Close() }()
	if isTerminal(null) {
		t.Fatal("/dev/null taken for a terminal")
	}
}

// A background child that keeps the pipe open does not hold run: it returns with what it read.
func TestRunBackgroundChildDoesNotHang(t *testing.T) {
	now := func(time.Duration) <-chan time.Time { c := make(chan time.Time, 1); c <- time.Time{}; return c }
	code, out, _ := runIt(t, RunOptions{After: now}, "--", "sh", "-c", "sleep 5 & echo started")
	if code != 0 || out != "started\n" {
		t.Fatalf("%d %q", code, out)
	}
}

// Signals sent to run reach the program's process group; the status is 128+n.
func TestRunPassesSignals(t *testing.T) {
	// TERM and HUP sent to run alone are passed on; INT and QUIT reach the program through the
	// shared process group, which a test cannot send without hitting its own runner.
	for _, sig := range []syscall.Signal{syscall.SIGTERM, syscall.SIGHUP} {
		t.Run(sig.String(), func(t *testing.T) {
			ready := filepath.Join(t.TempDir(), "ready")
			done := make(chan int, 1)
			go func() {
				code, _, _ := runIt(t, RunOptions{}, "--", "sh", "-c", "touch "+ready+"; sleep 30")
				done <- code
			}()
			for {
				if _, err := os.Stat(ready); err == nil {
					break
				}
				time.Sleep(10 * time.Millisecond)
			}
			_ = syscall.Kill(os.Getpid(), sig)
			if code := <-done; code != 128+int(sig) {
				t.Fatalf("status %d, want %d", code, 128+int(sig))
			}
		})
	}
}
