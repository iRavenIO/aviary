package pod

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"os"
	"os/exec"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/guest/linux/internal/podfiles"
)

// podMain is what the tests of the real machine do first.
var podMain func()

// TestMain stands in for the process that moves files.
func TestMain(m *testing.M) {
	if len(os.Args) >= 2 && os.Args[1] == FilesCommand {
		os.Exit(podfiles.Serve(os.Stdin, os.Stdout, slices.Contains(os.Args[2:], FilesLive)))
	}
	if len(os.Args) >= 2 && os.Args[1] == "stopped" {
		_ = syscall.Kill(os.Getpid(), syscall.SIGSTOP) // as a program can do to it
	}
	if len(os.Args) >= 2 && os.Args[1] == "cloned" {
		var asked bytes.Buffer
		m, _ := link.ReadMessage(io.TeeReader(os.Stdin, &asked), link.FilesChannel, link.KeeperSide)
		if _, is := m.(link.Clone); is {
			_ = link.WriteMessage(os.Stdout, link.Cloned{Commit: strings.Repeat("ab", 32)})
			os.Exit(0)
		}
		os.Exit(podfiles.Serve(io.MultiReader(&asked, os.Stdin), os.Stdout, false))
	}
	if podMain != nil {
		podMain()
	}
	os.Exit(m.Run())
}

const patience = 20 * time.Second

func within(t testing.TB) context.Context {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), patience)
	t.Cleanup(cancel)
	return ctx
}

func eventually(t *testing.T, what string, ready func() bool) {
	t.Helper()
	for until := time.Now().Add(patience); !ready(); time.Sleep(5 * time.Millisecond) {
		if time.Now().After(until) {
			t.Fatalf("it never came to this: %s", what)
		}
	}
}

// fakeDevice is a network device. What the program sends goes into sent.
type fakeDevice struct {
	sent  chan []byte
	got   chan []byte
	mu    sync.Mutex
	on    bool
	calls int
}

func newFakeDevice() *fakeDevice {
	return &fakeDevice{sent: make(chan []byte), got: make(chan []byte, 100)}
}

func (d *fakeDevice) Read(p []byte) (int, error) { return copy(p, <-d.sent), nil }

func (d *fakeDevice) Write(p []byte) (int, error) {
	d.got <- append([]byte{}, p...)
	return len(p), nil
}

func (d *fakeDevice) Carrier(on bool) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.on, d.calls = on, d.calls+1
	return nil
}

func (d *fakeDevice) plugged() bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.on
}

// fakeMachine starts real programs of this computer, as the user of the test.
type fakeMachine struct {
	started atomic.Int64 // calls of Start
	dev     *fakeDevice
	reached []string
	closed  func() bool  // nil: the canary is closed
	probed  atomic.Int64 // calls of Probe
	// answering, when it gives no nil, answers in the place of reached, and the call is not counted.
	answering func([]string) []string
	buildIt   func(context.Context) error
	startIt   func(context.Context) error
	dropsIt   func(context.Context)
	window    int           // of both ends of the link; 0 is that of the library
	asked     atomic.Uint64 // how often Drops was called

	mu        sync.Mutex
	procs     map[*fakeProcess]struct{}
	drops     uint64
	filesIt   func()
	filesGone int
	sigs      []syscall.Signal
	says      func(mode string) // what Modes was given
	signs     func(context.Context, []byte) []byte
}

func (m *fakeMachine) CanaryClosed(context.Context, string) bool {
	return m.closed == nil || m.closed()
}

func (m *fakeMachine) Probe(_ context.Context, all []string) []string {
	if m.answering != nil {
		if got := m.answering(all); got != nil {
			return got
		}
	}
	m.probed.Add(1)
	return m.reached
}

func (m *fakeMachine) Build(ctx context.Context, _ link.Configure) (Device, error) {
	if m.buildIt != nil {
		if err := m.buildIt(ctx); err != nil {
			return nil, err
		}
	}
	return m.dev, nil
}

func (m *fakeMachine) Drops(ctx context.Context) (uint64, error) {
	m.asked.Add(1)
	if m.dropsIt != nil {
		m.dropsIt(ctx)
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.drops, nil
}

func (m *fakeMachine) Modes(said func(mode string)) (stop func(), err error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.says = said
	return func() {}, nil
}

func (m *fakeMachine) Signs(_ func(string, ...any), ask func(context.Context, []byte) []byte) (stop func(), err error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.signs = ask
	return func() {}, nil
}

func (m *fakeMachine) SignalAll(sig syscall.Signal) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if sig != 0 {
		m.sigs = append(m.sigs, sig)
	}
	if len(m.procs) == 0 {
		return syscall.ESRCH
	}
	for p := range m.procs {
		_ = p.Signal(sig)
	}
	return nil
}

