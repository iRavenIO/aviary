package agent

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/agent/agenttest"
	"github.com/iRavenIO/aviary/guest/linux/internal/clean"
	"github.com/iRavenIO/aviary/guest/linux/internal/manifest"
	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
	"github.com/iRavenIO/aviary/guest/linux/internal/provision"
)

const wait = 10 * time.Second

// fakeDpkg answers dpkg-query like a small Ubuntu image.
type fakeDpkg struct{}

func (fakeDpkg) Run(_ context.Context, name string, _ ...string) ([]byte, error) {
	if name != "dpkg-query" {
		return nil, errors.New("unexpected command " + name)
	}
	return []byte("coreutils\t9.4-3ubuntu6\tarm64\nbash\t5.2.21-2ubuntu4\tarm64\n"), nil
}

// syncBuffer is the console of a test guest.
type syncBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuffer) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.String()
}

type fixture struct {
	t         *testing.T
	root      string
	console   *syncBuffer
	listeners map[uint32]*agenttest.Listener
	poweroffs chan struct{}
	agent     *Agent
}

func writeFile(t *testing.T, path, text string, mode os.FileMode) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(text), mode); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(path, mode); err != nil {
		t.Fatal(err)
	}
}

// newFixture makes a guest root in a temporary folder and serves an agent on
// in-memory listeners. edit may change the configuration first.
func newFixture(t *testing.T, edit func(*Config)) *fixture {
	t.Helper()
	root := t.TempDir()
	writeFile(t, filepath.Join(root, "etc/os-release"), "NAME=\"Ubuntu\"\nPRETTY_NAME=\"Ubuntu 24.04.3 LTS\"\nID=ubuntu\n", 0o644)
	writeFile(t, filepath.Join(root, "proc/stat"), "cpu  1 2 3 4\nbtime 1763600000\nprocesses 99\n", 0o444)
	writeFile(t, filepath.Join(root, "etc/aviary/image.json"), `{"imageId": "img_01JDTEST"}`, 0o644)
	writeFile(t, filepath.Join(root, "usr/bin/su"), "su", 0o755|os.ModeSetuid)
	writeFile(t, filepath.Join(root, "tmp/build-left-this"), "x", 0o644)
	if err := os.MkdirAll(filepath.Join(root, "root"), 0o700); err != nil {
		t.Fatal(err)
	}

	f := &fixture{
		t:         t,
		root:      root,
		console:   &syncBuffer{},
		listeners: map[uint32]*agenttest.Listener{},
		poweroffs: make(chan struct{}, 4),
	}
	collector := &manifest.Collector{Root: root, Runner: fakeDpkg{}}
	cleaner := &clean.Cleaner{Root: root}
	ca := &provision.CA{Root: root}
	cfg := Config{
		Version: "1.2.3+abcdef012345",
		Root:    root,
		IsHost:  agenttest.IsHost,
		Steps: &provision.Runner{
			Dir:       filepath.Join(root, "root"),
			ScriptDir: filepath.Join(root, "var/lib/aviary/steps"),
			Grace:     500 * time.Millisecond,
		},
		InstallCA: ca.Install,
		Manifest: func(ctx context.Context) (proto.Manifest, error) {
			m, err := collector.Collect(ctx)
			return ManifestFrom(m), err
		},
		Clean: func(ctx context.Context, projectPath string) error {
			_, err := cleaner.Clean(ctx, projectPath)
			return err
		},
		Poweroff: func(context.Context) error {
			f.poweroffs <- struct{}{}
			return nil
		},
		Heartbeat: time.Hour,
		Log:       f.console,
	}
	if edit != nil {
		edit(&cfg)
	}
	a, err := New(cfg)
	if err != nil {
		t.Fatal(err)
	}
	f.agent = a
	ls := map[uint32]net.Listener{}
	for _, port := range []uint32{proto.PortControl, proto.PortTerminal, proto.PortEvents, proto.PortBulk, proto.PortShell, proto.PortSSH, proto.PortBrowser} {
		l := agenttest.NewListener(port)
		f.listeners[port] = l
		ls[port] = l
	}
	ctx, cancel := context.WithCancel(context.Background())
	served := make(chan error, 1)
	go func() { served <- a.Serve(ctx, ls) }()
	t.Cleanup(func() {
		cancel()
		select {
		case err := <-served:
			if err != nil {
				t.Errorf("Serve: %v", err)
			}
		case <-time.After(wait):
			t.Errorf("Serve did not return after the cancel")
		}
	})
	return f
}

// host is the test's side of the channels.
type host struct {
	t       *testing.T
	control net.Conn
	events  net.Conn
	msgs    chan proto.GuestControl // every control message, heartbeats too
	ctlEnd  chan error
	evs     chan proto.StepOutput
	evEnd   chan error
}

func (f *fixture) dial(port uint32, cid uint32) net.Conn {
	f.t.Helper()
	c, err := f.listeners[port].Dial(cid)
	if err != nil {
		f.t.Fatal(err)
	}
	f.t.Cleanup(func() { _ = c.Close() })
	return c
}

// connectControl opens the control channel as the host and reads it.
func (f *fixture) connectControl(h *host) {
	h.control = f.dial(proto.PortControl, agenttest.HostCID)
	h.msgs = make(chan proto.GuestControl, 1024)
	h.ctlEnd = make(chan error, 1)
	go func(c net.Conn, msgs chan proto.GuestControl, end chan error) {
		r := proto.NewReader(c)
		for {
			fr, err := r.ReadFrame()
			if err != nil {
				end <- err
				return
			}
			m, err := proto.DecodeGuestControlFrame(fr)
			if err != nil {
				end <- err
				return
			}
			msgs <- m
		}
	}(h.control, h.msgs, h.ctlEnd)
}

