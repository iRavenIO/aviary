package run

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"sync"
	"testing"
	"time"
)

// fakeUser records the commands of a UserManager and answers Exists from a
// set that a command can change.
type fakeUser struct {
	mu        sync.Mutex
	calls     []string
	deadlines []time.Duration
	exists    map[string]bool
	onRun     func(args []string) // changes exists
	fail      error
	logs      []string
}

func (f *fakeUser) run(ctx context.Context, path string, args ...string) ([]byte, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, path+" "+strings.Join(args, " "))
	if d, ok := ctx.Deadline(); ok {
		f.deadlines = append(f.deadlines, time.Until(d))
	}
	if f.onRun != nil {
		f.onRun(args)
	}
	if f.fail != nil {
		return []byte("Failed to connect to bus"), f.fail
	}
	return nil, nil
}

func (f *fakeUser) has(path string) bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.exists[path]
}

func (f *fakeUser) manager() UserManager {
	return UserManager{
		Podman: "/usr/bin/podman", Systemctl: "/usr/bin/systemctl", RunUserDir: "/run/user",
		Run: f.run, Exists: f.has,
		SocketWait: 50 * time.Millisecond, Poll: 5 * time.Millisecond,
		Log: func(format string, args ...any) {
			f.logs = append(f.logs, fmt.Sprintf(format, args...))
		},
	}
}

const testSock = "/run/user/1000/podman/podman.sock"

func TestUserManagerStartsUserServiceFirst(t *testing.T) {
	f := &fakeUser{exists: map[string]bool{"/usr/bin/podman": true}}
	f.onRun = func(args []string) {
		if args[0] == "start" {
			f.exists[testSock] = true // socket activation from podman.socket
		}
	}
	f.manager().Ensure(1000, "agent")
	want := []string{"/usr/bin/systemctl start user@1000.service"}
	if strings.Join(f.calls, "|") != strings.Join(want, "|") {
		t.Fatalf("calls %q, want %q", f.calls, want)
	}
	if len(f.logs) != 0 {
		t.Fatalf("logs %q", f.logs)
	}
}

func TestUserManagerStartsSocketWhenItDoesNotAppear(t *testing.T) {
	f := &fakeUser{exists: map[string]bool{"/usr/bin/podman": true}}
	f.onRun = func(args []string) {
		if args[len(args)-1] == "podman.socket" {
			f.exists[testSock] = true
		}
	}
	f.manager().Ensure(1000, "agent")
	want := []string{
		"/usr/bin/systemctl start user@1000.service",
		"/usr/bin/systemctl --machine=agent@ --user start podman.socket",
	}
	if strings.Join(f.calls, "|") != strings.Join(want, "|") {
		t.Fatalf("calls %q, want %q", f.calls, want)
	}
	if len(f.logs) != 0 {
		t.Fatalf("logs %q", f.logs)
	}
}

func TestUserManagerCommandsAreBounded(t *testing.T) {
	f := &fakeUser{exists: map[string]bool{"/usr/bin/podman": true}}
	m := f.manager()
	m.CommandWait = 0 // the default
	m.Ensure(1000, "agent")
	if len(f.deadlines) != 2 {
		t.Fatalf("deadlines %v", f.deadlines)
	}
	for _, d := range f.deadlines {
		if d <= 0 || d > UserManagerCommandWait {
			t.Fatalf("deadline %v, want within %v", d, UserManagerCommandWait)
		}
	}
	if UserManagerCommandWait != 10*time.Second || UserManagerSocketWait != 5*time.Second {
		t.Fatalf("waits %v %v", UserManagerCommandWait, UserManagerSocketWait)
	}
}

func TestUserManagerFailureIsLoggedNotFatal(t *testing.T) {
	f := &fakeUser{exists: map[string]bool{"/usr/bin/podman": true}, fail: errors.New("exit status 1")}
	f.manager().Ensure(1000, "agent")
	if len(f.calls) != 2 {
		t.Fatalf("calls %q", f.calls)
	}
	all := strings.Join(f.logs, "\n")
	for _, want := range []string{"start user@1000.service: exit status 1", "podman.socket: exit status 1", "did not appear"} {
		if !strings.Contains(all, want) {
			t.Fatalf("logs %q lack %q", all, want)
		}
	}
}

func TestUserManagerNotForRoot(t *testing.T) {
	f := &fakeUser{exists: map[string]bool{"/usr/bin/podman": true}}
	f.manager().Ensure(0, "root")
	if len(f.calls) != 0 {
		t.Fatalf("calls %q", f.calls)
	}
}

func TestUserManagerNotWithoutPodman(t *testing.T) {
	f := &fakeUser{exists: map[string]bool{}}
	f.manager().Ensure(1000, "agent")
	if len(f.calls) != 0 {
		t.Fatalf("calls %q", f.calls)
	}
}

func TestUserManagerRefusesOddUserName(t *testing.T) {
	for _, name := range []string{"", "-x", "a b", "a@b", "a/b", strings.Repeat("a", 33)} {
		f := &fakeUser{exists: map[string]bool{"/usr/bin/podman": true}}
		f.manager().Ensure(1000, name)
		if len(f.calls) != 0 || len(f.logs) != 1 {
			t.Fatalf("%q: calls %q logs %q", name, f.calls, f.logs)
		}
	}
}

// The Runner calls the step with the guest user before it starts the agent.
func TestStartRunsUserManagerBeforeTheAgent(t *testing.T) {
	var e *env
	type call struct {
		uid    int
		name   string
		spawns int
	}
	var got []call
	e = newEnv(t, func(c *Config) {
		c.UserManager = func(uid int, name string) {
			e.spawn.mu.Lock()
			n := len(e.spawn.specs)
			e.spawn.mu.Unlock()
			got = append(got, call{uid, name, n})
		}
	})
	e.configure(nil, "/bin/sh", "-c", "exit 0")
	if err := e.r.Start(pipes()); err != nil {
		t.Fatal(err)
	}
	conf := testConfigure(e.home)
	want := call{int(conf.GuestUser.UID), conf.GuestUser.Name, 0}
	if len(got) != 1 || got[0] != want {
		t.Fatalf("calls %+v, want [%+v]", got, want)
	}
	if New(Config{}).cfg.UserManager == nil {
		t.Fatal("no default user manager step")
	}
}