func (m *fakeMachine) Halt(on bool) error {
	sig := syscall.SIGCONT
	if on {
		sig = syscall.SIGSTOP
	}
	_ = m.SignalAll(sig)
	return nil
}

// waitedFiles is how many processes for files ended and were waited for.
func (m *fakeMachine) waitedFiles() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.filesGone
}

func (m *fakeMachine) beforeFiles(f func()) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.filesIt = f
}

func (m *fakeMachine) count() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return len(m.procs)
}

type fakeProcess struct {
	files   bool
	m       *fakeMachine
	cmd     *exec.Cmd
	in      io.WriteCloser
	out     *os.File
	err     *os.File
	resized chan link.Size
}

func (m *fakeMachine) Start(ctx context.Context, s link.Start) (Process, error) {
	m.mu.Lock()
	hold := m.filesIt
	m.mu.Unlock()
	if hold != nil && s.ID == "files" {
		hold()
	}
	m.started.Add(1)
	if m.startIt != nil {
		if err := m.startIt(ctx); err != nil {
			return nil, err
		}
	}
	p := &fakeProcess{m: m, files: s.ID == "files", resized: make(chan link.Size, 10)}
	p.cmd = exec.Command(s.Argv[0], s.Argv[1:]...)
	p.cmd.Env, p.cmd.Dir = s.Env, s.Dir
	p.cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	var err error
	if s.Input {
		if p.in, err = p.cmd.StdinPipe(); err != nil {
			return nil, err
		}
	}
	var w [2]*os.File
	if p.out, w[0], err = os.Pipe(); err != nil {
		return nil, err
	}
	if p.err, w[1], err = os.Pipe(); err != nil {
		return nil, err
	}
	p.cmd.Stdout, p.cmd.Stderr = w[0], w[1]
	err = p.cmd.Start()
	_, _ = w[0].Close(), w[1].Close()
	if err != nil {
		return nil, err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	m.procs[p] = struct{}{}
	return p, nil
}

func (p *fakeProcess) Input() io.WriteCloser           { return p.in }
func (p *fakeProcess) Outputs() (Output, Output)       { return p.out, p.err }
func (p *fakeProcess) Signal(sig syscall.Signal) error { return syscall.Kill(-p.cmd.Process.Pid, sig) }
func (p *fakeProcess) Resize(s link.Size) error        { p.resized <- s; return nil }

func (p *fakeProcess) Wait() (int, int) {
	_ = p.cmd.Wait()
	p.m.mu.Lock()
	delete(p.m.procs, p)
	if p.files {
		p.m.filesGone++
	}
	p.m.mu.Unlock()
	if ws := p.cmd.ProcessState.Sys().(syscall.WaitStatus); ws.Signaled() {
		return 0, int(ws.Signal())
	}
	return p.cmd.ProcessState.ExitCode(), 0
}

// pod is a Guest that runs, and what it needs to reach a keeper of the test.
type pod struct {
	t       *testing.T
	machine *fakeMachine
	keeper  *keeper
	guestID link.Config
	keepID  link.Config
	result  chan error
	cancel  context.CancelFunc

	mu     sync.Mutex
	to     *link.Link // where the next connection goes; nil refuses it
	conns  []net.Conn // of the guest, in the order of dialling
	closed bool
}

// keeper is the other end of one link.
type keeper struct {
	t       *testing.T
	link    *link.Link
	control *link.Stream
	hello   link.Hello

	mu      sync.Mutex
	streams map[string]*link.Stream
	came    chan struct{}
}

func startPod(t *testing.T, m *fakeMachine, shape func(*Config)) *pod {
	t.Helper()
	if m.dev == nil {
		m.dev = newFakeDevice()
	}
	m.procs = map[*fakeProcess]struct{}{}
	gc, gp, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	kc, kp, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	p := &pod{
		t: t, machine: m, result: make(chan error, 1),
		guestID: link.Config{Identity: gc, Peer: kp, Window: m.window}, keepID: link.Config{Identity: kc, Peer: gp, Window: m.window},
	}
	p.newKeeper()
	cfg := Config{
		Dial:    func() (*link.Link, error) { return link.Guest(p.guestID, p.dial) },
		Machine: m, Version: "test", Logf: t.Logf,
		Grace: 5 * time.Second, Report: 20 * time.Millisecond, Pause: 10 * time.Millisecond, Wait: patience,
		Files: []string{os.Args[0], FilesCommand}, State: t.TempDir() + "/state",
	}
	if shape != nil {
		shape(&cfg)
	}
	ctx, cancel := context.WithCancel(context.Background())
	p.cancel = cancel
	done := make(chan struct{})
	go func() {
		defer close(done)
		p.result <- NewGuest(cfg).Run(ctx)
	}()
	t.Cleanup(func() {
		cancel()
		<-done // also since Logf must not be used after the test
		p.mu.Lock()
		to := p.to
		p.mu.Unlock()
		if to != nil {
			_ = to.Close()
		}
	})
	return p
}

func (p *pod) dial(context.Context) (net.Conn, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.to == nil || p.closed {
		return nil, errors.New("nobody listens")
	}
	a, b := net.Pipe()
	p.conns = append(p.conns, a)
	go func(l *link.Link) { _ = l.Attach(b) }(p.to)
	return a, nil
}

// cut breaks one connection of the present link, 0 for Main and 1 for Frames, and lets none come back.
func (p *pod) cut(lane int) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.closed = true
	_ = p.conns[lane].Close()
}