// connectEvents opens the events channel as the host and reads it. With
// ack set, every event is acknowledged at once.
func (f *fixture) connectEvents(h *host, ack bool) {
	h.events = f.dial(proto.PortEvents, agenttest.HostCID)
	h.evs = make(chan proto.StepOutput, 1<<16)
	h.evEnd = make(chan error, 1)
	go func(c net.Conn, evs chan proto.StepOutput, end chan error) {
		r := proto.NewReader(c)
		for {
			fr, err := r.ReadFrame()
			if err != nil {
				end <- err
				return
			}
			e, err := proto.DecodeGuestEventFrame(fr)
			if err != nil {
				end <- err
				return
			}
			out := e.(proto.StepOutput)
			evs <- out
			if ack {
				if err := proto.WriteMessage(c, proto.Ack{Sequence: out.Sequence}); err != nil {
					end <- err
					return
				}
			}
		}
	}(h.events, h.evs, h.evEnd)
}

func (f *fixture) connect(ack bool) *host {
	h := &host{t: f.t}
	f.connectControl(h)
	f.connectEvents(h, ack)
	return h
}

func (h *host) send(m proto.HostControl) {
	h.t.Helper()
	if err := proto.WriteMessage(h.control, m); err != nil {
		h.t.Fatal(err)
	}
}

// next returns the next control message that is not a heartbeat.
func (h *host) next() proto.GuestControl {
	h.t.Helper()
	timeout := time.After(wait)
	for {
		select {
		case m := <-h.msgs:
			if _, ok := m.(proto.Heartbeat); ok {
				continue
			}
			return m
		case err := <-h.ctlEnd:
			h.t.Fatalf("control channel ended: %v", err)
		case <-timeout:
			h.t.Fatal("no control message")
		}
	}
}

func (h *host) hello() proto.Hello {
	h.t.Helper()
	m := h.next()
	hello, ok := m.(proto.Hello)
	if !ok {
		h.t.Fatalf("first message is %s, not hello", m.Type())
	}
	return hello
}

func (h *host) stepResult(index int64) proto.StepResult {
	h.t.Helper()
	m := h.next()
	r, ok := m.(proto.StepResult)
	if !ok || r.Index != index {
		h.t.Fatalf("got %#v, want stepResult %d", m, index)
	}
	return r
}

func (h *host) status(state string) {
	h.t.Helper()
	m := h.next()
	if s, ok := m.(proto.Status); !ok || s.State != state {
		h.t.Fatalf("got %#v, want status %s", m, state)
	}
}

// output collects events until want is in the output of the step with
// index, then returns every event read.
func (h *host) output(index int64, want string) []proto.StepOutput {
	h.t.Helper()
	var all []proto.StepOutput
	var text strings.Builder
	timeout := time.After(wait)
	for !strings.Contains(text.String(), want) {
		select {
		case e := <-h.evs:
			all = append(all, e)
			if e.Index == index {
				text.Write(e.Data)
			}
		case err := <-h.evEnd:
			h.t.Fatalf("events channel ended: %v (have %q)", err, text.String())
		case <-timeout:
			h.t.Fatalf("no output %q from step %d (have %q)", want, index, text.String())
		}
	}
	return all
}

// endedBeforeAnyByte waits for the end of a connection the guest refused:
// it sends nothing at all, not even hello.
func endedBeforeAnyByte(t *testing.T, c net.Conn) {
	t.Helper()
	_ = c.SetReadDeadline(time.Now().Add(wait))
	n, err := c.Read(make([]byte, 1))
	if n != 0 || !errors.Is(err, io.EOF) {
		t.Fatalf("read %d bytes, %v; want the end of the stream at once", n, err)
	}
}

func (f *fixture) poweredOff() {
	f.t.Helper()
	select {
	case <-f.poweroffs:
	case <-time.After(wait):
		f.t.Fatal("poweroff was not called")
	}
}

