package run

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/iRavenIO/aviary/guest/linux/internal/agent/agenttest"
	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

const wait = 10 * time.Second

// testSpawner starts real processes with ExecSpawner, but without the user
// switch (the tests do not run as root) and without a controlling terminal
// (the fake pty is a socket pair). It records what it was asked to start.
type testSpawner struct {
	mu    sync.Mutex
	specs []Spec
}

func (s *testSpawner) Start(spec Spec) (Process, error) {
	s.mu.Lock()
	s.specs = append(s.specs, spec)
	s.mu.Unlock()
	spec.Cred = nil
	spec.Setctty = false
	return ExecSpawner{}.Start(spec)
}

func (s *testSpawner) last() Spec {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.specs[len(s.specs)-1]
}

// fakeTerminals makes the pty a socket pair: the master is the end the runner
// reads and writes, the slave the end the agent gets.
type fakeTerminals struct {
	mu         sync.Mutex
	opened     [][4]int // rows, columns, uid, gid
	resizes    [][2]uint16
	foreground func() (int, error)
}

func (f *fakeTerminals) Open(rows, columns uint16, uid, gid int) (*os.File, *os.File, error) {
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err != nil {
		return nil, nil, err
	}
	for _, fd := range fds {
		syscall.CloseOnExec(fd)
	}
	// A master in non-blocking mode joins Go's poller, so closing it ends a
	// read, as a real pty master does.
	if err := syscall.SetNonblock(fds[0], true); err != nil {
		return nil, nil, err
	}
	f.mu.Lock()
	f.opened = append(f.opened, [4]int{int(rows), int(columns), uid, gid})
	f.mu.Unlock()
	return os.NewFile(uintptr(fds[0]), "master"), os.NewFile(uintptr(fds[1]), "slave"), nil
}

func (f *fakeTerminals) Resize(_ *os.File, rows, columns uint16) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.resizes = append(f.resizes, [2]uint16{rows, columns})
	return nil
}

func (f *fakeTerminals) Foreground(*os.File) (int, error) {
	f.mu.Lock()
	fn := f.foreground
	f.mu.Unlock()
	if fn == nil {
		return 0, errors.New("no foreground")
	}
	return fn()
}

type env struct {
	t      *testing.T
	r      *Runner
	spawn  *testSpawner
	terms  *fakeTerminals
	home   string
	root   string
	exited chan proto.AgentExited
	kills  *killLog
}

// killLog records the signals sent to groups. With deliver set they are also
// sent; KILL always is, so no test leaves a process behind.
type killLog struct {
	mu      sync.Mutex
	calls   [][2]int
	deliver bool
}

func (k *killLog) kill(pgid int, sig syscall.Signal) error {
	k.mu.Lock()
	k.calls = append(k.calls, [2]int{pgid, int(sig)})
	deliver := k.deliver
	k.mu.Unlock()
	if deliver || sig == syscall.SIGKILL {
		return syscall.Kill(-pgid, sig)
	}
	return nil
}

func (k *killLog) list() [][2]int {
	k.mu.Lock()
	defer k.mu.Unlock()
	return append([][2]int(nil), k.calls...)
}

func newEnv(t *testing.T, edit func(*Config)) *env {
	t.Helper()
	e := &env{
		t: t, spawn: &testSpawner{}, terms: &fakeTerminals{},
		home: t.TempDir(), root: t.TempDir(),
		exited: make(chan proto.AgentExited, 4),
		kills:  &killLog{deliver: true},
	}
	cfg := Config{
		Host:      &fakeHost{base: t.TempDir()},
		Terminals: e.terms,
		Spawner:   e.spawn,
		Kill:      e.kills.kill,
		// The real flush would stop every process of the user who runs the test.
		Flush: &fakeFlush{},
		// The real one starts services with systemctl where Podman is installed.
		UserManager: func(int, string) {},
		GroupFile:   filepath.Join(t.TempDir(), "group"),
		Log:         func(f string, a ...any) { t.Logf(f, a...) },
		DrainWait:   5 * time.Second,
		ExitWait:    5 * time.Second,
	}
	if edit != nil {
		edit(&cfg)
	}
	e.r = New(cfg)
	e.r.OnExit(func(x proto.AgentExited) { e.exited <- x })
	t.Cleanup(func() { e.r.Stop() })
	return e
}

// configure configures the runner for a program and its arguments.
func (e *env) configure(edit func(*proto.ConfigureRun), argv ...string) {
	e.t.Helper()
	m := testConfigure(e.home)
	m.MountPath = e.root
	m.WorkingFolder = e.root
	m.Argv = argv
	if edit != nil {
		edit(&m)
	}
	if err := e.r.Configure(m); err != nil {
		e.t.Fatal(err)
	}
}

