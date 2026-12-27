package run

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io/fs"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/iRavenIO/aviary/guest/linux/internal/agent/agenttest"
	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// shellSpawner is the fake process starter of the shell tests. A shell's Spec
// is recorded and the program is replaced by /bin/sh -c script, so the tests
// decide what the shell does. The agent's Spec goes to the testSpawner as it
// is.
type shellSpawner struct {
	agent  *testSpawner
	order  *orderLog
	mu     sync.Mutex
	script string
	gate   chan struct{} // when set, the shell's end is seen only once it is closed
	shells []Spec
	pids   []int
}

func (s *shellSpawner) Start(spec Spec) (Process, error) {
	if spec.Path != ShellProgram {
		return s.agent.Start(spec)
	}
	s.mu.Lock()
	s.shells = append(s.shells, spec)
	script, gate := s.script, s.gate
	s.mu.Unlock()
	spec.Path = "/bin/sh"
	spec.Argv = []string{"/bin/sh", "-c", script}
	spec.Cred = nil
	spec.Setctty = false
	p, err := ExecSpawner{}.Start(spec)
	if err != nil {
		return nil, err
	}
	s.mu.Lock()
	s.pids = append(s.pids, p.Pid())
	s.mu.Unlock()
	return &heldProcess{Process: p, order: s.order, gate: gate, done: make(chan struct{})}, nil
}

// heldProcess is a shell process that can wait for its end without being
// collected, as the real one does on Linux with waitid(WNOWAIT). Here the
// real process is collected at once, and Wait records the moment the runner
// collects it, so the tests can check that no signal comes after.
type heldProcess struct {
	Process
	order *orderLog
	gate  chan struct{}
	once  sync.Once
	done  chan struct{}
	st    ExitStatus
	err   error
}

func (h *heldProcess) run() {
	h.once.Do(func() {
		go func() {
			h.st, h.err = h.Process.Wait()
			close(h.done)
		}()
	})
}

func (h *heldProcess) WaitExited() error {
	h.run()
	<-h.done
	if h.gate != nil {
		<-h.gate
	}
	return nil
}

func (h *heldProcess) Wait() (ExitStatus, error) {
	h.run()
	<-h.done
	h.order.add("collected", h.Pid())
	return h.st, h.err
}

// orderLog records signals and collections of shells in order.
type orderLog struct {
	mu     sync.Mutex
	events []orderEvent
}

type orderEvent struct {
	what string
	pid  int
}

func (o *orderLog) add(what string, pid int) {
	o.mu.Lock()
	o.events = append(o.events, orderEvent{what, pid})
	o.mu.Unlock()
}

// signalsAfterCollection lists every signal to pid's number that came after
// pid was collected, and whether pid was collected at all.
func (o *orderLog) signalsAfterCollection(pid int) (late []string, collected bool) {
	o.mu.Lock()
	defer o.mu.Unlock()
	for _, ev := range o.events {
		if ev.pid != pid {
			continue
		}
		if ev.what == "collected" {
			collected = true
		} else if collected {
			late = append(late, ev.what)
		}
	}
	return late, collected
}

func (s *shellSpawner) setScript(script string) {
	s.mu.Lock()
	s.script = script
	s.mu.Unlock()
}

func (s *shellSpawner) pid(i int) int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.pids[i]
}

func (s *shellSpawner) allPids() []int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]int(nil), s.pids...)
}

func (s *shellSpawner) started() []Spec {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]Spec(nil), s.shells...)
}

// sessionLog records each KillSession and kills the group of the same id,
// which is the session on any system, as the shell is a session leader.
type sessionLog struct {
	order *orderLog
	mu    sync.Mutex
	calls []sessionCall
}

type sessionCall struct {
	sid int
	at  time.Time
}

func (l *sessionLog) KillSession(sid int) error {
	l.mu.Lock()
	l.calls = append(l.calls, sessionCall{sid, time.Now()})
	l.mu.Unlock()
	l.order.add("session", sid)
	_ = syscall.Kill(-sid, syscall.SIGKILL)
	return nil
}

func (l *sessionLog) list() []sessionCall {
	l.mu.Lock()
	defer l.mu.Unlock()
	return append([]sessionCall(nil), l.calls...)
}

type shellEnv struct {
	*env
	shells   *shellSpawner
	sessions *sessionLog
	order    *orderLog
}

func newShellEnv(t *testing.T, edit func(*Config)) *shellEnv {
	t.Helper()
	order := &orderLog{}
	se := &shellEnv{sessions: &sessionLog{order: order}, order: order}
	se.env = newEnv(t, func(c *Config) {
		se.shells = &shellSpawner{agent: c.Spawner.(*testSpawner), order: order, script: "sleep 30"}
		c.Spawner = se.shells
		c.Sessions = se.sessions
		kill := c.Kill
		c.Kill = func(pgid int, sig syscall.Signal) error {
			order.add(fmt.Sprintf("signal %d", sig), pgid)
			return kill(pgid, sig)
		}
		c.ShellFirstFrameWait = 2 * time.Second
		c.ShellHangupWait = 300 * time.Millisecond
		c.ShellWriteWait = 2 * time.Second
		if edit != nil {
			edit(c)
		}
	})
	return se
}

// startAgent connects the agent's terminal, starts the agent, and at the end
// of the test kills it and waits for agentExited, so nothing logs after the
// test.
func (e *shellEnv) startAgent(m proto.StartAgent) *hostTerminal {
	e.t.Helper()
	term := e.connect()
	if err := e.r.Start(m); err != nil {
		e.t.Fatal(err)
	}
	e.t.Cleanup(func() {
		e.r.Stop()
		e.agentExited()
	})
	return term
}