func TestBuildSession(t *testing.T) {
	f := newFixture(t, nil)
	h := f.connect(true)

	hello := h.hello()
	want := proto.Hello{
		ProtocolNumber: proto.ProtocolNumber,
		GuestVersion:   "1.2.3+abcdef012345",
		OS:             "Ubuntu 24.04.3 LTS",
		BootTime:       1763600000 * 1_000_000,
		ImageID:        "img_01JDTEST",
		// A new run's own id, and no answer made yet.
		GuestInstanceID: f.agent.instance,
		NextAnswer:      1,
	}
	if hello != want {
		t.Fatalf("hello %+v, want %+v", hello, want)
	}

	h.send(proto.ConfigureBuild{BuildID: "build_01JDTEST", Environment: map[string]string{"GREETING": "hello from the build"}})
	if m := h.next(); m.Type() != "ready" {
		t.Fatalf("configureBuild answered %#v", m)
	}

	h.send(proto.ProvisionStep{Index: 0, Name: "packages", TimeoutMs: 60_000,
		Script: "echo \"$GREETING\"\necho warning >&2\nfor i in $(seq 1 300); do echo \"line $i\"; done\n"})
	if r := h.stepResult(0); r.ExitCode != 0 {
		t.Fatalf("step 0 exit %d", r.ExitCode)
	}
	h.send(proto.ProvisionStep{Index: 1, Name: "failing step", TimeoutMs: 60_000,
		Script: "echo before\nexit 1\necho after\n"})
	if r := h.stepResult(1); r.ExitCode != 1 {
		t.Fatalf("step 1 exit %d", r.ExitCode)
	}

	events := h.output(1, "before\n")
	var out0, err0, out1 strings.Builder
	last := int64(0)
	seenStep1 := false
	for _, e := range events {
		if e.Sequence != last+1 {
			t.Fatalf("sequence %d after %d", e.Sequence, last)
		}
		last = e.Sequence
		switch {
		case e.Index == 0 && seenStep1:
			t.Fatal("output of step 0 came after output of step 1")
		case e.Index == 0 && e.Stream == proto.StreamStdout:
			out0.Write(e.Data)
		case e.Index == 0:
			err0.Write(e.Data)
		case e.Index == 1:
			seenStep1 = true
			out1.Write(e.Data)
		}
	}
	var lines strings.Builder
	lines.WriteString("hello from the build\n")
	for i := 1; i <= 300; i++ {
		lines.WriteString("line " + strconv.Itoa(i) + "\n")
	}
	if out0.String() != lines.String() {
		t.Fatalf("step 0 stdout out of order or incomplete:\n%q", out0.String())
	}
	if err0.String() != "warning\n" {
		t.Fatalf("step 0 stderr %q", err0.String())
	}
	if strings.Contains(out1.String(), "after") {
		t.Fatal("step 1 went on after exit 1")
	}

	h.send(proto.CollectManifest{})
	m := h.next()
	man, ok := m.(proto.Manifest)
	if !ok {
		t.Fatalf("collectManifest answered %#v", m)
	}
	if len(man.Packages) != 2 || man.Packages[0] != (proto.ManifestPackage{Name: "bash", Version: "5.2.21-2ubuntu4", Architecture: "arm64"}) {
		t.Fatalf("packages %+v", man.Packages)
	}
	if len(man.RuntimeVersions) != 0 || len(man.SetuidFiles) != 1 || man.SetuidFiles[0].Path != "/usr/bin/su" ||
		!proto.ValidSetuidMode(man.SetuidFiles[0].Mode) || man.SetuidFiles[0].Mode[0] != '4' {
		t.Fatalf("manifest %+v", man)
	}

	h.send(proto.CleanImage{ProjectPath: "/Users/someone/project"})
	h.status(StateCleaned)
	if _, err := os.Stat(filepath.Join(f.root, "tmp/build-left-this")); !os.IsNotExist(err) {
		t.Fatalf("cleanImage left /tmp: %v", err)
	}
	if _, err := os.Stat(filepath.Join(f.root, "var/lib/aviary")); !os.IsNotExist(err) {
		t.Fatalf("cleanImage left the state folder: %v", err)
	}

	h.send(proto.Poweroff{})
	f.poweredOff()
	if s := f.console.String(); strings.Contains(s, "hello from the build") {
		t.Fatal("an environment value reached the console")
	}
}

func TestCleanImageFailsWhenTheProjectPathExists(t *testing.T) {
	f := newFixture(t, nil)
	h := f.connect(true)
	h.hello()
	h.send(proto.ProvisionStep{Index: 0, Name: "bad step", TimeoutMs: 60_000, Script: "true\n"})
	h.stepResult(0)
	writeFile(t, filepath.Join(f.root, "Users/someone/project/file"), "x", 0o644)
	h.send(proto.CleanImage{ProjectPath: "/Users/someone/project"})
	h.status(StateCleanFailed)
	if !strings.Contains(f.console.String(), "cleanImage failed") {
		t.Fatalf("console %q", f.console.String())
	}
}

func TestStepWithoutConfigureBuildRuns(t *testing.T) {
	f := newFixture(t, nil)
	h := f.connect(true)
	h.hello()
	h.send(proto.ProvisionStep{Index: 0, Name: "verify", TimeoutMs: 60_000, Script: "echo \"$HOME\"\n"})
	if r := h.stepResult(0); r.ExitCode != 0 {
		t.Fatalf("exit %d", r.ExitCode)
	}
	h.output(0, "/root\n")
}

func TestConfigureBuildWithABadCA(t *testing.T) {
	f := newFixture(t, nil)
	h := f.connect(true)
	h.hello()
	h.send(proto.ConfigureBuild{BuildID: "build_1", CACertificate: "not a certificate", Environment: map[string]string{}})
	h.status(StateConfigureFailed)
}

func TestConfigureBuildWaitsForTheNetworkBeforeReady(t *testing.T) {
	var waited atomic.Int32
	f := newFixture(t, func(c *Config) {
		c.WaitNetwork = func(context.Context) error {
			waited.Add(1)
			return nil
		}
	})
	h := f.connect(true)
	h.hello()
	h.send(proto.ConfigureBuild{BuildID: "build_1", Environment: map[string]string{}})
	if m := h.next(); m.Type() != "ready" {
		t.Fatalf("configureBuild answered %#v", m)
	}
	if waited.Load() != 1 {
		t.Fatalf("the network wait ran %d times before ready", waited.Load())
	}
	if !strings.Contains(f.console.String(), "network up after") {
		t.Fatalf("console %q", f.console.String())
	}
}

func TestConfigureBuildGoesOnWithoutANetwork(t *testing.T) {
	f := newFixture(t, func(c *Config) {
		c.WaitNetwork = func(context.Context) error { return errors.New("no default route after 20s") }
	})
	h := f.connect(true)
	h.hello()
	h.send(proto.ConfigureBuild{BuildID: "build_1", Environment: map[string]string{}})
	if m := h.next(); m.Type() != "ready" {
		t.Fatalf("configureBuild answered %#v", m)
	}
	if !strings.Contains(f.console.String(), "the network is not up: no default route") {
		t.Fatalf("console %q", f.console.String())
	}
}

func TestCollectManifestFailure(t *testing.T) {
	f := newFixture(t, func(c *Config) {
		c.Manifest = func(context.Context) (proto.Manifest, error) {
			return proto.Manifest{}, errors.New("dpkg-query: not found")
		}
	})
	h := f.connect(true)
	h.hello()
	h.send(proto.CollectManifest{})
	h.status(StateManifestFailed)
}

