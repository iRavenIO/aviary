package run

import (
	"fmt"
	"net"
	"os"
	"path/filepath"
	"sync"
	"syscall"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// fakeSessions records the sessions it was asked to kill.
type fakeSessions struct {
	mu   sync.Mutex
	sids []int
}

func (f *fakeSessions) KillSession(sid int) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.sids = append(f.sids, sid)
	return nil
}

func (f *fakeSessions) list() []int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]int(nil), f.sids...)
}

// M1: a process outside the agent's reach keeps the read end of stdin and never
// reads. The input goroutine is stuck in a write; the exit frame and
// agentExited still go out.
func TestAnEscapedReaderOfStdinDoesNotHoldBackTheExit(t *testing.T) {
	var mu sync.Mutex
	var groups []int
	e := newEnv(t, func(c *Config) {
		// Nothing is delivered: the child stays alive, as one in another
		// session would.
		c.Kill = func(pgid int, _ syscall.Signal) error {
			mu.Lock()
			groups = append(groups, pgid)
			mu.Unlock()
			return nil
		}
		c.Sessions = &fakeSessions{}
		c.DrainWait = 2 * time.Second
		c.ExitWait = 2 * time.Second
	})
	t.Cleanup(func() {
		mu.Lock()
		defer mu.Unlock()
		for _, g := range groups {
			_ = syscall.Kill(-g, syscall.SIGKILL)
		}
	})
	e.configure(nil, sh(`sleep 30 <&0 >/dev/null 2>&1 & sleep 1; exit 3`)...)
	h := e.connect()
	if err := e.r.Start(pipes()); err != nil {
		t.Fatal(err)
	}
	h.send(proto.TerminalData{Bytes: make([]byte, 30000)})
	for i := 0; i < 20; i++ {
		h.send(proto.TerminalData{Bytes: make([]byte, 30000)})
	}
	_, _, exit := dataOf(h.collect())
	if exit.Code != 3 {
		t.Fatalf("exit %+v", exit)
	}
	if x := e.agentExited(); x.Code != 3 {
		t.Fatalf("agentExited %+v", x)
	}
}

// M2: input and end of input that arrive before startAgent wait for the agent
// and arrive in order.
func TestInputBeforeStartAgentWaitsForTheAgent(t *testing.T) {
	e := newEnv(t, nil)
	e.configure(nil, "/bin/cat")
	h := e.connect()
	h.send(proto.TerminalData{Bytes: []byte("one\n")})
	h.send(proto.TerminalData{Bytes: []byte("two\n")})
	h.send(proto.TerminalEndOfInput{})
	time.Sleep(200 * time.Millisecond) // the frames are read before the start
	if err := e.r.Start(pipes()); err != nil {
		t.Fatal(err)
	}
	data, _, exit := dataOf(h.collect())
	if data != "one\ntwo\n" || exit.Code != 0 {
		t.Fatalf("data %q exit %+v", data, exit)
	}
	e.agentExited()
}

// L3: at the agent's end and on stop the agent's session is killed, with the
// agent's pid as its id.
func TestTheAgentsSessionIsKilledAtItsEndAndOnStop(t *testing.T) {
	fs := &fakeSessions{}
	e := newEnv(t, func(c *Config) { c.Sessions = fs })
	e.configure(nil, sh(`echo hi`)...)
	h := e.connect()
	if err := e.r.Start(pipes()); err != nil {
		t.Fatal(err)
	}
	h.collect()
	e.agentExited()
	pid := e.kills.list()[0][0]
	if got := fs.list(); len(got) == 0 || got[0] != pid {
		t.Fatalf("sessions killed %v, want %d", got, pid)
	}

	fs2 := &fakeSessions{}
	e2 := newEnv(t, func(c *Config) { c.Sessions = fs2; c.ExitWait = 300 * time.Millisecond })
	e2.configure(nil, "/bin/cat")
	if err := e2.r.Start(pipes()); err != nil {
		t.Fatal(err)
	}
	e2.r.mu.Lock()
	pid2 := e2.r.pgid
	e2.r.mu.Unlock()
	e2.r.Stop()
	if got := fs2.list(); len(got) == 0 || got[0] != pid2 {
		t.Fatalf("on stop: sessions killed %v, want %d", got, pid2)
	}
	e2.agentExited()
}

func TestStatSessionAndTheScan(t *testing.T) {
	if s, ok := statSession("123 (a b) c) S 1 123 77 0 -1"); !ok || s != 77 {
		t.Fatalf("session %d %v", s, ok)
	}
	if _, ok := statSession("garbage"); ok {
		t.Fatal("accepted")
	}
	dir := t.TempDir()
	write := func(pid int, stat string) {
		d := filepath.Join(dir, fmt.Sprint(pid))
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(d, "stat"), []byte(stat), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write(500, "500 (sh) S 1 500 500 0")
	write(501, "501 (sleep) S 500 501 500 0") // another group, same session
	write(502, "502 (x) S 1 502 900 0")
	if err := os.MkdirAll(filepath.Join(dir, "self"), 0o755); err != nil {
		t.Fatal(err)
	}
	got, err := sessionMembers(dir, 500)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 2 {
		t.Fatalf("members %v", got)
	}
}

// L4: a full input queue does not stop the terminal reader: a resize after it
// is applied.
func TestAResizeIsAppliedWhileTheInputQueueIsFull(t *testing.T) {
	e := newEnv(t, nil)
	e.configure(nil, sh(`sleep 20`)...) // never reads its input
	h := e.connect()
	if err := e.r.Start(ttys()); err != nil {
		t.Fatal(err)
	}
	// More than the terminal and the queue (1 MiB) take, less than the intake adds.
	for i := 0; i < 44; i++ {
		h.send(proto.TerminalData{Bytes: make([]byte, 30000)})
	}
	h.send(proto.TerminalResize{Columns: 111, Rows: 22})
	waitFor(t, func() bool {
		e.terms.mu.Lock()
		defer e.terms.mu.Unlock()
		for _, r := range e.terms.resizes {
			if r == [2]uint16{22, 111} {
				return true
			}
		}
		return false
	})
}

// L5: after the hub was shut down the exit frame is still queued and sent.
func TestTheExitFrameIsSentAfterShutdown(t *testing.T) {
	h := newHub(1024, func(string, ...any) {})
	if !h.push(proto.TerminalTypeData, []byte("x")) {
		t.Fatal("push")
	}
	h.shutdown()
	if h.push(proto.TerminalTypeData, []byte("y")) {
		t.Fatal("data accepted after shutdown")
	}
	h.finish(7, 0)
	guest, host := net.Pipe()
	defer func() { _ = host.Close() }()
	h.attach(guest)
	go h.write(guest)
	rd := proto.NewTerminalReader(host)
	_ = host.SetReadDeadline(time.Now().Add(5 * time.Second))
	f, err := rd.ReadFrame()
	if err != nil {
		t.Fatal(err)
	}
	m, err := proto.DecodeTerminalFrame(f, proto.FromGuest)
	if err != nil {
		t.Fatal(err)
	}
	if x, ok := m.(proto.TerminalExit); !ok || x.Code != 7 {
		t.Fatalf("frame %#v", m)
	}
	select {
	case <-h.exitWritten:
	case <-time.After(time.Second):
		t.Fatal("exitWritten not closed")
	}
}
