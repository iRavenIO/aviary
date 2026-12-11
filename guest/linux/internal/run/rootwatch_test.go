package run

import (
	"context"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// fakeProcs is a process table a test changes while the watcher reads it.
type fakeProcs struct {
	mu    sync.Mutex
	procs []RootProc
}

func (f *fakeProcs) list() ([]RootProc, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]RootProc(nil), f.procs...), nil
}

func (f *fakeProcs) set(p ...RootProc) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.procs = p
}

var echoArgv = []string{"/bin/echo", "install", "-y", "jq"}

// watchRunner is rootRunner with a fake process table and the given poll.
func watchRunner(t *testing.T, poll time.Duration, procs *fakeProcs, before ...RootProc) (*Runner, string, string) {
	t.Helper()
	procs.set(before...)
	path := grantDir(t)
	r, sock := accessRunner(t, Config{
		RootGrantPath: path, RootGrantAfter: (&fakeClock{}).after, RootGrantProcs: procs.list, RootGrantPoll: poll,
	}, nil)
	r.OnAccessRequest(func(_ context.Context, _ proto.AccessRequest) (bool, string) {
		return true, proto.AccessGrantOnce
	})
	return r, sock, path
}

// Re-review R-S1, negative: once is one run. When the allowed command starts
// as root, the rule goes at once, so the agent cannot run it a second time
// in the minute that follows.
func TestRootOnceIsRemovedWhenTheCommandStarts(t *testing.T) {
	procs := &fakeProcs{}
	_, sock, path := watchRunner(t, time.Millisecond, procs)
	if got := askAccess(t, sock, []byte(rootLine)); got != "allowed\n" {
		t.Fatalf("answer %q", got)
	}
	assertGrantFile(t, onceFile(path, 1), rootRule)
	procs.set(
		RootProc{PID: 40, PPID: 1, RUID: 1000, EUID: 0, Start: 7, Argv: append([]string{"/usr/bin/sudo", "-n"}, echoArgv...)},
		RootProc{PID: 41, PPID: 40, RUID: 0, EUID: 0, Start: 8, Argv: echoArgv},
	)
	// Load-independent: wait as long as it takes, the test fails only if
	// the rule stays.
	for end := time.Now().Add(30 * time.Second); time.Now().Before(end); time.Sleep(time.Millisecond) {
		if _, err := os.Lstat(onceFile(path, 1)); os.IsNotExist(err) {
			assertNoGrants(t, path)
			return
		}
	}
	t.Fatal("the rule of a grant once stayed after its command started")
}

// Negative: processes that do not show the allowed command starting keep the
// rule, so the person's run is not lost.
func TestRootOnceStaysUntilItsCommandStarts(t *testing.T) {
	procs := &fakeProcs{}
	old := RootProc{PID: 9, PPID: 1, Start: 1, Argv: echoArgv}
	r, sock, path := watchRunner(t, time.Hour, procs, old)
	askAccess(t, sock, []byte(rootLine))
	g := onlyOnce(t, r)
	procs.set(
		old, // there before the grant
		RootProc{PID: 20, PPID: 1, RUID: 1000, EUID: 1000, Start: 3, Argv: echoArgv},            // not root
		RootProc{PID: 21, PPID: 1, Start: 3, Argv: []string{"/bin/echo", "install", "-y", "x"}}, // other words
		RootProc{PID: 22, PPID: 1, RUID: 1000, EUID: 0, Start: 3, Argv: []string{"sudo", "/bin/echo", "x"}},
		RootProc{PID: 23, PPID: 22, Start: 4, Argv: []string{"/bin/echo", "x"}}, // child of another sudo
	)
	if g.r.scanOnce(g.n, g.o) {
		t.Fatal("the rule went before its command started")
	}
	assertGrantFile(t, onceFile(path, 1), rootRule)
}

// The three signs that sudo has started the command.
func TestOnceWatchSigns(t *testing.T) {
	sudo := RootProc{PID: 30, PPID: 1, RUID: 1000, EUID: 0, Start: 5, Argv: append([]string{"/usr/bin/sudo"}, echoArgv...)}
	for name, steps := range map[string][][]RootProc{
		"root process by base name": {{{PID: 31, PPID: 2, Start: 6, Argv: []string{"echo", "install", "-y", "jq"}}}},
		"child of the sudo":         {{sudo}, {sudo, {PID: 32, PPID: 30, RUID: 1000, EUID: 0, Start: 6, Argv: []string{"sudo"}}}},
		"the sudo ended":            {{sudo}, {}},
		"the sudo ran it in place":  {{sudo}, {{PID: 30, PPID: 1, Start: 5, Argv: []string{"/bin/sh", "/usr/local/bin/x"}}}},
	} {
		w := newOnceWatch(echoArgv, nil)
		for i, procs := range steps {
			got := w.started(procs)
			if want := i == len(steps)-1; got != want {
				t.Errorf("%s: step %d: started %v", name, i, got)
			}
		}
	}
	// A pid used again by a new process is a new process.
	w := newOnceWatch(echoArgv, []RootProc{{PID: 31, Start: 1, Argv: echoArgv}})
	if !w.started([]RootProc{{PID: 31, Start: 2, Argv: echoArgv}}) {
		t.Error("a reused pid was taken for the old process")
	}
}