func TestStepTimeoutKillsItsTree(t *testing.T) {
	f := newFixture(t, nil)
	h := f.connect(true)
	h.hello()
	start := time.Now()
	h.send(proto.ProvisionStep{Index: 3, Name: "hangs", TimeoutMs: 400,
		Script: "sleep 300 &\necho \"child $!\"\nsleep 300\n"})
	r := h.stepResult(3)
	if r.ExitCode != -1 {
		t.Fatalf("exit %d", r.ExitCode)
	}
	if time.Since(start) > 5*time.Second || r.DurationMs < 400 {
		t.Fatalf("duration %d ms, elapsed %v", r.DurationMs, time.Since(start))
	}
	h.output(3, "timed out")
}

func TestPoweroffMidStepStopsTheStep(t *testing.T) {
	f := newFixture(t, nil)
	h := f.connect(true)
	h.hello()
	h.send(proto.ProvisionStep{Index: 0, Name: "long", TimeoutMs: 3_600_000, Script: "echo started\nsleep 300\n"})
	h.send(proto.ProvisionStep{Index: 1, Name: "queued", TimeoutMs: 60_000, Script: "echo queued-ran\n"})
	h.output(0, "started\n")
	h.send(proto.Poweroff{})
	if r := h.stepResult(0); r.ExitCode != -1 {
		t.Fatalf("exit %d", r.ExitCode)
	}
	f.poweredOff()
	time.Sleep(200 * time.Millisecond)
	select {
	case m := <-h.msgs:
		if _, ok := m.(proto.Heartbeat); !ok {
			t.Fatalf("after poweroff the guest sent %#v", m)
		}
	default:
	}
	if !strings.Contains(f.console.String(), "dropped provisionStep") {
		t.Fatalf("the queued step was not dropped: %q", f.console.String())
	}
}

func TestSecondControlConnectionIsRefused(t *testing.T) {
	f := newFixture(t, nil)
	h := f.connect(true)
	h.hello()

	second := f.dial(proto.PortControl, agenttest.HostCID)
	endedBeforeAnyByte(t, second)

	// The first connection still works.
	h.send(proto.ProvisionStep{Index: 0, Name: "still", TimeoutMs: 60_000, Script: "true\n"})
	h.stepResult(0)

	// After it closes, a new one is taken and greeted.
	_ = h.control.Close()
	deadline := time.Now().Add(wait)
	for {
		h2 := &host{t: t}
		f.connectControl(h2)
		select {
		case m := <-h2.msgs:
			if _, ok := m.(proto.Hello); !ok {
				t.Fatalf("first message %#v", m)
			}
			return
		case <-h2.ctlEnd:
			// The old connection had not closed yet on the guest's side.
			if time.Now().After(deadline) {
				t.Fatal("no new control connection was taken")
			}
			time.Sleep(20 * time.Millisecond)
		case <-time.After(wait):
			t.Fatal("no hello on the new connection")
		}
	}
}

func TestSecondEventsConnectionIsRefused(t *testing.T) {
	f := newFixture(t, nil)
	h := f.connect(true)
	h.hello()
	h.send(proto.ProvisionStep{Index: 0, Name: "s", TimeoutMs: 60_000, Script: "echo x\n"})
	h.stepResult(0)
	h.output(0, "x\n")
	second := f.dial(proto.PortEvents, agenttest.HostCID)
	endedBeforeAnyByte(t, second)
}

func TestPeerThatIsNotTheHostIsRefused(t *testing.T) {
	f := newFixture(t, nil)
	for _, port := range []uint32{proto.PortControl, proto.PortEvents, proto.PortTerminal, proto.PortBulk} {
		for _, cid := range []uint32{1, 3, 4, 0xFFFFFFFF} {
			c := f.dial(port, cid)
			endedBeforeAnyByte(t, c)
		}
	}
	if !strings.Contains(f.console.String(), "not the host") {
		t.Fatalf("console %q", f.console.String())
	}
	// A refused peer does not take the slot: the host still gets in.
	h := f.connect(true)
	h.hello()
}

func TestRunVMMessagesAreRefused(t *testing.T) {
	f := newFixture(t, nil)
	for _, payload := range []string{
		`{"columns":80,"rows":24,"term":"xterm-256color","type":"startAgent"}`,
		`{"errors":0,"loadedRules":0,"type":"sensorState"}`,
		// flush is known since protocol 2; one with a bad token or an extra
		// field is still refused.
		`{"token":"t 1","type":"flush"}`,
		`{"pid":1,"token":"t1","type":"flush"}`,
	} {
		h := &host{t: t}
		deadline := time.Now().Add(wait)
		for {
			f.connectControl(h)
			select {
			case <-h.msgs:
			case <-h.ctlEnd:
				// The previous connection had not closed yet.
				if time.Now().After(deadline) {
					t.Fatal("no control connection")
				}
				time.Sleep(20 * time.Millisecond)
				continue
			case <-time.After(wait):
				t.Fatal("no hello")
			}
			break
		}
		frame, err := proto.Frame{Type: proto.FrameTypeJSON, Payload: []byte(payload)}.Encode()
		if err != nil {
			t.Fatal(err)
		}
		if _, err := h.control.Write(frame); err != nil {
			t.Fatal(err)
		}
		select {
		case err := <-h.ctlEnd:
			if !errors.Is(err, io.EOF) {
				t.Fatalf("control ended with %v", err)
			}
		case <-time.After(wait):
			t.Fatalf("%s did not close the connection", payload)
		}
	}
	if !strings.Contains(f.console.String(), "refused a message") {
		t.Fatalf("console %q", f.console.String())
	}
}

func TestBrokenFrameClosesTheConnection(t *testing.T) {
	f := newFixture(t, nil)
	h := f.connect(true)
	h.hello()
	// A length of 1 MiB plus one.
	if _, err := h.control.Write([]byte{0x00, 0x10, 0x00, 0x01, 0x01}); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-h.ctlEnd:
		if !errors.Is(err, io.EOF) {
			t.Fatalf("control ended with %v", err)
		}
	case <-time.After(wait):
		t.Fatal("the oversize frame did not close the connection")
	}
}