func startMsg(stdin, stdout, stderr string) proto.StartAgent {
	return proto.StartAgent{Columns: 100, Rows: 30, Term: "xterm-256color", Stdin: stdin, Stdout: stdout, Stderr: stderr}
}

func pipes() proto.StartAgent {
	return startMsg(proto.AgentStreamPipe, proto.AgentStreamPipe, proto.AgentStreamPipe)
}

func ttys() proto.StartAgent {
	return startMsg(proto.AgentStreamTTY, proto.AgentStreamTTY, proto.AgentStreamTTY)
}

// recConn records every byte written to it.
type recConn struct {
	net.Conn
	mu  sync.Mutex
	buf bytes.Buffer
}

func (c *recConn) Write(p []byte) (int, error) {
	n, err := c.Conn.Write(p)
	c.mu.Lock()
	c.buf.Write(p[:n])
	c.mu.Unlock()
	return n, err
}

func (c *recConn) written() []byte {
	c.mu.Lock()
	defer c.mu.Unlock()
	return append([]byte(nil), c.buf.Bytes()...)
}

// hostTerminal is the host's end of the terminal channel.
type hostTerminal struct {
	t      *testing.T
	conn   net.Conn // the host's end
	guest  *recConn // the guest's end
	frames chan proto.TerminalFrame
	done   chan struct{}
	served chan struct{}
}

// connect attaches a new host connection to the runner.
func (e *env) connect() *hostTerminal {
	e.t.Helper()
	guestEnd, hostEnd, err := agenttest.Pair()
	if err != nil {
		e.t.Fatal(err)
	}
	h := &hostTerminal{
		t: e.t, conn: hostEnd, guest: &recConn{Conn: guestEnd},
		frames: make(chan proto.TerminalFrame, 4096), done: make(chan struct{}), served: make(chan struct{}),
	}
	go func() {
		defer close(h.served)
		e.r.Terminal(context.Background(), h.guest)
	}()
	go func() {
		defer close(h.done)
		rd := proto.NewTerminalReader(hostEnd)
		for {
			f, err := rd.ReadFrame()
			if err != nil {
				return
			}
			m, err := proto.DecodeTerminalFrame(f, proto.FromGuest)
			if err != nil {
				e.t.Errorf("the guest sent a bad frame: %v", err)
				return
			}
			h.frames <- m
		}
	}()
	e.t.Cleanup(func() { _ = hostEnd.Close(); _ = guestEnd.Close() })
	return h
}

func (h *hostTerminal) send(m proto.TerminalFrame) {
	h.t.Helper()
	b, err := proto.MarshalTerminalFrame(m, proto.ToGuest)
	if err != nil {
		h.t.Fatal(err)
	}
	if _, err := h.conn.Write(b); err != nil {
		h.t.Fatal(err)
	}
}

// collect reads frames until the exit frame and returns all of them.
func (h *hostTerminal) collect() []proto.TerminalFrame {
	h.t.Helper()
	var all []proto.TerminalFrame
	timeout := time.After(wait)
	for {
		select {
		case f := <-h.frames:
			all = append(all, f)
			if _, ok := f.(proto.TerminalExit); ok {
				return all
			}
		case <-timeout:
			h.t.Fatalf("no exit frame; got %d frames: %s", len(all), describe(all))
		}
	}
}

// until reads frames until the data so far holds text.
func (h *hostTerminal) until(text string) string {
	h.t.Helper()
	var got strings.Builder
	timeout := time.After(wait)
	for !strings.Contains(got.String(), text) {
		select {
		case f := <-h.frames:
			switch f := f.(type) {
			case proto.TerminalData:
				got.Write(f.Bytes)
			case proto.TerminalExit:
				h.t.Fatalf("the agent ended before %q: %q", text, got.String())
			}
		case <-timeout:
			h.t.Fatalf("no %q in %q", text, got.String())
		}
	}
	return got.String()
}

func describe(frames []proto.TerminalFrame) string {
	var parts []string
	for _, f := range frames {
		switch f := f.(type) {
		case proto.TerminalData:
			parts = append(parts, fmt.Sprintf("data(%d)", len(f.Bytes)))
		case proto.TerminalStderr:
			parts = append(parts, fmt.Sprintf("stderr(%d)", len(f.Bytes)))
		case proto.TerminalExit:
			parts = append(parts, fmt.Sprintf("exit(%d,%d)", f.Code, f.Signal))
		default:
			parts = append(parts, fmt.Sprintf("%T", f))
		}
	}
	return strings.Join(parts, " ")
}