func (p *pod) mend() {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.closed = false
}

// newKeeper takes the place of the keeper there was.
func (p *pod) newKeeper() {
	p.t.Helper()
	l, err := link.Keeper(p.keepID)
	if err != nil {
		p.t.Fatal(err)
	}
	p.keeper = &keeper{t: p.t, link: l, streams: map[string]*link.Stream{}, came: make(chan struct{}, 1000)}
	p.mu.Lock()
	defer p.mu.Unlock()
	p.to = l
}

// greet opens control and reads the hello.
func (k *keeper) greet() *keeper {
	k.t.Helper()
	var err error
	if k.control, err = k.link.OpenChannel(within(k.t), link.ControlChannel, ""); err != nil {
		k.t.Fatal(err)
	}
	for _, lane := range []link.Lane{link.Main, link.Frames} {
		go func() {
			for {
				s, err := k.link.Accept(context.Background(), lane)
				if err != nil {
					return
				}
				k.mu.Lock()
				k.streams[s.Label()] = s
				k.mu.Unlock()
				k.came <- struct{}{}
			}
		}()
	}
	k.hello = want[link.Hello](k)
	return k
}

func (k *keeper) configure() *keeper {
	k.t.Helper()
	k.send(link.Configure{MAC: "02:00:00:00:00:01"})
	if c := want[link.Configured](k); c.Error != "" || len(c.Reached) != 0 {
		k.t.Fatalf("configured: %+v", c)
	}
	return k
}

func (k *keeper) send(m link.Message) {
	k.t.Helper()
	if err := link.WriteMessage(k.control, m); err != nil {
		k.t.Fatal(err)
	}
}

func want[T link.Message](k *keeper) T {
	k.t.Helper()
	type answer struct {
		m   link.Message
		err error
	}
	got := make(chan answer, 1)
	go func() {
		m, err := link.ReadMessage(k.control, link.ControlChannel, link.GuestSide)
		got <- answer{m, err}
	}()
	var none T
	select {
	case a := <-got:
		m, ok := a.m.(T)
		if !ok {
			k.t.Fatalf("got %T %+v, %v; want %T", a.m, a.m, a.err, none)
		}
		return m
	case <-time.After(patience):
		k.t.Fatalf("no %T came", none)
	}
	return none
}

// stream gives the newest stream with a label.
func (k *keeper) stream(label string) *link.Stream {
	k.t.Helper()
	for {
		k.mu.Lock()
		s := k.streams[label]
		k.mu.Unlock()
		if s != nil {
			return s
		}
		select {
		case <-k.came:
		case <-time.After(patience):
			k.t.Fatalf("the stream %q did not come", label)
		}
	}
}

func (k *keeper) forget(label string) {
	k.mu.Lock()
	defer k.mu.Unlock()
	delete(k.streams, label)
}

func (k *keeper) all(label string) string {
	k.t.Helper()
	s := k.stream(label)
	if err := s.CloseWrite(); err != nil {
		k.t.Fatal(err)
	}
	b, err := io.ReadAll(s)
	if err != nil {
		k.t.Fatalf("%s: %v", label, err)
	}
	return string(b)
}

// wantFault waits until the guest ended the link because the keeper broke the protocol.
func (k *keeper) wantFault() {
	k.t.Helper()
	select {
	case <-k.link.Done():
	case <-time.After(patience):
		k.t.Fatal("the link goes on")
	}
	var end *link.EndedError
	if err := k.link.Err(); !errors.As(err, &end) || end.Code != link.EndFault {
		k.t.Fatalf("the link ended with: %v", err)
	}
}

func shell(id, script string) link.Start {
	return link.Start{ID: id, Argv: []string{"/bin/sh", "-c", script}, Dir: "/", Env: []string{"PATH=/usr/bin:/bin"}}
}