// hostShell is the host's end of one shell connection.
type hostShell struct {
	t      *testing.T
	conn   net.Conn
	frames chan proto.TerminalFrame
	done   chan struct{} // closed when the guest closed the connection
	served chan struct{} // closed when Shell returned
}

func (e *shellEnv) open() *hostShell {
	e.t.Helper()
	guestEnd, hostEnd, err := agenttest.Pair()
	if err != nil {
		e.t.Fatal(err)
	}
	h := &hostShell{
		t: e.t, conn: hostEnd, frames: make(chan proto.TerminalFrame, 4096),
		done: make(chan struct{}), served: make(chan struct{}),
	}
	go func() {
		defer close(h.served)
		e.r.Shell(context.Background(), guestEnd)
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

func (h *hostShell) send(m proto.TerminalFrame) {
	h.t.Helper()
	b, err := proto.MarshalTerminalFrame(m, proto.ToGuest)
	if err != nil {
		h.t.Fatal(err)
	}
	if _, err := h.conn.Write(b); err != nil {
		h.t.Fatal(err)
	}
}

func (h *hostShell) sendRaw(typ byte, payload []byte) {
	h.t.Helper()
	b := make([]byte, proto.HeaderLength+len(payload))
	binary.BigEndian.PutUint32(b, uint32(len(payload)))
	b[4] = typ
	copy(b[proto.HeaderLength:], payload)
	if _, err := h.conn.Write(b); err != nil {
		h.t.Fatal(err)
	}
}

// closedWith waits until the guest closed the connection and returns every
// frame it sent.
func (h *hostShell) closedWith() []proto.TerminalFrame {
	h.t.Helper()
	select {
	case <-h.done:
	case <-time.After(wait):
		h.t.Fatal("the guest did not close the connection")
	}
	select {
	case <-h.served:
	case <-time.After(wait):
		h.t.Fatal("Shell did not return")
	}
	var all []proto.TerminalFrame
	for {
		select {
		case f := <-h.frames:
			all = append(all, f)
		default:
			return all
		}
	}
}

// refusedWith checks the one stderr frame of a refusal, then the close.
func (h *hostShell) refusedWith(sentence string) {
	h.t.Helper()
	frames := h.closedWith()
	if len(frames) != 1 {
		h.t.Fatalf("want one stderr frame, got %s", describe(frames))
	}
	if f, ok := frames[0].(proto.TerminalStderr); !ok || string(f.Bytes) != sentence {
		h.t.Fatalf("want %q, got %s", sentence, describe(frames))
	}
}

func (h *hostShell) until(text string) string {
	h.t.Helper()
	var got strings.Builder
	timeout := time.After(wait)
	for !strings.Contains(got.String(), text) {
		select {
		case f := <-h.frames:
			if d, ok := f.(proto.TerminalData); ok {
				got.Write(d.Bytes)
			}
		case <-timeout:
			h.t.Fatalf("no %q in %q", text, got.String())
		}
	}
	return got.String()
}

func resize(rows, columns int64) proto.TerminalResize {
	return proto.TerminalResize{Rows: rows, Columns: columns}
}

func waitUntil(t *testing.T, what string, ok func() bool) {
	t.Helper()
	deadline := time.Now().Add(wait)
	for !ok() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestShellRunsAsTheAgentInTheWorkingFolderWithTheAgentsEnvironment(t *testing.T) {
	e := newShellEnv(t, nil)
	e.configure(func(m *proto.ConfigureRun) {
		m.Environment = map[string]string{"GIVEN": "yes"}
	}, sh("sleep 30")...)
	start := ttys()
	start.Term = "screen-256color"
	e.startAgent(start)
	e.shells.setScript(`echo "in $(pwd)"; echo "term $TERM given $GIVEN"; exit 3`)
	h := e.open()
	h.send(resize(30, 100))
	frames := h.closedWith()
	data, _, exit := dataOf(frames)
	if exit != (proto.TerminalExit{Code: 3}) {
		t.Fatalf("exit frame %+v, frames %s", exit, describe(frames))
	}
	if _, last := frames[len(frames)-1].(proto.TerminalExit); !last {
		t.Fatalf("the exit frame is not last: %s", describe(frames))
	}
	root, _ := filepath.EvalSymlinks(e.root)
	if !strings.Contains(data, "in "+root) || !strings.Contains(data, "term screen-256color given yes") {
		t.Fatalf("output %q", data)
	}
	specs := e.shells.started()
	if len(specs) != 1 {
		t.Fatalf("%d shells started", len(specs))
	}
	s := specs[0]
	if s.Path != "/bin/bash" || !slices.Equal(s.Argv, []string{"bash", "-l"}) || s.Dir != e.root {
		t.Fatalf("spec %+v", s)
	}
	if s.Cred == nil || s.Cred.UID != uint32(syscall.Getuid()) || s.Cred.GID != uint32(syscall.Getgid()) {
		t.Fatalf("cred %+v", s.Cred)
	}
	if !s.Setctty || s.Ctty != 0 || s.Stdin == nil || s.Stdin != s.Stdout || s.Stdin != s.Stderr {
		t.Fatalf("terminal of the shell: %+v", s)
	}
	agent := agentEnvironment(testConfigure(e.home).GuestUser, map[string]string{"GIVEN": "yes"},
		"screen-256color", true, false)
	if !slices.Equal(s.Env, environList(agent)) {
		t.Fatalf("env %v", s.Env)
	}
	if got := e.terms.opened; len(got) != 2 || got[1][0] != 30 || got[1][1] != 100 {
		t.Fatalf("pty sizes %v", got)
	}
}

func TestShellBeforeTheAgentStartsGetsTheDefaultTerm(t *testing.T) {
	e := newShellEnv(t, nil)
	e.configure(nil, "/bin/true")
	e.shells.setScript(`echo "term $TERM"; exit 0`)
	h := e.open()
	h.send(resize(24, 80))
	data, _, exit := dataOf(h.closedWith())
	if exit != (proto.TerminalExit{}) || !strings.Contains(data, "term xterm-256color") {
		t.Fatalf("exit %+v, output %q", exit, data)
	}
}

func TestShellExitFrameCarriesTheSignal(t *testing.T) {
	e := newShellEnv(t, nil)
	e.configure(nil, "/bin/true")
	e.shells.setScript(`kill -9 $$`)
	h := e.open()
	h.send(resize(24, 80))
	_, _, exit := dataOf(h.closedWith())
	if exit != (proto.TerminalExit{Signal: 9}) {
		t.Fatalf("exit %+v", exit)
	}
}

func TestShellDataAndResizeReachTheShell(t *testing.T) {
	e := newShellEnv(t, nil)
	e.configure(nil, "/bin/true")
	e.shells.setScript(`read line; echo "got $line"; exit 0`)
	h := e.open()
	h.send(resize(24, 80))
	h.send(resize(3000, 40))
	h.send(proto.TerminalData{Bytes: []byte("hello\n")})
	data, _, _ := dataOf(h.closedWith())
	if !strings.Contains(data, "got hello") {
		t.Fatalf("output %q", data)
	}
	e.terms.mu.Lock()
	defer e.terms.mu.Unlock()
	// Security: a size above ShellDimensionMax is lowered, at the start and
	// on resize.
	if !slices.Equal(e.terms.resizes, [][2]uint16{{ShellDimensionMax, 40}}) {
		t.Fatalf("resizes %v", e.terms.resizes)
	}
}

// Security: the size of the first frame is bounded; 0 closes the connection
// before any process starts.
func TestShellSizeIsClampedOrRefused(t *testing.T) {
	e := newShellEnv(t, nil)
	e.configure(nil, "/bin/true")
	e.shells.setScript(`exit 0`)
	h := e.open()
	h.send(resize(5000, 65535))
	h.closedWith()
	if got := e.terms.opened; len(got) != 1 || got[0][0] != ShellDimensionMax || got[0][1] != ShellDimensionMax {
		t.Fatalf("pty sizes %v", got)
	}
	for _, size := range [][2]uint16{{0, 80}, {24, 0}} {
		h := e.open()
		h.sendRaw(proto.TerminalTypeResize, []byte{byte(size[0] >> 8), byte(size[0]), byte(size[1] >> 8), byte(size[1])})
		if frames := h.closedWith(); len(frames) != 0 {
			t.Fatalf("size %v: frames %s", size, describe(frames))
		}
	}
	if n := len(e.shells.started()); n != 1 {
		t.Fatalf("%d shells started", n)
	}
}

// Security: the first frame must be a resize. Anything else, an over-long
// frame or no frame at all closes the connection, and no process starts.
func TestShellFirstFrameRules(t *testing.T) {
	e := newShellEnv(t, func(c *Config) { c.ShellFirstFrameWait = 200 * time.Millisecond })
	e.configure(nil, "/bin/true")

	cases := map[string]func(h *hostShell){
		"data":         func(h *hostShell) { h.send(proto.TerminalData{Bytes: []byte("ls\n")}) },
		"signal":       func(h *hostShell) { h.send(proto.TerminalSignal{Number: 2}) },
		"end of input": func(h *hostShell) { h.send(proto.TerminalEndOfInput{}) },
		"exit":         func(h *hostShell) { h.sendRaw(proto.TerminalTypeExit, make([]byte, 8)) },
		"unknown type": func(h *hostShell) { h.sendRaw(0x7f, nil) },
		"over-long": func(h *hostShell) {
			b := make([]byte, proto.HeaderLength)
			binary.BigEndian.PutUint32(b, proto.TerminalPayloadBytes+1)
			b[4] = proto.TerminalTypeData
			_, _ = h.conn.Write(b)
		},
		"short resize": func(h *hostShell) { h.sendRaw(proto.TerminalTypeResize, []byte{0, 24, 0}) },
		"nothing":      func(*hostShell) {},
	}
	for name, send := range cases {
		t.Run(name, func(t *testing.T) {
			began := time.Now()
			h := e.open()
			send(h)
			if frames := h.closedWith(); len(frames) != 0 {
				t.Fatalf("frames %s", describe(frames))
			}
			if name == "nothing" && time.Since(began) < 200*time.Millisecond {
				t.Fatalf("closed after %s, before the limit", time.Since(began))
			}
		})
	}
	if n := len(e.shells.started()); n != 0 {
		t.Fatalf("%d shells started", n)
	}
	if e.r.openShells() != 0 {
		t.Fatal("a shell is open")
	}
}

// Security: a frame the guest may not take, or an over-long one, after the
// start ends the shell's session.
func TestShellBadFrameLaterEndsTheShell(t *testing.T) {
	for name, payload := range map[string]func(h *hostShell){
		"over-long": func(h *hostShell) {
			b := make([]byte, proto.HeaderLength)
			binary.BigEndian.PutUint32(b, proto.TerminalPayloadBytes+1)
			b[4] = proto.TerminalTypeData
			_, _ = h.conn.Write(b)
		},
		"exit frame":     func(h *hostShell) { h.sendRaw(proto.TerminalTypeExit, make([]byte, 8)) },
		"resize of 0":    func(h *hostShell) { h.sendRaw(proto.TerminalTypeResize, []byte{0, 0, 0, 80}) },
		"stderr frame":   func(h *hostShell) { h.sendRaw(proto.TerminalTypeStderr, []byte("x")) },
		"signal of KILL": func(h *hostShell) { h.sendRaw(proto.TerminalTypeSignal, []byte{9}) },
	} {
		t.Run(name, func(t *testing.T) {
			e := newShellEnv(t, nil)
			e.configure(nil, "/bin/true")
			e.shells.setScript(`echo ready; sleep 30`)
			h := e.open()
			h.send(resize(24, 80))
			h.until("ready")
			payload(h)
			for _, f := range h.closedWith() {
				if _, ok := f.(proto.TerminalExit); ok {
					t.Fatal("an exit frame after a refused frame")
				}
			}
			if e.r.openShells() != 0 {
				t.Fatal("the shell is still open")
			}
			if len(e.sessions.list()) == 0 {
				t.Fatal("the shell's session was not killed")
			}
		})
	}
}

func TestNinthShellIsRefused(t *testing.T) {
	e := newShellEnv(t, nil)
	e.configure(nil, "/bin/true")
	e.shells.setScript(`echo ready; sleep 30`)
	var open []*hostShell
	for range MaxShells {
		h := e.open()
		h.send(resize(24, 80))
		h.until("ready")
		open = append(open, h)
	}
	ninth := e.open()
	ninth.refusedWith(ShellRefusedFull)
	if n := len(e.shells.started()); n != MaxShells {
		t.Fatalf("%d shells started", n)
	}
	// Closing one frees its place.
	_ = open[0].conn.Close()
	open[0].closedWith()
	h := e.open()
	h.send(resize(24, 80))
	h.until("ready")
}

// Security: a connection that waits for its first frame holds a place, so a
// host cannot open more than MaxShells connections at once.
func TestWaitingConnectionsCountTowardsTheLimit(t *testing.T) {
	e := newShellEnv(t, nil)
	e.configure(nil, "/bin/true")
	for range MaxShells {
		e.open()
	}
	waitUntil(t, "8 admitted connections", func() bool {
		e.r.shells.mu.Lock()
		defer e.r.shells.mu.Unlock()
		return e.r.shells.count == MaxShells
	})
	e.open().refusedWith(ShellRefusedFull)
}

func TestShellBeforeConfigureIsRefused(t *testing.T) {
	e := newShellEnv(t, nil)
	e.open().refusedWith(ShellRefusedNotReady)
	if n := len(e.shells.started()); n != 0 {
		t.Fatalf("%d shells started", n)
	}
}

func TestShellAfterTheAgentExitedIsRefused(t *testing.T) {
	e := newShellEnv(t, nil)
	e.configure(nil, sh("exit 0")...)
	e.connect()
	if err := e.r.Start(pipes()); err != nil {
		t.Fatal(err)
	}
	e.agentExited()
	e.open().refusedWith(ShellRefusedAgentEnded)
	if n := len(e.shells.started()); n != 0 {
		t.Fatalf("%d shells started", n)
	}
}

func TestShellAfterAFailedAgentStartIsRefused(t *testing.T) {
	e := newShellEnv(t, nil)
	e.configure(nil, "/no/such/program")
	if err := e.r.Start(pipes()); err == nil {
		t.Fatal("the start worked")
	}
	e.open().refusedWith(ShellRefusedAgentEnded)
}

// The host's close sends SIGHUP to the shell's group; a shell whose session
// ignores it is killed ShellHangupWait later, and not before.
func TestHostCloseHangsUpThenKillsAfterTheWait(t *testing.T) {
	e := newShellEnv(t, func(c *Config) { c.ShellHangupWait = 400 * time.Millisecond })
	e.kills.deliver = true
	e.configure(nil, "/bin/true")
	e.shells.setScript(`trap "" HUP; echo ready; sleep 30 & wait`)
	h := e.open()
	h.send(resize(24, 80))
	h.until("ready")
	closed := time.Now()
	_ = h.conn.Close()
	h.closedWith()

	pid := e.shells.pid(0)
	var hup, kill time.Duration = -1, -1
	for _, c := range e.kills.list() {
		if c[0] == pid && c[1] == int(syscall.SIGHUP) && hup < 0 {
			hup = 0
		}
		if c[0] == pid && c[1] == int(syscall.SIGKILL) {
			kill = 0
		}
	}
	if hup < 0 || kill < 0 {
		t.Fatalf("signals %v, want HUP then KILL to %d", e.kills.list(), pid)
	}
	sessions := e.sessions.list()
	if len(sessions) == 0 || sessions[0].sid != pid {
		t.Fatalf("sessions %v", sessions)
	}
	if d := sessions[0].at.Sub(closed); d < 400*time.Millisecond {
		t.Fatalf("killed %s after the close, before the wait", d)
	}
	if err := syscall.Kill(pid, 0); err == nil {
		t.Fatal("the shell still runs")
	}
}

// A shell that ends on SIGHUP is not killed with SIGKILL; what it leaves in
// its session is.
func TestHostCloseOfAShellThatEndsOnHangup(t *testing.T) {
	e := newShellEnv(t, func(c *Config) { c.ShellHangupWait = 60 * time.Second })
	e.configure(nil, "/bin/true")
	// One process: a child that is being forked when the signal comes may miss it.
	e.shells.setScript(`echo ready; exec sleep 120`)
	h := e.open()
	h.send(resize(24, 80))
	h.until("ready")
	closed := time.Now()
	_ = h.conn.Close()
	h.closedWith()
	if d := time.Since(closed); d > 30*time.Second {
		t.Fatalf("took %s", d)
	}
	pid := e.shells.pid(0)
	for _, c := range e.kills.list() {
		if c[0] == pid && c[1] == int(syscall.SIGKILL) {
			t.Fatal("SIGKILL to the group of a collected shell")
		}
	}
	if s := e.sessions.list(); len(s) != 1 || s[0].sid != pid {
		t.Fatalf("sessions %v", s)
	}
}

func TestFlushEndsEveryShellAndTakesNoNewOne(t *testing.T) {
	e := newShellEnv(t, nil)
	e.configure(nil, "/bin/true")
	e.shells.setScript(`trap "" HUP; echo ready; sleep 30`)
	var hs []*hostShell
	for range 2 {
		h := e.open()
		h.send(resize(24, 80))
		h.until("ready")
		hs = append(hs, h)
	}
	// One admitted connection still waits for its first frame.
	late := e.open()
	waitUntil(t, "3 admitted connections", func() bool {
		e.r.shells.mu.Lock()
		defer e.r.shells.mu.Unlock()
		return e.r.shells.count == 3
	})

	if _, err := e.r.Flush(proto.Flush{Token: "t1"}); err != nil {
		t.Fatal(err)
	}
	if n := e.r.openShells(); n != 0 {
		t.Fatalf("%d shells open after the flush started", n)
	}
	for _, pid := range e.shells.allPids() {
		if err := syscall.Kill(pid, 0); err == nil {
			// Killed but maybe not yet collected: it must be a zombie.
			waitUntil(t, "the shell's end", func() bool { return syscall.Kill(pid, 0) != nil })
		}
	}
	for _, h := range hs {
		h.closedWith()
	}
	late.send(resize(24, 80))
	late.refusedWith(ShellRefusedEnding)
	e.open().refusedWith(ShellRefusedEnding)
	if n := len(e.shells.started()); n != 2 {
		t.Fatalf("%d shells started", n)
	}
}

func TestStopEndsEveryShell(t *testing.T) {
	e := newShellEnv(t, nil)
	e.configure(nil, "/bin/true")
	e.shells.setScript(`echo ready; sleep 30`)
	h := e.open()
	h.send(resize(24, 80))
	h.until("ready")
	e.r.Stop()
	h.closedWith()
	e.open().refusedWith(ShellRefusedEnding)
}

// Security: a host that takes no output loses the shell after
// ShellWriteWait; the guest holds at most one chunk of it, and the agent's
// terminal and the other shells go on.
func TestASlowHostDropsTheShellAndBlocksNothingElse(t *testing.T) {
	e := newShellEnv(t, func(c *Config) { c.ShellWriteWait = 300 * time.Millisecond })
	e.configure(nil, sh("read x; echo agent-$x")...)
	term := e.startAgent(pipes())
	e.shells.setScript(`while :; do echo xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx; done`)

	// The slow host: it sends the resize, then never reads.
	guestEnd, hostEnd, err := agenttest.Pair()
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = hostEnd.Close() }()
	served := make(chan struct{})
	go func() {
		defer close(served)
		e.r.Shell(context.Background(), guestEnd)
	}()
	b, _ := proto.MarshalTerminalFrame(resize(24, 80), proto.ToGuest)
	if _, err := hostEnd.Write(b); err != nil {
		t.Fatal(err)
	}

	// Another shell works meanwhile.
	waitUntil(t, "the slow shell's start", func() bool { return len(e.shells.started()) == 1 })
	e.shells.setScript(`echo other-shell; exit 0`)
	other := e.open()
	other.send(resize(24, 80))
	if data, _, _ := dataOf(other.closedWith()); !strings.Contains(data, "other-shell") {
		t.Fatalf("other shell: %q", data)
	}
	term.send(proto.TerminalData{Bytes: []byte("ok\n")})
	term.until("agent-ok")

	select {
	case <-served:
	case <-time.After(wait):
		t.Fatal("the slow host's shell was not dropped")
	}
	if e.r.openShells() != 0 {
		t.Fatal("a shell is open")
	}
	if err := syscall.Kill(e.shells.pid(0), 0); err == nil {
		waitUntil(t, "the slow shell's end", func() bool { return syscall.Kill(e.shells.pid(0), 0) != nil })
	}
}

// Security: a shell's output goes to its own connection only: never to the
// agent's terminal (port 1021), held or live, so never to the events or the
// recording, which read that channel.
func TestShellOutputNeverReachesTheAgentsTerminal(t *testing.T) {
	e := newShellEnv(t, nil)
	e.configure(nil, sh("sleep 30")...)
	term := e.startAgent(pipes())
	e.r.hub.detach(term.guest)
	_ = term.conn.Close()
	// No terminal connection now: the hub holds what the agent writes.
	e.shells.setScript(`echo SHELL-SECRET-1; exit 0`)
	h := e.open()
	h.send(resize(24, 80))
	if data, _, _ := dataOf(h.closedWith()); !strings.Contains(data, "SHELL-SECRET-1") {
		t.Fatalf("output %q", data)
	}
	term = e.connect()
	e.shells.setScript(`echo SHELL-SECRET-2; exit 0`)
	h = e.open()
	h.send(resize(24, 80))
	h.closedWith()
	time.Sleep(200 * time.Millisecond)
	if got := string(term.guest.written()); strings.Contains(got, "SHELL-SECRET") {
		t.Fatalf("the agent's terminal got shell output: %q", got)
	}
	e.r.hub.mu.Lock()
	defer e.r.hub.mu.Unlock()
	for _, item := range e.r.hub.q {
		if d, ok := item.frame.(proto.TerminalData); ok && strings.Contains(string(d.Bytes), "SHELL-SECRET") {
			t.Fatal("the hub holds shell output")
		}
	}
}

// Security: a shell holds only its own pty. A descriptor that was left
// inheritable by mistake (a stand-in for a vsock connection, the agent's
// pty and another shell's pty) does not reach it.
func TestTheShellInheritsOnlyItsOwnDescriptors(t *testing.T) {
	e := newShellEnv(t, nil)
	e.configure(nil, sh("sleep 30")...)
	e.startAgent(ttys())
	e.shells.setScript(`echo ready; sleep 30`)
	first := e.open()
	first.send(resize(24, 80))
	first.until("ready")

	a, b, err := agenttest.Pair()
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = a.Close(); _ = b.Close() }()
	var leaks []int
	inheritable := func(fd uintptr) {
		if _, err := unix.FcntlInt(fd, unix.F_SETFD, 0); err != nil {
			t.Fatal(err)
		}
		leaks = append(leaks, int(fd))
	}
	sc, err := b.(*net.UnixConn).SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	if err := sc.Control(inheritable); err != nil {
		t.Fatal(err)
	}
	e.r.mu.Lock()
	agentMaster := e.r.master
	e.r.mu.Unlock()
	e.r.shells.mu.Lock()
	var otherMaster = agentMaster
	for s := range e.r.shells.open {
		otherMaster = s.master
	}
	e.r.shells.mu.Unlock()
	for _, f := range []interface {
		SyscallConn() (syscall.RawConn, error)
	}{agentMaster, otherMaster} {
		rc, err := f.SyscallConn()
		if err != nil {
			t.Fatal(err)
		}
		if err := rc.Control(inheritable); err != nil {
			t.Fatal(err)
		}
	}

	var script strings.Builder
	for _, fd := range leaks {
		// The test builtin looks in the shell's own process. A probe with a
		// redirection would not: macOS's sh keeps a copy of a descriptor on
		// fd 10 while it redirects.
		fmt.Fprintf(&script, `if [ -e /dev/fd/%d ]; then echo "LEAK %d"; else echo "closed %d"; fi; `, fd, fd, fd)
	}
	script.WriteString(`ls /dev/fd 2>/dev/null | tr '\n' ' '; exit 0`)
	e.shells.setScript(script.String())
	h := e.open()
	h.send(resize(24, 80))
	data, _, _ := dataOf(h.closedWith())
	if strings.Contains(data, "LEAK") {
		t.Fatalf("the shell inherited a descriptor:\n%s", data)
	}
	for _, fd := range leaks {
		if !strings.Contains(data, fmt.Sprintf("closed %d", fd)) {
			t.Fatalf("no result for descriptor %d:\n%s", fd, data)
		}
	}
}

func TestShellRefusalSentencesArePlainAndFitOneFrame(t *testing.T) {
	for _, s := range []string{ShellRefusedNotReady, ShellRefusedAgentEnded, ShellRefusedEnding,
		ShellRefusedFull, ShellRefusedStart} {
		if len(s) > proto.TerminalPayloadBytes || !strings.HasSuffix(s, ".\r\n") {
			t.Errorf("%q", s)
		}
	}
	if !strings.Contains(ShellRefusedFull, fmt.Sprint(MaxShells)) {
		t.Error("the full sentence does not give the limit")
	}
}

// Security: the shell gets the agent's user, group and supplementary groups
// from the group file, and nothing more.
func TestShellGetsTheAgentsUserAndSupplementaryGroups(t *testing.T) {
	groupFile := filepath.Join(t.TempDir(), "group")
	if err := os.WriteFile(groupFile, []byte("root:x:0:\nagent:x:1000:\nvideo:x:44:agent,other\nstaff:x:50:someone\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	e := newShellEnv(t, func(c *Config) { c.GroupFile = groupFile })
	e.configure(func(m *proto.ConfigureRun) {
		m.GuestUser = proto.GuestUser{Name: "agent", UID: 1000, GID: 1000, Home: e.home}
		m.HomeFiles = []proto.HomeFile{}
	}, "/bin/true")
	e.shells.setScript(`exit 0`)
	h := e.open()
	h.send(resize(24, 80))
	h.closedWith()
	specs := e.shells.started()
	if len(specs) != 1 {
		t.Fatalf("%d shells started", len(specs))
	}
	c := specs[0].Cred
	if c == nil || c.UID != 1000 || c.GID != 1000 || !slices.Equal(c.Groups, []uint32{1000, 44}) {
		t.Fatalf("credentials %+v", c)
	}
	if got := e.terms.opened; len(got) != 1 {
		t.Fatalf("pty opened %v", got)
	}
}

// Security: connections that arrive at once still get at most MaxShells
// shells; every other one is refused with the sentence.
func TestNinthShellIsRefusedUnderParallelConnects(t *testing.T) {
	e := newShellEnv(t, nil)
	e.configure(nil, "/bin/true")
	e.shells.setScript(`echo ready; sleep 30`)
	const tries = 2 * MaxShells
	var hosts []*hostShell
	for range tries {
		hosts = append(hosts, e.open())
	}
	var wg sync.WaitGroup
	for _, h := range hosts {
		wg.Add(1)
		go func() {
			defer wg.Done()
			b, _ := proto.MarshalTerminalFrame(resize(24, 80), proto.ToGuest)
			_, _ = h.conn.Write(b)
		}()
	}
	wg.Wait()
	refused := 0
	for _, h := range hosts {
		select {
		case <-h.done:
			h.refusedWith(ShellRefusedFull)
			refused++
		case <-time.After(300 * time.Millisecond):
		}
	}
	waitUntil(t, "8 shells", func() bool { return len(e.shells.started()) == MaxShells })
	time.Sleep(100 * time.Millisecond)
	if n := len(e.shells.started()); n != MaxShells || refused != tries-MaxShells {
		t.Fatalf("%d shells started, %d refused", n, refused)
	}
}

// Security: no signal goes to a shell's pid, group or session once the shell
// was collected, as the number may then belong to another process. The
// shell ends by itself, by a host close, and by the end of the run.
func TestNoSignalAfterTheShellWasCollected(t *testing.T) {
	e := newShellEnv(t, nil)
	e.configure(nil, "/bin/true")

	e.shells.setScript(`sleep 30 & echo ready; exit 0`)
	byItself := e.open()
	byItself.send(resize(24, 80))
	if _, _, exit := dataOf(byItself.closedWith()); exit != (proto.TerminalExit{}) {
		t.Fatalf("exit %+v", exit)
	}

	e.shells.setScript(`echo ready; sleep 30`)
	hostClose := e.open()
	hostClose.send(resize(24, 80))
	hostClose.until("ready")
	_ = hostClose.conn.Close()
	hostClose.closedWith()

	runEnd := e.open()
	runEnd.send(resize(24, 80))
	runEnd.until("ready")
	e.r.Stop()
	runEnd.closedWith()

	pids := e.shells.allPids()
	if len(pids) != 3 {
		t.Fatalf("%d shells", len(pids))
	}
	for i, pid := range pids {
		waitUntil(t, "the collection", func() bool { _, ok := e.order.signalsAfterCollection(pid); return ok })
		late, _ := e.order.signalsAfterCollection(pid)
		if len(late) != 0 {
			t.Fatalf("shell %d: %v after the collection", i, late)
		}
	}
	// The shell that ended by itself still had its session killed.
	if !slices.ContainsFunc(e.sessions.list(), func(c sessionCall) bool { return c.sid == pids[0] }) {
		t.Fatal("the session of the shell that ended was not killed")
	}
}

// pipeTerminals gives the shell a pipe as its terminal: the output works, and
// every write of input fails as on a pty the shell has closed.
type pipeTerminals struct{}

func (pipeTerminals) Open(_, _ uint16, _, _ int) (*os.File, *os.File, error) {
	return os.Pipe()
}
func (pipeTerminals) Resize(*os.File, uint16, uint16) error { return nil }
func (pipeTerminals) Foreground(*os.File) (int, error)      { return 0, errors.New("no terminal") }

// Input that arrives after the shell closed its terminal, but before its end
// is seen, does not lose the exit frame.
func TestInputAfterTheShellEndedKeepsTheExitFrame(t *testing.T) {
	e := newShellEnv(t, func(c *Config) { c.Terminals = pipeTerminals{} })
	e.configure(nil, "/bin/true")
	gate := make(chan struct{})
	e.shells.mu.Lock()
	e.shells.gate = gate
	e.shells.mu.Unlock()
	e.shells.setScript(`echo ready; exit 3`)
	h := e.open()
	h.send(resize(24, 80))
	h.until("ready")
	h.send(proto.TerminalData{Bytes: []byte("one more key")})
	h.send(resize(30, 90))
	time.Sleep(200 * time.Millisecond)
	close(gate)
	frames := h.closedWith()
	_, _, exit := dataOf(frames)
	if exit != (proto.TerminalExit{Code: 3}) {
		t.Fatalf("no exit frame: %s", describe(frames))
	}
}

// endShells waits for all shells together, within one bound, so shells that
// do not end hold the flush back no longer than one would.
func TestEndShellsWaitsOnceForAllShells(t *testing.T) {
	e := newShellEnv(t, nil)
	e.r.shells.mu.Lock()
	e.r.shells.open = map[*shell]struct{}{}
	for i := range 3 {
		e.r.shells.open[&shell{pid: 100000 + i, kill: make(chan struct{}), finished: make(chan struct{})}] = struct{}{}
	}
	e.r.shells.mu.Unlock()
	began := time.Now()
	e.r.endShells()
	if d := time.Since(began); d > shellEndWait+time.Second+500*time.Millisecond {
		t.Fatalf("endShells took %s", d)
	}
}

// sessionHost is the fake kernel of the image session tests: dirs are the
// folders that exist, calls what was asked, in order.
type sessionHost struct {
	mu         sync.Mutex
	dirs       map[string]bool
	calls      []string
	unmountErr error
	removeErr  map[string]error
}

func newSessionHost(dirs ...string) *sessionHost {
	h := &sessionHost{dirs: map[string]bool{"/": true}, removeErr: map[string]error{}}
	for _, d := range dirs {
		h.dirs[d] = true
	}
	return h
}

func (h *sessionHost) record(format string, args ...any) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.calls = append(h.calls, fmt.Sprintf(format, args...))
}

func (h *sessionHost) Mount(source, target, fstype string, flags MountFlags) error {
	h.record("mount %s %s %s %s", source, target, fstype, flags)
	return nil
}
func (h *sessionHost) Bind(source, target string) error {
	h.record("bind %s %s", source, target)
	return nil
}
func (h *sessionHost) MkdirAll(p string, _ fs.FileMode) error {
	h.record("mkdirall %s", p)
	return nil
}
func (h *sessionHost) MkdirOwned(string, fs.FileMode, int, int) error { return nil }
func (h *sessionHost) ReadDir(string) ([]fs.DirEntry, error)          { return nil, nil }
func (h *sessionHost) IsDir(p string) (bool, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.dirs[p], nil
}
func (h *sessionHost) MakeMountPoint(string) error       { return nil }
func (h *sessionHost) BindReadOnly(string, string) error { return nil }
func (h *sessionHost) Unmount(target string) error {
	h.record("unmount %s", target)
	return h.unmountErr
}
func (h *sessionHost) RemoveFolder(p string) error {
	h.record("rmdir %s", p)
	return h.removeErr[p]
}

func (h *sessionHost) log() []string {
	h.mu.Lock()
	defer h.mu.Unlock()
	return slices.Clone(h.calls)
}

func sessionMessage(p string) proto.ConfigureSession {
	return proto.ConfigureSession{MountPath: p, IdleSeconds: 7200}
}

func TestConfigureSessionMountsTheShareAndEndSessionTakesItOff(t *testing.T) {
	h := newSessionHost("/Users")
	r := New(Config{Host: h, Log: nolog})
	if err := r.ConfigureSession(sessionMessage("/Users/someone/project")); err != nil {
		t.Fatal(err)
	}
	if got := r.SessionMountPath(); got != "/Users/someone/project" {
		t.Fatalf("mount path %q", got)
	}
	r.mu.Lock()
	conf := r.conf
	r.mu.Unlock()
	if conf.GuestUser != SessionUser || conf.GuestUser.UID != 0 || conf.WorkingFolder != "/Users/someone/project" {
		t.Fatalf("shell user %+v in %s", conf.GuestUser, conf.WorkingFolder)
	}
	if err := r.EndSession(); err != nil {
		t.Fatal(err)
	}
	want := []string{
		"mkdirall /mnt/share",
		"mount share /mnt/share virtiofs nosuid,nodev",
		"mkdirall /Users/someone/project",
		"bind /mnt/share/workspace /Users/someone/project",
		"unmount /Users/someone/project",
		"unmount /mnt/share",
		"rmdir /Users/someone/project",
		"rmdir /Users/someone",
	}
	if got := h.log(); !slices.Equal(got, want) {
		t.Fatalf("calls\n%s\nwant\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
	// A second end does nothing; no new shell starts.
	if err := r.EndSession(); err != nil || len(h.log()) != len(want) {
		t.Fatalf("second end: %v, %v", err, h.log())
	}
	if why := r.admitShell(); why != ShellRefusedEnding {
		t.Fatalf("shell after the end: %q", why)
	}
}

// Negative: the session's mount path has the workspace's rule, checked again
// in the guest before anything is mounted.
func TestConfigureSessionRefusesMountPathsBeforeMounting(t *testing.T) {
	for _, p := range []string{"/", "/etc/x", "/root", "/root/p", "/mnt/share/w", "/var/lib/aviary", "/usr", "rel"} {
		h := newSessionHost()
		r := New(Config{Host: h, Log: nolog})
		if err := r.ConfigureSession(sessionMessage(p)); err == nil {
			t.Errorf("%q accepted", p)
		}
		if got := h.log(); len(got) != 0 {
			t.Errorf("%q: calls %v", p, got)
		}
	}
}

// Negative: a run VM and a session VM exclude each other, and each is
// configured once.
func TestSessionAndRunExcludeEachOther(t *testing.T) {
	r := New(Config{Host: newSessionHost(), Log: nolog})
	if err := r.ConfigureSession(sessionMessage("/w/p")); err != nil {
		t.Fatal(err)
	}
	if err := r.ConfigureSession(sessionMessage("/w/p")); !errors.Is(err, ErrRefused) {
		t.Fatalf("second session: %v", err)
	}
	if err := r.Configure(proto.ConfigureRun{}); !errors.Is(err, ErrRefused) {
		t.Fatalf("run after a session: %v", err)
	}

	r = New(Config{Host: newSessionHost(), Log: nolog})
	r.mu.Lock()
	r.st = stateConfigured // as after configureRun
	r.mu.Unlock()
	if err := r.ConfigureSession(sessionMessage("/w/p")); !errors.Is(err, ErrRefused) {
		t.Fatalf("session after a run: %v", err)
	}
	if err := r.EndSession(); !errors.Is(err, ErrRefused) {
		t.Fatalf("end of a run: %v", err)
	}
	if got := r.SessionMountPath(); got != "" {
		t.Fatalf("run has a session path %q", got)
	}
}

// Negative: a failed unmount or a mount point that cannot go fails the end;
// a parent the shell filled stays.
func TestEndSessionFailures(t *testing.T) {
	h := newSessionHost()
	h.unmountErr = syscall.EBUSY
	r := New(Config{Host: h, Log: nolog})
	if err := r.ConfigureSession(sessionMessage("/w/p")); err != nil {
		t.Fatal(err)
	}
	if err := r.EndSession(); !errors.Is(err, syscall.EBUSY) {
		t.Fatalf("unmount: %v", err)
	}

	h = newSessionHost()
	h.removeErr["/w/p"] = syscall.ENOTEMPTY
	r = New(Config{Host: h, Log: nolog})
	_ = r.ConfigureSession(sessionMessage("/w/p"))
	if err := r.EndSession(); !errors.Is(err, syscall.ENOTEMPTY) {
		t.Fatalf("mount point not empty: %v", err)
	}

	h = newSessionHost()
	h.removeErr["/w"] = syscall.ENOTEMPTY
	r = New(Config{Host: h, Log: nolog})
	_ = r.ConfigureSession(sessionMessage("/w/p"))
	if err := r.EndSession(); err != nil {
		t.Fatalf("filled parent: %v", err)
	}

	// A mount path that existed before is not made, so not removed: the
	// caller's Clean then finds it and refuses the seal.
	h = newSessionHost("/w", "/w/p")
	r = New(Config{Host: h, Log: nolog})
	_ = r.ConfigureSession(sessionMessage("/w/p"))
	_ = r.EndSession()
	for _, c := range h.log() {
		if strings.HasPrefix(c, "rmdir") {
			t.Fatalf("removed %s", c)
		}
	}
}