func dataOf(frames []proto.TerminalFrame) (data, stderr string, exit proto.TerminalExit) {
	var d, s strings.Builder
	for _, f := range frames {
		switch f := f.(type) {
		case proto.TerminalData:
			d.Write(f.Bytes)
		case proto.TerminalStderr:
			s.Write(f.Bytes)
		case proto.TerminalExit:
			exit = f
		}
	}
	return d.String(), s.String(), exit
}

func (e *env) agentExited() proto.AgentExited {
	e.t.Helper()
	select {
	case x := <-e.exited:
		return x
	case <-time.After(wait):
		e.t.Fatal("no agentExited")
		return proto.AgentExited{}
	}
}

func sh(script string) []string { return []string{"/bin/sh", "-c", script} }

func TestOutputIsHeldUntilTheTerminalConnects(t *testing.T) {
	e := newEnv(t, nil)
	e.configure(nil, sh(`printf out; printf err >&2; exit 7`)...)
	if err := e.r.Start(pipes()); err != nil {
		t.Fatal(err)
	}
	// The agent has ended; nobody listens. Nothing is sent, and agentExited
	// waits for the exit frame, which waits for the host.
	select {
	case x := <-e.exited:
		t.Fatalf("agentExited %+v before the host connected", x)
	case <-time.After(300 * time.Millisecond):
	}
	h := e.connect()
	data, stderr, exit := dataOf(h.collect())
	if data != "out" || stderr != "err" || exit.Code != 7 || exit.Signal != 0 {
		t.Fatalf("data %q stderr %q exit %+v", data, stderr, exit)
	}
	if x := e.agentExited(); x.Code != 7 || x.Signal != 0 {
		t.Fatalf("agentExited %+v", x)
	}
}

// Frame order at exit: all output, then the exit frame, then agentExited. The
// callback checks what was written to the terminal connection when it ran.
func TestFrameOrderAtExit(t *testing.T) {
	var h *hostTerminal
	var seen [][]byte
	e := newEnv(t, nil)
	e.r.OnExit(func(x proto.AgentExited) {
		seen = append(seen, h.guest.written())
		e.exited <- x
	})
	e.configure(nil, sh(`for i in 1 2 3; do printf "line$i\n"; printf "e$i\n" >&2; done`)...)
	h = e.connect()
	if err := e.r.Start(pipes()); err != nil {
		t.Fatal(err)
	}
	e.agentExited()
	if len(seen) != 1 {
		t.Fatalf("agentExited called %d times", len(seen))
	}
	frames, err := proto.DecodeAllTerminal(seen[0])
	if err != nil {
		t.Fatal(err)
	}
	if len(frames) < 2 {
		t.Fatalf("%d frames before agentExited", len(frames))
	}
	for i, f := range frames {
		isExit := f.Type == proto.TerminalTypeExit
		if isExit != (i == len(frames)-1) {
			t.Fatalf("frame %d of %d has type %#x: the exit frame is not last", i, len(frames), f.Type)
		}
	}
	var out, errOut strings.Builder
	for _, f := range frames {
		switch f.Type {
		case proto.TerminalTypeData:
			out.Write(f.Payload)
		case proto.TerminalTypeStderr:
			errOut.Write(f.Payload)
		}
	}
	if out.String() != "line1\nline2\nline3\n" || errOut.String() != "e1\ne2\ne3\n" {
		t.Fatalf("out %q err %q", out.String(), errOut.String())
	}
}

func TestEndOfInputInPipeMode(t *testing.T) {
	e := newEnv(t, nil)
	e.configure(nil, "/bin/cat")
	h := e.connect()
	if err := e.r.Start(pipes()); err != nil {
		t.Fatal(err)
	}
	h.send(proto.TerminalData{Bytes: []byte("abc")})
	h.until("abc")
	// cat ends only when its stdin closes.
	select {
	case x := <-e.exited:
		t.Fatalf("ended before end of input: %+v", x)
	case <-time.After(200 * time.Millisecond):
	}
	h.send(proto.TerminalEndOfInput{})
	_, _, exit := dataOf(h.collect())
	if exit.Code != 0 || exit.Signal != 0 {
		t.Fatalf("exit %+v", exit)
	}
	e.agentExited()
}

// With stdin a terminal, end of input is the byte EOT written to the pty.
func TestEndOfInputOnATerminalIsEOT(t *testing.T) {
	e := newEnv(t, nil)
	// head reads exactly four bytes: "abc" and the EOT.
	e.configure(nil, sh(`head -c 4`)...)
	h := e.connect()
	if err := e.r.Start(ttys()); err != nil {
		t.Fatal(err)
	}
	h.send(proto.TerminalData{Bytes: []byte("abc")})
	h.send(proto.TerminalEndOfInput{})
	data, _, exit := dataOf(h.collect())
	if exit.Code != 0 || data != "abc\x04" {
		t.Fatalf("data %q exit %+v", data, exit)
	}
	e.agentExited()
}