func TestTerminalAndBulkCarryNothing(t *testing.T) {
	f := newFixture(t, nil)
	for _, port := range []uint32{proto.PortTerminal, proto.PortBulk} {
		endedBeforeAnyByte(t, f.dial(port, agenttest.HostCID))
	}
}

func TestHeartbeat(t *testing.T) {
	f := newFixture(t, func(c *Config) { c.Heartbeat = 20 * time.Millisecond })
	h := &host{t: t}
	f.connectControl(h)
	first := <-h.msgs
	if first.Type() != "hello" {
		t.Fatalf("first message %s", first.Type())
	}
	var last int64
	for n := 0; n < 3; n++ {
		select {
		case m := <-h.msgs:
			beat, ok := m.(proto.Heartbeat)
			if !ok {
				t.Fatalf("got %#v", m)
			}
			if beat.Sequence <= last || beat.Time <= 0 {
				t.Fatalf("heartbeat %+v after %d", beat, last)
			}
			last = beat.Sequence
		case <-time.After(wait):
			t.Fatal("no heartbeat")
		}
	}
	if last != 3 {
		t.Fatalf("sequence %d, want 3", last)
	}
}

func TestDefaultHeartbeatIsTwoSeconds(t *testing.T) {
	a, err := New(Config{Version: "1", IsHost: agenttest.IsHost,
		InstallCA: func(context.Context, string) error { return nil },
		Manifest:  func(context.Context) (proto.Manifest, error) { return proto.Manifest{}, nil },
		Clean:     func(context.Context, string) error { return nil },
		Poweroff:  func(context.Context) error { return nil }})
	if err != nil {
		t.Fatal(err)
	}
	if a.beat != 2*time.Second || HeartbeatInterval != 2*time.Second {
		t.Fatalf("heartbeat %v", a.beat)
	}
}

func TestAnswerIsHeldAcrossAReconnect(t *testing.T) {
	f := newFixture(t, nil)
	h := f.connect(true)
	h.hello()
	h.send(proto.ProvisionStep{Index: 5, Name: "slow", TimeoutMs: 60_000, Script: "sleep 0.5\necho done\n"})
	_ = h.control.Close()
	<-h.ctlEnd

	// Wait until the step ended while no control connection was open.
	h.output(5, "done\n")
	time.Sleep(200 * time.Millisecond)

	h2 := &host{t: t}
	f.connectControl(h2)
	h2.hello()
	if r := h2.stepResult(5); r.ExitCode != 0 {
		t.Fatalf("exit %d", r.ExitCode)
	}
}

func TestEventsAreSentAgainAfterAReconnect(t *testing.T) {
	f := newFixture(t, nil)
	h := &host{t: t}
	f.connectControl(h)
	h.hello()
	f.connectEvents(h, false)
	h.send(proto.ProvisionStep{Index: 0, Name: "s", TimeoutMs: 60_000, Script: "echo first\n"})
	h.stepResult(0)
	before := h.output(0, "first\n")
	_ = h.events.Close()
	<-h.evEnd

	deadline := time.Now().Add(wait)
	for {
		f.connectEvents(h, true)
		select {
		case e := <-h.evs:
			if e.Sequence != before[0].Sequence || string(e.Data) != "first\n" {
				t.Fatalf("resent %+v, want %+v", e, before[0])
			}
			return
		case <-h.evEnd:
			if time.Now().After(deadline) {
				t.Fatal("no new events connection")
			}
			time.Sleep(20 * time.Millisecond)
		case <-time.After(wait):
			t.Fatal("nothing was sent again")
		}
	}
}

func TestQueueLimitClosesTheConnection(t *testing.T) {
	f := newFixture(t, nil)
	h := f.connect(true)
	h.hello()
	h.send(proto.ProvisionStep{Index: 0, Name: "long", TimeoutMs: 3_600_000, Script: "echo started\nsleep 300\n"})
	h.output(0, "started\n")
	for i := 1; i <= QueueLimit+1; i++ {
		if err := proto.WriteMessage(h.control, proto.ProvisionStep{Index: int64(i), Name: "q", TimeoutMs: 1000, Script: "true\n"}); err != nil {
			break
		}
	}
	select {
	case err := <-h.ctlEnd:
		if !errors.Is(err, io.EOF) {
			t.Fatalf("control ended with %v", err)
		}
	case <-time.After(wait):
		t.Fatal("the flood did not close the connection")
	}
}

func TestHelloWithoutItsFiles(t *testing.T) {
	f := newFixture(t, nil)
	for _, p := range []string{"etc/os-release", "proc/stat", "etc/aviary/image.json"} {
		if err := os.Remove(filepath.Join(f.root, p)); err != nil {
			t.Fatal(err)
		}
	}
	h := &host{t: t}
	f.connectControl(h)
	hello := h.hello()
	if hello.ImageID != "" || hello.OS != FallbackOS {
		t.Fatalf("hello %+v", hello)
	}
	if got, want := hello.BootTime, f.agent.started.UnixMicro(); got != want {
		t.Fatalf("boot time %d, want the start %d", got, want)
	}
}

func TestHelloWithABadImageFile(t *testing.T) {
	for name, text := range map[string]string{
		"not JSON":   "imageId=x",
		"bad id":     `{"imageId": "../../etc/passwd"}`,
		"not string": `{"imageId": 5}`,
	} {
		t.Run(name, func(t *testing.T) {
			f := newFixture(t, nil)
			writeFile(t, filepath.Join(f.root, "etc/aviary/image.json"), text, 0o644)
			h := &host{t: t}
			f.connectControl(h)
			if hello := h.hello(); hello.ImageID != "" {
				t.Fatalf("image id %q", hello.ImageID)
			}
		})
	}
}