type onceHandle struct {
	r *rootGrants
	n int
	o *onceGrant
}

// onlyOnce finds the one open grant once of r.
func onlyOnce(t *testing.T, r *Runner) onceHandle {
	t.Helper()
	r.mu.Lock()
	g := r.access.roots
	r.mu.Unlock()
	g.mu.Lock()
	defer g.mu.Unlock()
	if len(g.once) != 1 {
		t.Fatalf("%d grants once", len(g.once))
	}
	for n, o := range g.once {
		return onceHandle{g, n, o}
	}
	panic("unreachable")
}

func TestReadProcs(t *testing.T) {
	root := t.TempDir()
	write := func(pid, name, content string) {
		dir := filepath.Join(root, pid)
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, name), []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write("41", "status", "Name:\tx\nPPid:\t40\nUid:\t0\t0\t0\t0\n")
	write("41", "stat", "41 (a) b (c) S 40 41 41 0 -1 4194560 1 0 0 0 0 0 0 0 20 0 1 0 12345 1 1\n")
	write("41", "cmdline", "/bin/echo\x00install\x00-y\x00jq\x00")
	write("42", "status", "Name:\tbroken\n")
	write("self", "status", "PPid:\t1\nUid:\t0\t0\t0\t0\n")
	procs, err := readProcs(root)
	if err != nil || len(procs) != 1 {
		t.Fatalf("%+v, %v", procs, err)
	}
	p := procs[0]
	if p.PID != 41 || p.PPID != 40 || p.RUID != 0 || p.EUID != 0 || p.Start != 12345 || !runsCommand(p.Argv, echoArgv) {
		t.Fatalf("%+v", p)
	}
}

// Re-review R-S1: the request says when allowing the command once gives the
// agent full root.
func TestGivesFullRoot(t *testing.T) {
	uid, gid := uint32(os.Getuid()), uint32(os.Getgid())
	mine := filepath.Join(t.TempDir(), "build.sh")
	if err := os.WriteFile(mine, nil, 0o644); err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct {
		argv []string
		want bool
	}{
		{echoArgv, false},
		{[]string{"/bin/echo", "/bin/sh"}, false},
		{[]string{"/bin/echo", "/bin/no-such-file"}, false},
		{[]string{"/bin/echo", "a=b"}, false},
		{[]string{"/usr/bin/find", "/etc", "-name", "x"}, false},
		{[]string{"/bin/bash", "-c", "true"}, true},
		{[]string{"/bin/sh"}, true},
		{[]string{"/usr/bin/python3.12", "-V"}, true},
		{[]string{"/usr/bin/perl"}, true},
		{[]string{"/usr/bin/env", "true"}, true},
		{[]string{"/usr/bin/xargs"}, true},
		{[]string{"/usr/bin/make", "install"}, true},
		{[]string{"/usr/bin/find", "/etc", "-exec", "x", ";"}, true},
		{[]string{"/bin/echo", mine}, true},
		{[]string{"/bin/echo", filepath.Join(filepath.Dir(mine), "new")}, true},
		{[]string{"/bin/echo", "--file=" + mine}, true},
		{[]string{"/bin/echo", "-f" + mine}, true},
		{[]string{"/bin/echo", "./x"}, true},
		{[]string{"/bin/echo", "/private/tmp/aviary-no-such-file"}, true},
	} {
		if got := givesFullRoot(c.argv, uid, gid); got != c.want {
			t.Errorf("%q: %v, want %v", c.argv, got, c.want)
		}
	}
}

// The flag reaches the host for a shell, not for a plain command.
func TestRootFullRootFlagIsSent(t *testing.T) {
	_, sock, _, _, seen := rootRunner(t, false, "")
	askAccess(t, sock, []byte(rootLine))
	if req := <-seen; req.FullRoot {
		t.Fatalf("plain command flagged: %+v", req)
	}
	askAccess(t, sock, []byte(`{"kind":"root","target":"root","argv":["/bin/sh","x"]}`+"\n"))
	if req := <-seen; !req.FullRoot {
		t.Fatalf("shell not flagged: %+v", req)
	}
}

// Re-review R-N2, negative: a combining mark or a look-alike letter is shown
// escaped, never drawn over the quotes.
func TestRootShownTextEscapesNonASCII(t *testing.T) {
	c, err := parseRootCommand([]string{"/bin/echo", "café", "á", "аpt"}, rootOwners())
	if err != nil {
		t.Fatal(err)
	}
	if want := `/bin/echo 'caf\u{E9}' 'a\u{301}' '\u{430}pt'`; c.shown != want {
		t.Fatalf("shown %q, want %q", c.shown, want)
	}
	if c.rule != "agent ALL=(root) NOPASSWD: /bin/echo café á аpt\n" {
		t.Fatalf("rule %q", c.rule)
	}
}
