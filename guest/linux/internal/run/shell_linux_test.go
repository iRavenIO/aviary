//go:build linux

package run

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/agent/agenttest"
	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// linuxShellSpawner starts the real /bin/bash -l on the real pty. As a user
// that is not root it drops the user switch, which needs root.
type linuxShellSpawner struct{}

func (linuxShellSpawner) Start(s Spec) (Process, error) {
	if os.Getuid() != 0 {
		s.Cred = nil
	}
	return ExecSpawner{}.Start(s)
}

func newLinuxShellEnv(t *testing.T) (*Runner, string) {
	t.Helper()
	if _, err := os.Stat(ShellProgram); err != nil {
		t.Skip("no /bin/bash")
	}
	root := t.TempDir()
	r := New(Config{
		Host:            &fakeHost{base: t.TempDir()},
		Terminals:       ptys{},
		Spawner:         linuxShellSpawner{},
		Flush:           &fakeFlush{},
		UserManager:     func(int, string) {},
		GroupFile:       filepath.Join(t.TempDir(), "group"),
		Log:             func(f string, a ...any) { t.Logf(f, a...) },
		ShellHangupWait: 500 * time.Millisecond,
	})
	t.Cleanup(r.Stop)
	m := testConfigure(t.TempDir())
	m.MountPath = root
	m.WorkingFolder = root
	if err := r.Configure(m); err != nil {
		t.Fatal(err)
	}
	return r, root
}

// Security, on Linux with a real pty: the shell holds its own pty on 0, 1
// and 2 (and bash's own copy of it) and nothing else of the guest, even a
// descriptor left inheritable by mistake.
func TestRealShellHoldsOnlyItsOwnDescriptors(t *testing.T) {
	r, _ := newLinuxShellEnv(t)
	leak, err := os.Open("/dev/null")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = leak.Close() }()
	rc, err := leak.SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	var leakFD int
	_ = rc.Control(func(fd uintptr) {
		leakFD = int(fd)
		_, _, _ = syscall.Syscall(syscall.SYS_FCNTL, fd, syscall.F_SETFD, 0)
	})

	guestEnd, hostEnd, err := agenttest.Pair()
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = hostEnd.Close() }()
	go r.Shell(context.Background(), guestEnd)
	send := func(m proto.TerminalFrame) {
		b, _ := proto.MarshalTerminalFrame(m, proto.ToGuest)
		if _, err := hostEnd.Write(b); err != nil {
			t.Fatal(err)
		}
	}
	send(proto.TerminalResize{Rows: 24, Columns: 80})
	send(proto.TerminalData{Bytes: []byte(`printf 'FDS '; ls /proc/$$/fd | tr '\n' ' '; echo END; exit 7` + "\n")})

	_ = hostEnd.SetReadDeadline(time.Now().Add(wait))
	rd := proto.NewTerminalReader(hostEnd)
	var out strings.Builder
	var exit *proto.TerminalExit
	for exit == nil {
		f, err := rd.ReadFrame()
		if err != nil {
			t.Fatalf("%v; output %q", err, out.String())
		}
		m, err := proto.DecodeTerminalFrame(f, proto.FromGuest)
		if err != nil {
			t.Fatal(err)
		}
		switch m := m.(type) {
		case proto.TerminalData:
			out.Write(m.Bytes)
		case proto.TerminalExit:
			exit = &m
		}
	}
	if exit.Code != 7 {
		t.Fatalf("exit %+v", exit)
	}
	text := out.String()
	i := strings.LastIndex(text, "FDS ")
	j := strings.LastIndex(text, "END")
	if i < 0 || j < i {
		t.Fatalf("output %q", text)
	}
	for _, f := range strings.Fields(text[i+4 : j]) {
		n, err := strconv.Atoi(f)
		if err != nil {
			t.Fatalf("output %q", text)
		}
		if n > 2 && n != 255 {
			t.Fatalf("the shell holds descriptor %d (the leak was %d): %q", n, leakFD, text)
		}
	}
}

