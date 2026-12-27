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

func fired() <-chan time.Time {
	c := make(chan time.Time, 1)
	c <- time.Time{}
	return c
}

// Forms the rewrite refuses.
func TestRewriteRefusesReviewForms(t *testing.T) {
	for _, c := range []string{
		// 3: env with an option
		"env -i go test", "env -u X go test", "env -S 'go test'", "env --chdir=/ go test", "env - go test",
		// 4: ANSI-C and locale quotes
		"go test $'a\\x00b'", `go test $"x"`,
		// 5: unquoted expansions
		"go test $X", "go test ${X}", "grep -r x *.go", "grep -r x ?", "grep -r x [ab]", "grep -r x ~",
		"grep -r x ~/src", "go test {a,b}", `go test "$X"`, "go test `x`", `grep "a" "b`,
		// 5: options that run a program or load code
		"find . -exec x ;", "find . -delete", "rg --pre x y", "rg --pre=x y", "rg --pre-glob '*.x' --pre x y",
		"rg --hostname-bin x y", "go test -exec x ./...", "go test --exec=x ./...", "go test -toolexec x",
		"go test -vettool=x ./...", "go test -overlay x.json", "cargo --config x test", "cargo test --config=x",
		"cargo -Zbuild-std test", "cargo test -Z x", "git -c a=b commit", "git -cx=y commit",
		"git --exec-path=x commit", "git --exec commit", "git --no-pager commit -m x", "git -p commit",
		"git commit --upload-pack=x", "git pull --upload-pack x", "git pull --upload x", "git commit --receive-pack=x",
		"git commit --config-env=a=b", "git commit -e -m x", "git commit --edit -m x", "git commit --ed",
		"git commit -ae", "pytest -p x", "pytest -pno:cacheprovider", "pytest --rootdir=/x", "pytest --root /x",
		"pytest -c x.ini", "pytest --confcutdir x", "pytest --confcut x", "pytest -o a=b", "pytest -vp x",
		"python -m pytest -p x", "pip install --python x y", "pip install --pyth x y", "pnpm install --script-shell x",
		"pnpm install --node-options=x", "tsc -b", "tsc --watch", "tsc -w", "tsc --build",
		// 8: assignments that change which code runs
		"GOFLAGS=-x go test", "GOROOT=/x go test", "LD_PRELOAD=x go test", "DYLD_INSERT_LIBRARIES=x go test",
		"PATH=/x go test", "AVIARY_X=1 go test", "BASH_ENV=x go test", "ENV=x go test", "IFS=x go test",
		"env PATH=/x go test", "env LD_PRELOAD=x go test", "PYTEST_ADDOPTS=-px pytest",
		"npm_config_script_shell=x pnpm install",
	} {
		if got, ok := Rewrite(c); ok {
			t.Errorf("%q rewritten to %q", c, got)
		}
	}
	// Parse refuses $'...' and $"..." too, so the post hook gives the generic pass only.
	if _, _, ok := Parse("grep $'a' x"); ok {
		t.Error("Parse read an ANSI-C quote")
	}
	// Commit with a message that holds an e is fine.
	if _, ok := Rewrite("git commit -m 'fixed the edge'"); !ok {
		t.Error("git commit -m refused")
	}
}

// Stdout and stderr in one file keep their order and are sifted as one text.
func TestRunCombinedOutputKeepsOrder(t *testing.T) {
	var seen Input
	f, err := os.Create(filepath.Join(t.TempDir(), "out"))
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = f.Close() }()
	code := Run([]string{"--", "sh", "-c", "echo 1; echo 2 >&2; echo 3; echo 4 >&2"}, RunOptions{
		Stdin: strings.NewReader(""), Stdout: f, Stderr: f, Engine: func(in Input, _ Level) Result {
			seen = in
			return Result{Stdout: in.Stdout, Stderr: in.Stderr}
		},
	})
	data, _ := os.ReadFile(f.Name())
	if code != 0 || string(data) != "1\n2\n3\n4\n" || seen.Stdout != "1\n2\n3\n4\n" || seen.Stderr != "" {
		t.Fatalf("%d %q, engine got %q %q", code, data, seen.Stdout, seen.Stderr)
	}
	// The same buffer for both counts too.
	var buf bytes.Buffer
	Run([]string{"--", "sh", "-c", "echo a; echo b >&2; echo c"}, RunOptions{Stdin: strings.NewReader(""), Stdout: &buf, Stderr: &buf})
	if buf.String() != "a\nb\nc\n" {
		t.Fatalf("buffer %q", buf.String())
	}
}

// A background child that keeps the pipe open: the result is printed after the wait,
// late output follows raw until the pipe closes.
func TestRunLateOutputFollowsRaw(t *testing.T) {
	ready := filepath.Join(t.TempDir(), "printed")
	var out bytes.Buffer
	o := RunOptions{Stdin: strings.NewReader(""), Stdout: &out, Stderr: &bytes.Buffer{}}
	waits := 0
	o.After = func(d time.Duration) <-chan time.Time {
		waits++
		if d == runWaitDelay {
			return fired() // the pipe is still open: print now
		}
		return nil // the late limit never comes: wait for the pipe
	}
	// The child's late line comes only after the result was printed (the engine marks it).
	o.Engine = func(in Input, _ Level) Result {
		_ = os.WriteFile(ready, nil, 0o600)
		return Result{Stdout: in.Stdout}
	}
	code := Run([]string{"--", "sh", "-c", "(i=0; until [ -e " + ready + " ] || [ $i -ge 1200 ]; do i=$((i+1)); sleep 0.05; done; echo late) & echo early; exit 3"}, o)
	if code != 3 || out.String() != "early\nlate\n" {
		t.Fatalf("%d %q", code, out.String())
	}
}