func TestInitialWindowSizeAndResize(t *testing.T) {
	e := newEnv(t, nil)
	e.configure(nil, sh(`cat >/dev/null`)...)
	h := e.connect()
	if err := e.r.Start(ttys()); err != nil {
		t.Fatal(err)
	}
	conf := testConfigure(e.home)
	if got := e.terms.opened; len(got) != 1 || got[0] != [4]int{30, 100, int(conf.GuestUser.UID), int(conf.GuestUser.GID)} {
		t.Fatalf("pty opened as %v", got)
	}
	h.send(proto.TerminalResize{Rows: 50, Columns: 132})
	deadline := time.Now().Add(wait)
	for {
		e.terms.mu.Lock()
		n := len(e.terms.resizes)
		var got [2]uint16
		if n > 0 {
			got = e.terms.resizes[0]
		}
		e.terms.mu.Unlock()
		if n > 0 {
			if got != [2]uint16{50, 132} {
				t.Fatalf("resize %v", got)
			}
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("no resize")
		}
		time.Sleep(10 * time.Millisecond)
	}
	h.send(proto.TerminalEndOfInput{})
	// cat on a socket needs a real end of input; EOT is only a byte here.
	e.r.Stop()
	h.collect()
}

func TestSpecOfTheAgentProcess(t *testing.T) {
	groupFile := filepath.Join(t.TempDir(), "group")
	if err := os.WriteFile(groupFile, []byte("root:x:0:\nagent:x:1000:\nvideo:x:44:agent,other\nstaff:x:50:someone\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	e := newEnv(t, func(c *Config) { c.GroupFile = groupFile })
	e.configure(func(m *proto.ConfigureRun) {
		m.GuestUser = proto.GuestUser{Name: "agent", UID: 1000, GID: 1000, Home: e.home}
		m.Environment = map[string]string{"AN_API_KEY": "placeholder", "PATH": "/opt/x/bin"}
		m.HomeFiles = nil
		m.HomeFiles = []proto.HomeFile{}
	}, "/usr/bin/true")
	// Configure wrote no home files, so uid 1000 is not touched.
	h := e.connect()
	if err := e.r.Start(ttys()); err != nil {
		t.Fatal(err)
	}
	h.collect()
	spec := e.spawn.last()
	if spec.Cred == nil || spec.Cred.UID != 1000 || spec.Cred.GID != 1000 ||
		fmt.Sprint(spec.Cred.Groups) != "[1000 44]" {
		t.Fatalf("credentials %+v", spec.Cred)
	}
	if !spec.Setctty || spec.Ctty != 0 {
		t.Fatalf("setctty %v ctty %d", spec.Setctty, spec.Ctty)
	}
	want := []string{
		"AN_API_KEY=placeholder", "DOCKER_HOST=unix:///run/user/1000/podman/podman.sock",
		"HOME=" + e.home, "LOGNAME=agent", "PATH=/opt/x/bin",
		"SHELL=/bin/bash", "TERM=xterm-256color", "USER=agent", "XDG_RUNTIME_DIR=/run/user/1000",
	}
	if fmt.Sprint(spec.Env) != fmt.Sprint(want) {
		t.Fatalf("environment\n%q\nwant\n%q", spec.Env, want)
	}
	if spec.Dir != e.root {
		t.Fatalf("dir %q", spec.Dir)
	}
}

func TestEnvironmentIsExactlyTheGivenOneAndNothingInherited(t *testing.T) {
	t.Setenv("AVIARY_LEAK", "from the guest")
	e := newEnv(t, nil)
	e.configure(func(m *proto.ConfigureRun) {
		m.Environment = map[string]string{"A": "1", "HOME": "/given/home"}
	}, "/usr/bin/env")
	h := e.connect()
	if err := e.r.Start(pipes()); err != nil {
		t.Fatal(err)
	}
	data, _, exit := dataOf(h.collect())
	if exit.Code != 0 {
		t.Fatalf("exit %+v", exit)
	}
	got := strings.Split(strings.TrimSpace(data), "\n")
	// The test runs the agent as the current user, so the runtime folder uses its uid.
	runtime := fmt.Sprintf("/run/user/%d", os.Getuid())
	want := []string{
		"A=1", "DOCKER_HOST=unix://" + runtime + "/podman/podman.sock", "HOME=/given/home",
		"LOGNAME=agent", "PATH=" + DefaultPath, "SHELL=/bin/bash", "USER=agent",
		"XDG_RUNTIME_DIR=" + runtime,
	}
	if fmt.Sprint(got) != fmt.Sprint(want) {
		t.Fatalf("environment\n%q\nwant\n%q", got, want)
	}
}

func TestTermComesFromTheMessageOnlyWhenATerminalIsUsed(t *testing.T) {
	if got := agentEnvironment(proto.GuestUser{Name: "agent", Home: "/h"}, nil, "xterm", false, false); got["TERM"] != "" {
		t.Errorf("TERM %q without a terminal", got["TERM"])
	}
	if got := agentEnvironment(proto.GuestUser{Name: "agent", Home: "/h"}, nil, "xterm", true, false); got["TERM"] != "xterm" {
		t.Errorf("TERM %q", got["TERM"])
	}
	if got := agentEnvironment(proto.GuestUser{Name: "agent", Home: "/h"}, map[string]string{"TERM": "dumb"}, "xterm", true, false); got["TERM"] != "dumb" {
		t.Errorf("the host's TERM does not win: %q", got["TERM"])
	}
}

func TestWorkingFolderAndBareProgramName(t *testing.T) {
	e := newEnv(t, nil)
	bin := t.TempDir()
	if err := os.WriteFile(filepath.Join(bin, "mytool"), []byte("#!/bin/sh\npwd\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	work := filepath.Join(e.root, "sub")
	if err := os.Mkdir(work, 0o755); err != nil {
		t.Fatal(err)
	}
	e.configure(func(m *proto.ConfigureRun) {
		m.WorkingFolder = work
		m.Environment = map[string]string{"PATH": bin}
	}, "mytool")
	h := e.connect()
	if err := e.r.Start(pipes()); err != nil {
		t.Fatal(err)
	}
	data, _, exit := dataOf(h.collect())
	real, _ := filepath.EvalSymlinks(work)
	got, _ := filepath.EvalSymlinks(strings.TrimSpace(data))
	if exit.Code != 0 || got != real {
		t.Fatalf("pwd %q (%+v), want %q", data, exit, real)
	}
}

func TestProgramNotFoundFailsTheStart(t *testing.T) {
	e := newEnv(t, nil)
	e.configure(func(m *proto.ConfigureRun) {
		m.Environment = map[string]string{"PATH": t.TempDir()}
	}, "nonesuch")
	if err := e.r.Start(pipes()); err == nil || !strings.Contains(err.Error(), "not found") {
		t.Fatalf("error %v", err)
	}
	// One agent per boot: a second start is refused, too.
	if err := e.r.Start(pipes()); !errors.Is(err, ErrRefused) {
		t.Fatalf("second start: %v", err)
	}
}

func TestStateRules(t *testing.T) {
	e := newEnv(t, nil)
	if err := e.r.Start(pipes()); !errors.Is(err, ErrRefused) {
		t.Fatalf("start before configure: %v", err)
	}
	if err := e.r.Signal("KILL"); err == nil {
		t.Fatal("signal with no agent")
	}
	e.configure(nil, "/bin/cat")
	m := testConfigure(e.home)
	if err := e.r.Configure(m); !errors.Is(err, ErrRefused) {
		t.Fatalf("second configure: %v", err)
	}
	if err := e.r.Start(pipes()); err != nil {
		t.Fatal(err)
	}
	if err := e.r.Start(pipes()); !errors.Is(err, ErrRefused) {
		t.Fatalf("second start: %v", err)
	}
}

func TestAFailedConfigureIsNotRetried(t *testing.T) {
	e := newEnv(t, func(c *Config) { c.Host = &fakeHost{base: t.TempDir(), mountErr: errors.New("no")} })
	m := testConfigure(e.home)
	m.MountPath, m.WorkingFolder = e.root, e.root
	if err := e.r.Configure(m); err == nil || errors.Is(err, ErrRefused) {
		t.Fatalf("first: %v", err)
	}
	if err := e.r.Configure(m); !errors.Is(err, ErrRefused) {
		t.Fatalf("retry: %v", err)
	}
	if err := e.r.Start(pipes()); !errors.Is(err, ErrRefused) {
		t.Fatalf("start after a failed configure: %v", err)
	}
}

func TestTerminalBeforeConfigureIsClosed(t *testing.T) {
	e := newEnv(t, nil)
	h := e.connect()
	select {
	case <-h.served:
	case <-time.After(wait):
		t.Fatal("the connection stayed open")
	}
}

// An agent that ignores TERM ends only by KILL on the control channel. KILL on
// the terminal channel is refused and closes the connection.
func TestAnAgentThatIgnoresTermIsKilledOnlyByKillOnTheControlChannel(t *testing.T) {
	e := newEnv(t, nil)
	e.configure(nil, sh(`trap '' TERM HUP INT QUIT; echo ready; while :; do sleep 0.05; done`)...)
	h := e.connect()
	if err := e.r.Start(pipes()); err != nil {
		t.Fatal(err)
	}
	h.until("ready")
	for _, n := range []int64{proto.SIGTERM, proto.SIGHUP, proto.SIGINT, proto.SIGQUIT} {
		h.send(proto.TerminalSignal{Number: n})
	}
	for _, name := range []string{"TERM", "INT", "HUP", "QUIT"} {
		if err := e.r.Signal(name); err != nil {
			t.Fatal(err)
		}
	}
	select {
	case x := <-e.exited:
		t.Fatalf("the agent ended on a signal it ignores: %+v", x)
	case <-time.After(500 * time.Millisecond):
	}
	// KILL (9) in a terminal frame: the host's decoder refuses to send it and
	// the guest refuses it, too, by closing the connection.
	kill, err := proto.Frame{Type: proto.TerminalTypeSignal, Payload: []byte{proto.SIGKILL}}.Encode()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := h.conn.Write(kill); err != nil {
		t.Fatal(err)
	}
	select {
	case <-h.served:
	case <-time.After(wait):
		t.Fatal("KILL on the terminal channel did not close the connection")
	}
	select {
	case x := <-e.exited:
		t.Fatalf("KILL on the terminal channel ended the agent: %+v", x)
	case <-time.After(300 * time.Millisecond):
	}
	if err := e.r.Signal("KILL"); err != nil {
		t.Fatal(err)
	}
	x := e.agentExited()
	if x.Signal != proto.SIGKILL || x.Code != 0 {
		t.Fatalf("agentExited %+v", x)
	}
}

// A signal frame goes to the foreground group of the pty; the control channel
// signals the agent's group and the foreground group.
func TestSignalsGoToTheForegroundGroup(t *testing.T) {
	e := newEnv(t, nil)
	e.kills.deliver = false
	e.terms.foreground = func() (int, error) { return 424242, nil }
	e.configure(nil, sh(`cat >/dev/null`)...)
	h := e.connect()
	if err := e.r.Start(ttys()); err != nil {
		t.Fatal(err)
	}
	pid := e.r.pgid
	h.send(proto.TerminalSignal{Number: proto.SIGINT})
	waitFor(t, func() bool { return len(e.kills.list()) == 1 })
	if got := e.kills.list(); got[0] != [2]int{424242, proto.SIGINT} {
		t.Fatalf("terminal signal went to %v, want the foreground group only", got)
	}
	if err := e.r.Signal("TERM"); err != nil {
		t.Fatal(err)
	}
	got := e.kills.list()
	if len(got) != 3 || got[1] != [2]int{pid, proto.SIGTERM} || got[2] != [2]int{424242, proto.SIGTERM} {
		t.Fatalf("control signal went to %v", got)
	}
	e.r.Stop()
	h.collect()
}

func TestSignalsInPipeModeGoToTheAgentsGroup(t *testing.T) {
	e := newEnv(t, nil)
	e.configure(nil, sh(`trap 'echo got; exit 3' INT; echo ready; while :; do sleep 0.05; done`)...)
	h := e.connect()
	if err := e.r.Start(pipes()); err != nil {
		t.Fatal(err)
	}
	h.until("ready")
	h.send(proto.TerminalSignal{Number: proto.SIGINT})
	data, _, exit := dataOf(h.collect())
	if !strings.Contains(data, "got") || exit.Code != 3 {
		t.Fatalf("data %q exit %+v", data, exit)
	}
}

// If the terminal connection drops the agent runs on; a new connection gets
// the output made meanwhile.
func TestTheAgentSurvivesALostTerminal(t *testing.T) {
	e := newEnv(t, nil)
	e.configure(nil, sh(`echo one; read x; echo two:$x`)...)
	h := e.connect()
	if err := e.r.Start(pipes()); err != nil {
		t.Fatal(err)
	}
	h.until("one")
	_ = h.conn.Close()
	<-h.served
	select {
	case x := <-e.exited:
		t.Fatalf("the agent ended with the terminal: %+v", x)
	case <-time.After(300 * time.Millisecond):
	}
	h2 := e.connect()
	h2.send(proto.TerminalData{Bytes: []byte("go\n")})
	data, _, exit := dataOf(h2.collect())
	if data != "two:go\n" || exit.Code != 0 {
		t.Fatalf("data %q exit %+v", data, exit)
	}
}

// Output made while no host is connected is held up to the limit; then the
// agent blocks, and nothing is lost.
func TestHeldOutputIsBoundedAndNothingIsLost(t *testing.T) {
	const total = 3 << 20
	e := newEnv(t, func(c *Config) { c.HeldOutput = 128 * 1024 })
	e.configure(nil, sh(fmt.Sprintf(`head -c %d /dev/zero | tr '\0' x`, total))...)
	if err := e.r.Start(pipes()); err != nil {
		t.Fatal(err)
	}
	time.Sleep(500 * time.Millisecond)
	e.r.hub.mu.Lock()
	held := e.r.hub.held
	e.r.hub.mu.Unlock()
	if held == 0 || held > 128*1024+readChunk {
		t.Fatalf("held %d bytes", held)
	}
	select {
	case x := <-e.exited:
		t.Fatalf("the agent ended although its output is not read: %+v", x)
	default:
	}
	h := e.connect()
	frames := h.collect()
	for _, f := range frames {
		if d, ok := f.(proto.TerminalData); ok && len(d.Bytes) > proto.TerminalPayloadBytes {
			t.Fatalf("a frame of %d bytes", len(d.Bytes))
		}
	}
	data, _, exit := dataOf(frames)
	if len(data) != total || strings.Trim(data, "x") != "" || exit.Code != 0 {
		t.Fatalf("got %d bytes, exit %+v", len(data), exit)
	}
	e.agentExited()
}

// A process the agent left behind does not keep the run open.
func TestAProcessLeftBehindIsKilledAndDoesNotHoldTheRun(t *testing.T) {
	e := newEnv(t, func(c *Config) { c.DrainWait = 30 * time.Second })
	e.configure(nil, sh(`sleep 60 & echo started`)...)
	h := e.connect()
	start := time.Now()
	if err := e.r.Start(pipes()); err != nil {
		t.Fatal(err)
	}
	data, _, exit := dataOf(h.collect())
	if !strings.Contains(data, "started") || exit.Code != 0 {
		t.Fatalf("data %q exit %+v", data, exit)
	}
	if time.Since(start) > 10*time.Second {
		t.Fatalf("the run took %s", time.Since(start))
	}
	e.agentExited()
}

func TestStopKillsTheAgent(t *testing.T) {
	e := newEnv(t, nil)
	e.configure(nil, "/bin/cat")
	h := e.connect()
	if err := e.r.Start(pipes()); err != nil {
		t.Fatal(err)
	}
	e.r.Stop()
	_, _, exit := dataOf(h.collect())
	if exit.Signal != proto.SIGKILL {
		t.Fatalf("exit %+v", exit)
	}
}

// A frame the guest may not accept in that direction closes the channel.
func TestWrongFramesCloseTheTerminal(t *testing.T) {
	for name, frame := range map[string]proto.Frame{
		"exit to the guest":   {Type: proto.TerminalTypeExit, Payload: make([]byte, 8)},
		"stderr to the guest": {Type: proto.TerminalTypeStderr, Payload: []byte("x")},
		"unknown type":        {Type: 0x7f},
		"short resize":        {Type: proto.TerminalTypeResize, Payload: []byte{1}},
		"signal 0":            {Type: proto.TerminalTypeSignal, Payload: []byte{0}},
		"signal 10":           {Type: proto.TerminalTypeSignal, Payload: []byte{10}},
		"signal 9 (KILL)":     {Type: proto.TerminalTypeSignal, Payload: []byte{9}},
		"end of input data":   {Type: proto.TerminalTypeEndOfInput, Payload: []byte{1}},
	} {
		t.Run(name, func(t *testing.T) {
			e := newEnv(t, nil)
			e.configure(nil, "/bin/cat")
			h := e.connect()
			if err := e.r.Start(pipes()); err != nil {
				t.Fatal(err)
			}
			b, err := frame.Encode()
			if err != nil {
				t.Fatal(err)
			}
			if _, err := h.conn.Write(b); err != nil {
				t.Fatal(err)
			}
			select {
			case <-h.served:
			case <-time.After(wait):
				t.Fatal("the connection stayed open")
			}
			select {
			case x := <-e.exited:
				t.Fatalf("a bad frame ended the agent: %+v", x)
			case <-time.After(100 * time.Millisecond):
			}
		})
	}
}

// Security: the agent holds no descriptor of the guest agent. A descriptor
// that was not marked close-on-exec (an accepted connection of the control
// channel, or a pipe) must not reach it.
func TestTheAgentInheritsOnlyItsOwnDescriptors(t *testing.T) {
	// A stand-in for the vsock control connection, made inheritable on
	// purpose: this is the mistake the sweep guards against.
	a, b, err := agenttest.Pair()
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = a.Close(); _ = b.Close() }()
	server := b

	var leaks []int
	sc, err := server.(*net.UnixConn).SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	if err := sc.Control(func(fd uintptr) {
		if _, err := unix.FcntlInt(fd, unix.F_SETFD, 0); err != nil {
			t.Fatal(err)
		}
		leaks = append(leaks, int(fd))
	}); err != nil {
		t.Fatal(err)
	}
	var p [2]int
	if err := syscall.Pipe(p[:]); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = syscall.Close(p[0]); _ = syscall.Close(p[1]) }()
	leaks = append(leaks, p[0], p[1])

	e := newEnv(t, nil)
	var script strings.Builder
	for _, fd := range leaks {
		// No redirect here: the shell keeps the old descriptor of one at 10 or above, which
		// may be the number that is looked at.
		fmt.Fprintf(&script, `if [ -e /dev/fd/%d ]; then echo "LEAK %d"; else echo "closed %d"; fi; `, fd, fd, fd)
	}
	script.WriteString(`ls /dev/fd 2>/dev/null | tr '\n' ' '`)
	e.configure(nil, sh(script.String())...)
	h := e.connect()
	if err := e.r.Start(pipes()); err != nil {
		t.Fatal(err)
	}
	data, _, _ := dataOf(h.collect())
	if strings.Contains(data, "LEAK") {
		t.Fatalf("the agent inherited a descriptor:\n%s", data)
	}
	for _, fd := range leaks {
		if !strings.Contains(data, fmt.Sprintf("closed %d", fd)) {
			t.Fatalf("no result for descriptor %d:\n%s", fd, data)
		}
	}
}

func TestCloseOnExecAllMarksEveryDescriptor(t *testing.T) {
	var p [2]int
	if err := syscall.Pipe(p[:]); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = syscall.Close(p[0]); _ = syscall.Close(p[1]) }()
	for _, fd := range p {
		if flags, _ := unix.FcntlInt(uintptr(fd), unix.F_GETFD, 0); flags&unix.FD_CLOEXEC != 0 {
			t.Fatalf("descriptor %d is already close-on-exec", fd)
		}
	}
	if err := CloseOnExecAll(fdDirectory); err != nil {
		t.Fatal(err)
	}
	for _, fd := range p {
		if flags, _ := unix.FcntlInt(uintptr(fd), unix.F_GETFD, 0); flags&unix.FD_CLOEXEC == 0 {
			t.Fatalf("descriptor %d is not close-on-exec", fd)
		}
	}
}

func TestSupplementaryGroupsAndProgramLookup(t *testing.T) {
	file := filepath.Join(t.TempDir(), "group")
	if err := os.WriteFile(file, []byte("a:x:10:agent\nb:x:11:other,agent\nc:x:12:agentx\nbad:x:zz:agent\nshort\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	got, err := supplementaryGroups(file, "agent", 1000)
	if err != nil || fmt.Sprint(got) != "[1000 10 11]" {
		t.Fatalf("%v, %v", got, err)
	}
	got, err = supplementaryGroups(filepath.Join(t.TempDir(), "none"), "agent", 1000)
	if err != nil || fmt.Sprint(got) != "[1000]" {
		t.Fatalf("%v, %v", got, err)
	}
	if _, err := resolveProgram("sh", "relative:"); err == nil {
		t.Error("found a program in a relative PATH entry")
	}
	if p, err := resolveProgram("sh", "/nonexistent:/bin"); err != nil || p != "/bin/sh" {
		t.Errorf("%q %v", p, err)
	}
	if p, _ := resolveProgram("./x", ""); p != "./x" {
		t.Errorf("%q", p)
	}
}

func waitFor(t *testing.T, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(wait)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatal("timed out")
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// A host that never takes the held output does not keep agentExited back for
// ever: after the waits the held output is dropped.
func TestHeldOutputNobodyTakesDoesNotBlockAgentExited(t *testing.T) {
	e := newEnv(t, func(c *Config) {
		c.HeldOutput = 64 * 1024
		c.DrainWait = 200 * time.Millisecond
		c.ExitWait = 300 * time.Millisecond
	})
	e.configure(nil, sh(`head -c 4000000 /dev/zero`)...)
	if err := e.r.Start(pipes()); err != nil {
		t.Fatal(err)
	}
	time.Sleep(300 * time.Millisecond)
	e.r.Stop()
	x := e.agentExited()
	if x.Signal != proto.SIGKILL {
		t.Fatalf("agentExited %+v", x)
	}
}