// On Linux with real processes: a child that ignores SIGHUP is killed
// ShellHangupWait after the host closed the connection.
func TestRealShellChildThatIgnoresHangupIsKilled(t *testing.T) {
	r, root := newLinuxShellEnv(t)
	pidFile := filepath.Join(root, "child.pid")
	guestEnd, hostEnd, err := agenttest.Pair()
	if err != nil {
		t.Fatal(err)
	}
	served := make(chan struct{})
	go func() {
		defer close(served)
		r.Shell(context.Background(), guestEnd)
	}()
	b, _ := proto.MarshalTerminalFrame(proto.TerminalResize{Rows: 24, Columns: 80}, proto.ToGuest)
	_, _ = hostEnd.Write(b)
	cmd := fmt.Sprintf("(trap '' HUP; sleep 60) & echo $! > %s\n", pidFile)
	b, _ = proto.MarshalTerminalFrame(proto.TerminalData{Bytes: []byte(cmd)}, proto.ToGuest)
	_, _ = hostEnd.Write(b)
	var pid int
	deadline := time.Now().Add(wait)
	for pid == 0 {
		if time.Now().After(deadline) {
			t.Fatal("no child pid")
		}
		if data, err := os.ReadFile(pidFile); err == nil {
			pid, _ = strconv.Atoi(strings.TrimSpace(string(data)))
		}
		time.Sleep(20 * time.Millisecond)
	}
	_ = hostEnd.Close()
	<-served
	deadline = time.Now().Add(wait)
	for syscall.Kill(pid, 0) == nil {
		if stat, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid)); err == nil && strings.Contains(string(stat), ") Z ") {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("the child %d still runs", pid)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// Security: WaitExited sees the end but leaves a zombie, so the pid and the
// session id stay taken until Wait collects them.
func TestWaitExitedLeavesTheNumberTaken(t *testing.T) {
	p, err := ExecSpawner{}.Start(Spec{Path: "/bin/sh", Argv: []string{"/bin/sh", "-c", "exit 4"}})
	if err != nil {
		t.Fatal(err)
	}
	w, ok := p.(exitWaiter)
	if !ok {
		t.Fatal("the real process cannot wait without collecting")
	}
	if err := w.WaitExited(); err != nil {
		t.Fatal(err)
	}
	b, err := os.ReadFile(filepath.Join("/proc", strconv.Itoa(p.Pid()), "stat"))
	if err != nil {
		t.Fatalf("the pid was collected: %v", err)
	}
	line := string(b)
	if f := strings.Fields(line[strings.LastIndexByte(line, ')')+1:]); len(f) == 0 || f[0] != "Z" {
		t.Fatalf("not a zombie: %q", line)
	}
	if st, err := p.Wait(); err != nil || st.Code != 4 {
		t.Fatalf("wait %+v %v", st, err)
	}
}

// Security: a process that is not in the session is never signalled, even
// when the listing named it.
func TestSignalMemberChecksTheSession(t *testing.T) {
	p, err := ExecSpawner{}.Start(Spec{Path: "/bin/sleep", Argv: []string{"sleep", "30"}})
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = syscall.Kill(p.Pid(), syscall.SIGKILL); _, _ = p.Wait() }()
	if err := signalMember("/proc", p.Pid(), p.Pid()+1, syscall.SIGKILL); err != nil {
		t.Fatal(err)
	}
	time.Sleep(100 * time.Millisecond)
	if err := syscall.Kill(p.Pid(), 0); err != nil {
		t.Fatalf("a process of another session was signalled: %v", err)
	}
	if err := signalMember("/proc", p.Pid(), p.Pid(), syscall.SIGKILL); err != nil {
		t.Fatal(err)
	}
	if st, _ := p.Wait(); st.Signal != int(syscall.SIGKILL) {
		t.Fatalf("the member was not signalled: %+v", st)
	}
}