func TestNewChecksTheConfiguration(t *testing.T) {
	ok := Config{Version: "1.0.0", IsHost: agenttest.IsHost,
		InstallCA: func(context.Context, string) error { return nil },
		Manifest:  func(context.Context) (proto.Manifest, error) { return proto.Manifest{}, nil },
		Clean:     func(context.Context, string) error { return nil },
		Poweroff:  func(context.Context) error { return nil }}
	if _, err := New(ok); err != nil {
		t.Fatal(err)
	}
	bad := map[string]func(*Config){
		"no host check": func(c *Config) { c.IsHost = nil },
		"no poweroff":   func(c *Config) { c.Poweroff = nil },
		"no manifest":   func(c *Config) { c.Manifest = nil },
		"no clean":      func(c *Config) { c.Clean = nil },
		"no CA":         func(c *Config) { c.InstallCA = nil },
		"empty version": func(c *Config) { c.Version = "" },
		"space version": func(c *Config) { c.Version = "1 2" },
	}
	for name, edit := range bad {
		c := ok
		edit(&c)
		if _, err := New(c); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

func TestServeNeedsControlAndEvents(t *testing.T) {
	a, err := New(Config{Version: "1", IsHost: agenttest.IsHost,
		InstallCA: func(context.Context, string) error { return nil },
		Manifest:  func(context.Context) (proto.Manifest, error) { return proto.Manifest{}, nil },
		Clean:     func(context.Context, string) error { return nil },
		Poweroff:  func(context.Context) error { return nil }})
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	if err := a.Serve(ctx, map[uint32]net.Listener{proto.PortControl: agenttest.NewListener(proto.PortControl)}); err == nil {
		t.Fatal("served without the events channel")
	}
	if err := a.Serve(ctx, map[uint32]net.Listener{
		proto.PortControl: agenttest.NewListener(proto.PortControl),
		proto.PortEvents:  agenttest.NewListener(proto.PortEvents),
		1024:              agenttest.NewListener(1024),
	}); err == nil {
		t.Fatal("served an unknown port")
	}
}

func TestManifestFrom(t *testing.T) {
	got := ManifestFrom(manifest.Manifest{
		Packages: []manifest.Package{{Name: "bash", Version: "5.2", Architecture: "arm64"}},
		Setuid: []manifest.SpecialFile{
			{Path: "/usr/bin/su", Mode: "4755", Setuid: true},
			{Path: "/usr/bin/chage", Mode: "2755", Setgid: true},
		},
	})
	if len(got.Packages) != 1 || got.Packages[0] != (proto.ManifestPackage{Name: "bash", Version: "5.2", Architecture: "arm64"}) ||
		got.RuntimeVersions == nil {
		t.Fatalf("manifest %+v", got)
	}
	want := []proto.SetuidFile{{Path: "/usr/bin/su", Mode: "4755"}, {Path: "/usr/bin/chage", Mode: "2755"}}
	if !reflect.DeepEqual(got.SetuidFiles, want) {
		t.Fatalf("setuid files %+v", got.SetuidFiles)
	}
	if err := got.Validate(); err != nil {
		t.Fatal(err)
	}
}

func TestUnquote(t *testing.T) {
	for in, want := range map[string]string{
		`"Ubuntu 24.04 LTS"`: "Ubuntu 24.04 LTS",
		`'Single'`:           "Single",
		`Plain`:              "Plain",
		`"Esc \"q\""`:        `Esc "q"`,
		`"`:                  `"`,
	} {
		if got := unquote(in); got != want {
			t.Errorf("unquote(%s) = %q, want %q", in, got, want)
		}
	}
}

// Each run of the agent names itself in hello with its own random id,
// so the host can tell a restart within one boot from a reconnect.
func TestHelloNamesTheGuestInstance(t *testing.T) {
	first, second := newFixture(t, nil), newFixture(t, nil)
	ids := map[string]bool{}
	hosts := []*host{}
	for _, f := range []*fixture{first, second} {
		h := &host{t: t}
		f.connectControl(h)
		hosts = append(hosts, h)
		id := h.hello().GuestInstanceID
		if len(id) != 32 || strings.Trim(id, "0123456789abcdef") != "" {
			t.Fatalf("instance id %q is not 32 hex digits", id)
		}
		ids[id] = true
	}
	if len(ids) != 2 {
		t.Fatal("two runs sent the same instance id")
	}
	// A reconnect within one run keeps the id.
	if _, hello := first.reconnectControl(hosts[0]); hello.GuestInstanceID != first.agent.instance {
		t.Fatalf("instance id %q after a reconnect, want %q", hello.GuestInstanceID, first.agent.instance)
	}

	f := newFixture(t, func(c *Config) { c.InstanceID = "run_fixed" })
	h := &host{t: t}
	f.connectControl(h)
	if id := h.hello().GuestInstanceID; id != "run_fixed" {
		t.Fatalf("instance id %q", id)
	}
	if _, err := New(Config{
		Version: "1", IsHost: agenttest.IsHost, InstanceID: "a/b",
		InstallCA: func(context.Context, string) error { return nil },
		Manifest:  func(context.Context) (proto.Manifest, error) { return proto.Manifest{}, nil },
		Clean:     func(context.Context, string) error { return nil },
		Poweroff:  func(context.Context) error { return nil },
	}); err == nil {
		t.Fatal("an instance id with a slash was taken")
	}
}

// reconnectControl closes the host's control connection and opens a new one
// once the agent has let the old one go. It returns the new connection's
// hello.
func (f *fixture) reconnectControl(h *host) (*host, proto.Hello) {
	f.t.Helper()
	_ = h.control.Close()
	<-h.ctlEnd
	deadline := time.Now().Add(wait)
	for {
		h2 := &host{t: f.t}
		f.connectControl(h2)
		select {
		case m := <-h2.msgs:
			hello, ok := m.(proto.Hello)
			if !ok {
				f.t.Fatalf("first message %s", m.Type())
			}
			return h2, hello
		case <-h2.ctlEnd:
			// The old connection had not closed yet.
			if time.Now().After(deadline) {
				f.t.Fatal("no new control connection")
			}
			time.Sleep(20 * time.Millisecond)
		}
	}
}

// answersMarked waits until the agent noted every kept answer as written. The
// host can read one, and answer, before that; the answer is then kept.
func (f *fixture) answersMarked() {
	f.t.Helper()
	deadline := time.Now().Add(wait)
	for {
		f.agent.answersMu.Lock()
		marked := !slices.ContainsFunc(f.agent.answers, func(a heldAnswer) bool { return a.sentOn == nil })
		f.agent.answersMu.Unlock()
		if marked {
			return
		}
		if time.Now().After(deadline) {
			f.t.Fatal("an answer was not written")
		}
		time.Sleep(time.Millisecond)
	}
}

// An answer the host read is still sent again after a reconnect
// until a later host message shows the host has it. The hello's NextAnswer
// says where the answers sent again start, so the host can drop those it
// already has.
func TestAnAnswerIsSentAgainUntilTheHostSendsMore(t *testing.T) {
	f := newFixture(t, nil)
	var hello proto.Hello
	h := f.connect(true)
	h.hello()
	h.send(proto.ProvisionStep{Index: 1, Name: "one", TimeoutMs: 60_000, Script: "true\n"})
	h.stepResult(1) // answer 1, read by the host

	// The connection drops before the host sends anything more.
	h, hello = f.reconnectControl(h)
	if hello.NextAnswer != 1 {
		t.Fatalf("NextAnswer %d, want 1", hello.NextAnswer)
	}
	h.stepResult(1) // sent again
	f.answersMarked()

	// The next request confirms answer 1. Its answer is 2.
	h.send(proto.ProvisionStep{Index: 2, Name: "two", TimeoutMs: 60_000, Script: "true\n"})
	h.stepResult(2)
	h, hello = f.reconnectControl(h)
	if hello.NextAnswer != 2 {
		t.Fatalf("NextAnswer %d, want 2", hello.NextAnswer)
	}
	h.stepResult(2)
	f.answersMarked()

	// Once confirmed, an answer is not sent again.
	h.send(proto.CleanImage{})
	h.status(StateCleaned)
	f.answersMarked()
	h.send(proto.ConfigureBuild{BuildID: "b"})
	if m := h.next(); m.Type() != "ready" {
		t.Fatalf("got %s", m.Type())
	}
	h, hello = f.reconnectControl(h)
	if hello.NextAnswer != 4 {
		t.Fatalf("NextAnswer %d, want 4", hello.NextAnswer)
	}
	// Only ready, which no host message followed, is sent again.
	if m := h.next(); m.Type() != "ready" {
		t.Fatalf("sent again: %#v", m)
	}
	select {
	case m := <-h.msgs:
		if _, ok := m.(proto.Heartbeat); !ok {
			t.Fatalf("sent again: %#v", m)
		}
	case <-time.After(200 * time.Millisecond):
	}
}

// Beyond HeldLimit the oldest kept answer is dropped, and the hello's
// NextAnswer shows the gap to the host.
func TestKeptAnswersBeyondTheLimitAreDropped(t *testing.T) {
	f := newFixture(t, nil)
	var hello proto.Hello
	h := &host{t: t}
	f.connectControl(h)
	h.hello()
	for i := range HeldLimit + 2 {
		f.agent.reply(proto.StepResult{Index: int64(i), ExitCode: 0})
		h.stepResult(int64(i))
	}
	h, hello = f.reconnectControl(h)
	if hello.NextAnswer != 3 {
		t.Fatalf("NextAnswer %d, want 3", hello.NextAnswer)
	}
	for i := 2; i < HeldLimit+2; i++ {
		h.stepResult(int64(i))
	}
	if !strings.Contains(f.console.String(), "dropped the kept stepResult") {
		t.Fatalf("console %q", f.console.String())
	}
}

// A manifest beyond the protocol's limits is answered with status
// manifestFailed at once. It is not kept and sent again for ever, and later
// answers still arrive. 16,384 packages were within the old limits but made
// a manifest larger than one frame.
func TestAManifestBeyondTheLimitsFailsAtOnce(t *testing.T) {
	big := proto.Manifest{RuntimeVersions: []proto.ManifestEntry{}, SetuidFiles: []proto.SetuidFile{}}
	for i := range 16_384 {
		big.Packages = append(big.Packages, proto.ManifestPackage{
			Name: fmt.Sprintf("libxxxxxxxxxxxx-dev-%05d", i), Version: "1.2.3-4ubuntu5.6~24.04.1", Architecture: "arm64",
		})
	}
	f := newFixture(t, func(c *Config) {
		c.Manifest = func(context.Context) (proto.Manifest, error) { return big, nil }
	})
	h := f.connect(true)
	h.hello()
	h.send(proto.CollectManifest{})
	h.status(StateManifestFailed)
	h.send(proto.CleanImage{})
	h.status(StateCleaned)
	console := f.console.String()
	if !strings.Contains(console, "16384 packages") || !strings.Contains(console, fmt.Sprintf("at most %d packages", proto.Packages)) {
		t.Fatalf("console %q", console)
	}
}

// An answer that cannot be encoded is dropped, not kept: the
// connection stays open and the answer uses no number.
func TestAnAnswerThatCannotBeEncodedIsNotKept(t *testing.T) {
	f := newFixture(t, nil)
	var hello proto.Hello
	h := f.connect(true)
	h.hello()
	f.agent.reply(proto.StepResult{Index: -1})
	h.send(proto.CleanImage{})
	h.status(StateCleaned)
	h, hello = f.reconnectControl(h)
	if hello.NextAnswer != 1 {
		t.Fatalf("NextAnswer %d, want 1: only the status was an answer", hello.NextAnswer)
	}
	h.status(StateCleaned) // the status, not yet confirmed, is sent again
	if !strings.Contains(f.console.String(), "cannot encode stepResult, dropped") {
		t.Fatalf("console %q", f.console.String())
	}

	// A manifest that cannot be encoded is answered with manifestFailed.
	f.agent.reply(proto.Manifest{Packages: []proto.ManifestPackage{{Name: "a"}}})
	h.status(StateManifestFailed)
}

// Refused connections from peers that are not the host are logged one
// by one only up to RefusedPeerLog; after that only counts at 10, 100 and so
// on reach the console.
func TestRefusedPeersAreLoggedWithALimit(t *testing.T) {
	f := newFixture(t, nil)
	for range 120 {
		endedBeforeAnyByte(t, f.dial(proto.PortControl, 3))
	}
	deadline := time.Now().Add(wait)
	for !strings.Contains(f.console.String(), "refused 100 connections") {
		if time.Now().After(deadline) {
			t.Fatalf("console %q", f.console.String())
		}
		time.Sleep(10 * time.Millisecond)
	}
	console := f.console.String()
	if n := strings.Count(console, "refused a connection from"); n != RefusedPeerLog {
		t.Fatalf("%d refusals logged one by one, want %d:\n%s", n, RefusedPeerLog, console)
	}
	if n := strings.Count(console, "connections so far from peers that are not the host"); n != 2 {
		t.Fatalf("%d counts logged, want 2 (at 10 and 100):\n%s", n, console)
	}
	if lines := strings.Count(console, "\n"); lines > RefusedPeerLog+2 {
		t.Fatalf("%d console lines for 120 refusals", lines)
	}
	// A refused peer does not take the slot: the host still gets in.
	h := f.connect(true)
	h.hello()
}

func TestIsPowerOfTen(t *testing.T) {
	for n, want := range map[int64]bool{1: true, 10: true, 100: true, 1000: true, 0: false, 5: false, 20: false, 110: false, 1001: false} {
		if isPowerOfTen(n) != want {
			t.Errorf("isPowerOfTen(%d) is %v", n, !want)
		}
	}
}

// eventsThrough reads events until the one with sequence, and returns every
// event read.
func (h *host) eventsThrough(sequence int64) []proto.StepOutput {
	h.t.Helper()
	var all []proto.StepOutput
	timeout := time.After(wait)
	for {
		select {
		case e := <-h.evs:
			all = append(all, e)
			if e.Sequence == sequence {
				return all
			}
			if e.Sequence > sequence {
				h.t.Fatalf("event %d came, but the stepResult named %d", e.Sequence, sequence)
			}
		case err := <-h.evEnd:
			h.t.Fatalf("events channel ended: %v", err)
		case <-timeout:
			h.t.Fatalf("no event %d", sequence)
		}
	}
}

// The stepResult names the sequence number of the step's last event,
// and 0 for a step that wrote nothing.
func TestStepResultNamesTheLastEvent(t *testing.T) {
	f := newFixture(t, nil)
	h := f.connect(true)
	h.hello()

	h.send(proto.ProvisionStep{Index: 0, Name: "talks", TimeoutMs: 60_000, Script: "echo one\necho two >&2\n"})
	first := h.stepResult(0)
	if first.LastEventSequence < 1 {
		t.Fatalf("stepResult %+v names no event", first)
	}
	var text strings.Builder
	for _, e := range h.eventsThrough(first.LastEventSequence) {
		if e.Index != 0 {
			t.Errorf("event %+v of another step", e)
		}
		text.Write(e.Data)
	}
	if !strings.Contains(text.String(), "one\n") || !strings.Contains(text.String(), "two\n") {
		t.Errorf("output %q", text.String())
	}

	h.send(proto.ProvisionStep{Index: 1, Name: "quiet", TimeoutMs: 60_000, Script: "true\n"})
	if r := h.stepResult(1); r.LastEventSequence != 0 {
		t.Errorf("a step without output names event %d", r.LastEventSequence)
	}

	h.send(proto.ProvisionStep{Index: 2, Name: "again", TimeoutMs: 60_000, Script: "echo three\n"})
	third := h.stepResult(2)
	if third.LastEventSequence <= first.LastEventSequence {
		t.Fatalf("step 2 names event %d, not after %d", third.LastEventSequence, first.LastEventSequence)
	}
	events := h.eventsThrough(third.LastEventSequence)
	if last := events[len(events)-1]; last.Index != 2 || !strings.Contains(string(last.Data), "three") {
		t.Errorf("the named event is %+v", last)
	}
}

// Events the outbox dropped beyond its limit are the oldest ones. The
// event the stepResult names is kept, so it reaches the host after a
// reconnect, and the dropped ones show as a gap before it.
func TestTheNamedEventSurvivesTheOutboxLimit(t *testing.T) {
	f := newFixture(t, func(c *Config) { c.Outbox = proto.NewOutbox(1) })
	h := &host{t: t}
	f.connectControl(h)
	h.hello()
	h.send(proto.ProvisionStep{Index: 0, Name: "chatty", TimeoutMs: 60_000,
		Script: "for i in 1 2 3 4 5; do echo \"line $i\"; sleep 0.05; done\n"})
	r := h.stepResult(0)
	if f.agent.outbox.Dropped() == 0 {
		t.Fatalf("the outbox dropped nothing; %d events", r.LastEventSequence)
	}
	f.connectEvents(h, true)
	events := h.eventsThrough(r.LastEventSequence)
	if len(events) != 1 {
		t.Fatalf("got %d events, want only the newest", len(events))
	}
	if !strings.Contains(string(events[0].Data), "line 5") {
		t.Errorf("the kept event is %q", events[0].Data)
	}
}