// The late output is passed on for a bounded time; then run ends with the status.
func TestRunLateLimitEnds(t *testing.T) {
	var out bytes.Buffer
	o := RunOptions{Stdin: strings.NewReader(""), Stdout: &out, Stderr: &bytes.Buffer{},
		After: func(time.Duration) <-chan time.Time { return fired() }}
	if code := Run([]string{"--", "sh", "-c", "sleep 30 & echo early; exit 4"}, o); code != 4 || out.String() != "early\n" {
		t.Fatalf("%d %q", code, out.String())
	}
}

// A long command gets one line on stderr naming a spool with the output so far; the
// spool is 0600, in the store, and removed at the end.
func TestRunSpoolsALongCommand(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "aviary-sift")
	var out, errOut bytes.Buffer
	o := RunOptions{Dir: dir, Stdin: strings.NewReader(""), Stdout: &out, Stderr: &errOut,
		SpoolAfter: fired, Engine: func(in Input, _ Level) Result { return Result{} }}
	// The loop is bounded so that a missing spool fails the test instead of holding it.
	script := `echo first; i=0; until grep -q first "$D"/.spool-* 2>/dev/null || [ $i -ge 4000 ]; do sleep 0.05; i=$((i+1)); done; ` +
		`ls -l "$D"/.spool-* | cut -c1-10; echo seen`
	t.Setenv("D", dir)
	code := Run([]string{"--", "sh", "-c", script}, o)
	if code != 0 || out.String() != "first\n-rw-------\nseen\n" {
		t.Fatalf("%d %q", code, out.String())
	}
	lines := strings.Split(strings.TrimSpace(errOut.String()), "\n")
	if len(lines) != 1 || !strings.Contains(lines[0], "The output so far: "+dir+"/.spool-") {
		t.Fatalf("stderr %q", errOut.String())
	}
	if names, _ := filepath.Glob(filepath.Join(dir, ".spool-*")); len(names) != 0 {
		t.Fatal("the spool was not removed")
	}
	// No store: no spool and no line.
	errOut.Reset()
	o.Dir = ""
	Run([]string{"--", "sh", "-c", "echo x"}, o)
	if errOut.Len() != 0 {
		t.Fatalf("stderr %q", errOut.String())
	}
}

// Negative: a link in the store's place gives no spool, and nothing is written through it.
func TestRunSpoolNotThroughALink(t *testing.T) {
	base := t.TempDir()
	target := t.TempDir()
	dir := filepath.Join(base, "aviary-sift")
	if err := os.Symlink(target, dir); err != nil {
		t.Fatal(err)
	}
	var errOut bytes.Buffer
	Run([]string{"--", "sh", "-c", "echo x"}, RunOptions{Dir: dir, Stdin: strings.NewReader(""), Stdout: &bytes.Buffer{}, Stderr: &errOut, SpoolAfter: fired})
	if names, _ := os.ReadDir(target); len(names) != 0 || strings.Contains(errOut.String(), "spool") {
		t.Fatalf("spool through a link: %v %q", names, errOut.String())
	}
}

// A spool left by a run that died is pruned with the store.
func TestStorePrunesOldSpools(t *testing.T) {
	s := testStore(t)
	if _, _, err := s.Put("x"); err != nil {
		t.Fatal(err)
	}
	old := filepath.Join(s.Dir, spoolPrefix+"deadrun")
	_ = os.WriteFile(old, []byte("out"), 0o600)
	when := time.Date(2026, 12, 21, 0, 0, 0, 0, time.UTC)
	_ = os.Chtimes(old, when, when)
	if _, _, err := s.Put("y"); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat(old); !os.IsNotExist(err) {
		t.Fatal("old spool stays")
	}
	s.RemoveSpool("../x") // any other name is left alone
}

// A file the kernel does not run runs with /bin/sh, as the shell does.
func TestRunNoShebangRunsWithSh(t *testing.T) {
	p := filepath.Join(t.TempDir(), "script")
	_ = os.WriteFile(p, []byte("echo from script \"$1\"\nexit 6\n"), 0o755)
	code, out, _ := runIt(t, RunOptions{}, "--", p, "arg")
	if code != 6 || out != "from script arg\n" {
		t.Fatalf("%d %q", code, out)
	}
}

// The program shares run's process group, so a kill of the group reaches it.
func TestRunSharesTheProcessGroup(t *testing.T) {
	_, out, _ := runIt(t, RunOptions{}, "--", "sh", "-c", "ps -o pgid= -p $$")
	if strings.TrimSpace(out) != strconv.Itoa(syscall.Getpgrp()) {
		t.Fatalf("pgid %q, ours %d", out, syscall.Getpgrp())
	}
}
