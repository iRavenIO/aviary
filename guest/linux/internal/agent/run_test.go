package agent

import (
	"bytes"
	"context"
	"errors"
	"io"
	"io/fs"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/agent/agenttest"
	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
	"github.com/iRavenIO/aviary/guest/linux/internal/run"
)

// runHost does nothing to the kernel; configureRun's own logic is tested in
// package run.
type runHost struct{ mountErr error }

func (h runHost) Mount(string, string, string, run.MountFlags) error { return h.mountErr }
func (runHost) Bind(string, string) error                            { return nil }
func (runHost) MkdirAll(string, fs.FileMode) error                   { return nil }
func (runHost) MkdirOwned(string, fs.FileMode, int, int) error       { return nil }
func (runHost) ReadDir(string) ([]fs.DirEntry, error)                { return nil, nil }
func (runHost) IsDir(string) (bool, error)                           { return false, nil }

// noFlush stops no process: the real flush would stop every process of the
// user who runs the test.
type noFlush struct{}

func (noFlush) Processes() ([]run.ProcInfo, error) { return nil, nil }
func (noFlush) StartTime(int) (uint64, error)      { return 0, nil }
func (noFlush) Stop(int) error                     { return nil }
func (noFlush) Syncfs(string) error                { return nil }
func (noFlush) Now() time.Time                     { return time.Now() }

// The real one starts services with systemctl where Podman is installed.
func noUserManager(int, string) {}

// plainSpawner starts the agent without the user switch, as the tests do not
// run as root.
type plainSpawner struct{}

func (plainSpawner) Start(s run.Spec) (run.Process, error) {
	s.Cred = nil
	s.Setctty = false
	return run.ExecSpawner{}.Start(s)
}

func withRun(mountErr error) func(*Config) {
	return func(c *Config) {
		c.Run = run.New(run.Config{
			GitHTTPS:    func(bool) error { return nil },
			Host:        runHost{mountErr: mountErr},
			Spawner:     plainSpawner{},
			Flush:       noFlush{},
			UserManager: noUserManager,
			Log:         func(string, ...any) {},
		})
	}
}

func runMessage(t *testing.T, argv ...string) proto.ConfigureRun {
	t.Helper()
	root := t.TempDir()
	return proto.ConfigureRun{
		RunID: "run1", FilesystemMode: proto.FilesystemModeIsolated, ShareTag: proto.ShareTagValue,
		MountPath: root, WorkspaceSubpath: proto.WorkspaceSubpathValue,
		GuestUser:     proto.GuestUser{Name: "agent", UID: int64(os.Getuid()), GID: int64(os.Getgid()), Home: t.TempDir()},
		WorkingFolder: root, Environment: map[string]string{}, Argv: argv,
		VMLocalFolders: []string{}, HomeFiles: []proto.HomeFile{},
	}
}

func pipeStart() proto.StartAgent {
	return proto.StartAgent{Columns: 80, Rows: 24, Term: "xterm", Stdin: "pipe", Stdout: "pipe", Stderr: "pipe"}
}

// terminal connects the host's end of port 1021 and collects the frames.
func (f *fixture) terminal() chan proto.TerminalFrame {
	c := f.dial(proto.PortTerminal, agenttest.HostCID)
	out := make(chan proto.TerminalFrame, 1024)
	go func() {
		r := proto.NewTerminalReader(c)
		for {
			fr, err := r.ReadFrame()
			if err != nil {
				return
			}
			m, err := proto.DecodeTerminalFrame(fr, proto.FromGuest)
			if err != nil {
				return
			}
			out <- m
		}
	}()
	return out
}

func TestRunSession(t *testing.T) {
	f := newFixture(t, withRun(nil))
	h := f.connect(true)
	h.hello()
	h.send(runMessage(t, "/bin/sh", "-c", "printf hi; exit 5"))
	if _, ok := h.next().(proto.Ready); !ok {
		t.Fatal("no ready")
	}
	frames := f.terminal()
	h.send(pipeStart())

	var order []string
	timeout := time.After(wait)
	for len(order) < 3 {
		select {
		case m := <-frames:
			switch m := m.(type) {
			case proto.TerminalData:
				if string(m.Bytes) != "hi" {
					t.Fatalf("data %q", m.Bytes)
				}
				order = append(order, "data")
			case proto.TerminalExit:
				if m.Code != 5 {
					t.Fatalf("exit %+v", m)
				}
				order = append(order, "exit")
			}
		case <-timeout:
			t.Fatalf("got %v", order)
		}
		if len(order) == 2 {
			m := h.next()
			if x, ok := m.(proto.AgentExited); !ok || x.Code != 5 || x.Signal != 0 {
				t.Fatalf("got %#v, want agentExited", m)
			}
			order = append(order, "agentExited")
		}
	}
	if strings.Join(order, ",") != "data,exit,agentExited" {
		t.Fatalf("order %v", order)
	}
}

func TestControlKillEndsTheAgent(t *testing.T) {
	f := newFixture(t, withRun(nil))
	h := f.connect(true)
	h.hello()
	h.send(runMessage(t, "/bin/sh", "-c", "trap '' TERM; echo up; while :; do sleep 0.05; done"))
	h.next()
	frames := f.terminal()
	h.send(pipeStart())
	select {
	case <-frames:
	case <-time.After(wait):
		t.Fatal("no output")
	}
	h.send(proto.Signal{Name: "TERM"})
	select {
	case m := <-h.msgs:
		if _, ok := m.(proto.Heartbeat); !ok {
			t.Fatalf("got %#v after TERM", m)
		}
	case <-time.After(300 * time.Millisecond):
	}
	h.send(proto.Signal{Name: "KILL"})
	m := h.next()
	if x, ok := m.(proto.AgentExited); !ok || x.Signal != proto.SIGKILL {
		t.Fatalf("got %#v", m)
	}
}

func TestBuildVMRefusesRunMessages(t *testing.T) {
	f := newFixture(t, withRun(nil))
	h := f.connect(true)
	h.hello()
	h.send(proto.ConfigureBuild{BuildID: "b1", Environment: map[string]string{}, CACertificate: ""})
	if _, ok := h.next().(proto.Ready); !ok {
		t.Fatal("no ready")
	}
	for _, m := range []proto.HostControl{runMessage(t, "/bin/true"), pipeStart(), proto.Signal{Name: "KILL"}} {
		h.send(m)
		h.status(StateRefused)
	}
	// The build still works, and the terminal port is closed.
	h.send(proto.CollectManifest{})
	if _, ok := h.next().(proto.Manifest); !ok {
		t.Fatal("no manifest")
	}
	endedBeforeAnyByte(t, f.dial(proto.PortTerminal, agenttest.HostCID))
}

func TestRunVMRefusesBuildMessagesAndASecondConfigureRun(t *testing.T) {
	f := newFixture(t, withRun(nil))
	h := f.connect(true)
	h.hello()
	h.send(runMessage(t, "/bin/cat"))
	if _, ok := h.next().(proto.Ready); !ok {
		t.Fatal("no ready")
	}
	for _, m := range []proto.HostControl{
		proto.ConfigureBuild{BuildID: "b1", Environment: map[string]string{}},
		proto.ProvisionStep{Index: 1, Name: "x", Script: "true", TimeoutMs: 5000},
		proto.CollectManifest{},
		proto.CleanImage{ProjectPath: "/p"},
		runMessage(t, "/bin/cat"),
	} {
		h.send(m)
		h.status(StateRefused)
	}
}

// A run whose Rosetta share does not work is told so and starts nothing.
func TestARosettaFaultRefusesTheRun(t *testing.T) {
	with := withRun(nil)
	f := newFixture(t, func(c *Config) {
		with(c)
		c.RosettaFault = errors.New("no runtime")
	})
	h := f.connect(true)
	h.hello()
	h.send(runMessage(t, "/bin/cat"))
	h.status(StateRosettaFailed)
	h.send(pipeStart())
	h.status(StateRefused)
	if !strings.Contains(f.console.String(), "no runtime") {
		t.Fatalf("console %q", f.console.String())
	}
}

// A host that says nothing of the agent: its hooks would be off, so nothing starts.
func TestAMissingAgentFormRefusesTheRun(t *testing.T) {
	form := filepath.Join(t.TempDir(), "form.json")
	f := newFixture(t, func(c *Config) {
		c.Run = run.New(run.Config{
			GitHTTPS: func(bool) error { return nil }, Host: runHost{}, Spawner: plainSpawner{}, Flush: noFlush{}, UserManager: noUserManager,
			Log: func(string, ...any) {}, AgentForm: form,
		})
	})
	h := f.connect(true)
	h.hello()
	h.send(runMessage(t, "/bin/cat"))
	h.status(StateAgentFormFailed)
	h.send(pipeStart())
	h.status(StateRefused)
}

func TestFailedConfigureRunAnswersStatusAndStaysAlive(t *testing.T) {
	f := newFixture(t, withRun(errors.New("no such device")))
	h := f.connect(true)
	h.hello()
	h.send(runMessage(t, "/bin/cat"))
	h.status(StateConfigureFailed)
	if !strings.Contains(f.console.String(), "mount the share") {
		t.Fatalf("console %q", f.console.String())
	}
	// A retry is refused, startAgent is refused, poweroff works.
	h.send(runMessage(t, "/bin/cat"))
	h.status(StateRefused)
	h.send(pipeStart())
	h.status(StateRefused)
	h.send(proto.Poweroff{})
	f.poweredOff()
}

func TestStartAgentThatCannotStartAnswersStatus(t *testing.T) {
	f := newFixture(t, withRun(nil))
	h := f.connect(true)
	h.hello()
	h.send(runMessage(t, "/nonexistent/program"))
	h.next()
	h.send(pipeStart())
	h.status(StateStartFailed)
}

func TestPoweroffKillsTheAgent(t *testing.T) {
	f := newFixture(t, withRun(nil))
	h := f.connect(true)
	h.hello()
	h.send(runMessage(t, "/bin/cat"))
	h.next()
	_ = f.terminal()
	h.send(pipeStart())
	time.Sleep(100 * time.Millisecond)
	h.send(proto.Poweroff{})
	f.poweredOff()
	m := h.next()
	if x, ok := m.(proto.AgentExited); !ok || x.Signal != proto.SIGKILL {
		t.Fatalf("got %#v, want agentExited by KILL", m)
	}
}

func TestGuestWithoutRunSupportRefusesRunMessages(t *testing.T) {
	f := newFixture(t, nil)
	h := f.connect(true)
	h.hello()
	h.send(runMessage(t, "/bin/cat"))
	h.status(StateRefused)
}

// restoreAnswer runs one restoreState with the bulk stream raw, closes the
// host's bulk connection and returns the guest's status.
func restoreAnswer(t *testing.T, raw []byte) string {
	t.Helper()
	f := newFixture(t, withRun(nil))
	h := f.connect(true)
	h.hello()
	msg := runMessage(t, "/bin/true")
	msg.Persist = []string{"~/.s"}
	h.send(msg)
	if _, ok := h.next().(proto.Ready); !ok {
		t.Fatal("no ready")
	}
	bulk := f.dial(proto.PortBulk, agenttest.HostCID)
	h.send(proto.RestoreState{})
	if _, err := bulk.Write(raw); err != nil {
		t.Fatal(err)
	}
	_ = bulk.Close()
	s, ok := h.next().(proto.Status)
	if !ok {
		t.Fatal("no status")
	}
	return s.State
}

func bulkStream(t *testing.T, frames ...proto.BulkFrame) []byte {
	t.Helper()
	var b bytes.Buffer
	for _, m := range frames {
		if err := proto.WriteBulkFrame(&b, m); err != nil {
			t.Fatal(err)
		}
	}
	return b.Bytes()
}

// Only a failure of the guest's own work answers
// restoreFailed; a stream from the host that is not whole answers
// restoreIncomplete, so the host keeps its stored state.
func TestRestoreStateAnswers(t *testing.T) {
	file := proto.BulkFile{Path: ".s/a", Mode: 0o600, Size: 2}
	cases := map[string]struct {
		raw  []byte
		want string
	}{
		"whole":          {bulkStream(t, file, proto.BulkData{Bytes: []byte("ok")}, proto.BulkEnd{Files: 1, Bytes: 2}), proto.StateRestored},
		"cut":            {bulkStream(t, file, proto.BulkData{Bytes: []byte("o")}), proto.StateRestoreIncomplete},
		"empty":          {nil, proto.StateRestoreIncomplete},
		"abort":          {bulkStream(t, file, proto.BulkData{Bytes: []byte("ok")}, proto.BulkAbort{}), proto.StateRestoreIncomplete},
		"garbage":        {[]byte{0, 0, 0, 1, 0x7f, 0}, proto.StateRestoreIncomplete},
		"end mismatch":   {bulkStream(t, file, proto.BulkData{Bytes: []byte("ok")}, proto.BulkEnd{Files: 2, Bytes: 2}), proto.StateRestoreIncomplete},
		"outside":        {bulkStream(t, proto.BulkFile{Path: ".ssh/k", Mode: 0o600}, proto.BulkEnd{Files: 1}), proto.StateRestoreFailed},
		"sent twice":     {bulkStream(t, proto.BulkFile{Path: ".s/a", Mode: 0o600}, proto.BulkFile{Path: ".s/a", Mode: 0o600}), proto.StateRestoreFailed},
		"file on folder": {bulkStream(t, proto.BulkFile{Path: ".s/a/b", Mode: 0o600}, proto.BulkFile{Path: ".s/a", Mode: 0o600}), proto.StateRestoreFailed},
		"below a record": {bulkStream(t, proto.BulkFile{Path: ".s/a", Mode: 0o600}, proto.BulkFile{Path: ".s/a/b", Mode: 0o600}), proto.StateRestoreFailed},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			if got := restoreAnswer(t, c.raw); got != c.want {
				t.Fatalf("status %s, want %s", got, c.want)
			}
		})
	}
}

// shellRefusal reads the one stderr frame of a refused shell connection and
// the close after it.
func shellRefusal(t *testing.T, c net.Conn) string {
	t.Helper()
	_ = c.SetReadDeadline(time.Now().Add(wait))
	r := proto.NewTerminalReader(c)
	fr, err := r.ReadFrame()
	if err != nil {
		t.Fatalf("no refusal frame: %v", err)
	}
	m, err := proto.DecodeTerminalFrame(fr, proto.FromGuest)
	if err != nil {
		t.Fatal(err)
	}
	e, ok := m.(proto.TerminalStderr)
	if !ok {
		t.Fatalf("got %#v, want a stderr frame", m)
	}
	if _, err := r.ReadFrame(); !errors.Is(err, io.EOF) {
		t.Fatalf("after the refusal: %v, want the close", err)
	}
	return string(e.Bytes)
}

// The shell port goes to the runner, which refuses with a sentence before
// configureRun, and takes more than one connection at once.
func TestShellPortRouting(t *testing.T) {
	f := newFixture(t, withRun(nil))
	if got := shellRefusal(t, f.dial(proto.PortShell, agenttest.HostCID)); got != run.ShellRefusedNotReady {
		t.Fatalf("refusal %q", got)
	}
	h := f.connect(true)
	h.hello()
	h.send(runMessage(t, "/bin/true"))
	if _, ok := h.next().(proto.Ready); !ok {
		t.Fatal("no ready")
	}
	// Two connections wait for their first frame at the same time: neither
	// is closed, unlike a second connection on the other ports.
	a := f.dial(proto.PortShell, agenttest.HostCID)
	b := f.dial(proto.PortShell, agenttest.HostCID)
	for _, c := range []net.Conn{a, b} {
		_ = c.SetReadDeadline(time.Now().Add(200 * time.Millisecond))
		var ne net.Error
		if _, err := c.Read(make([]byte, 1)); !errors.As(err, &ne) || !ne.Timeout() {
			t.Fatalf("read %v, want a timeout: the connection is held", err)
		}
	}
}

// Security: a build VM has no shell; the shell port closes at once.
func TestBuildVMClosesTheShellPort(t *testing.T) {
	f := newFixture(t, withRun(nil))
	h := f.connect(true)
	h.hello()
	h.send(proto.ConfigureBuild{BuildID: "b1", Environment: map[string]string{}, CACertificate: ""})
	if _, ok := h.next().(proto.Ready); !ok {
		t.Fatal("no ready")
	}
	endedBeforeAnyByte(t, f.dial(proto.PortShell, agenttest.HostCID))
}

// Security: a peer that is not the host never reaches the runner.
func TestShellPortRefusesAPeerThatIsNotTheHost(t *testing.T) {
	f := newFixture(t, withRun(nil))
	endedBeforeAnyByte(t, f.dial(proto.PortShell, agenttest.HostCID+1))
}

// A context request is answered with a status and never changes the VM's
// kind: before configureRun it is notFound, and the VM can still become a run
// VM; after it an unknown entry is notFound.
func TestContextRequestsAnswerWithAStatus(t *testing.T) {
	f := newFixture(t, withRun(nil))
	h := f.connect(true)
	h.hello()
	h.send(proto.ContextList{Request: 1, Entry: "memory"})
	if m, ok := h.next().(proto.ContextListed); !ok || m.Request != 1 || m.Status != proto.ContextStatusNotFound {
		t.Fatalf("got %#v", m)
	}
	h.send(proto.ContextRead{Request: 2, Entry: "memory", Index: 3})
	if m, ok := h.next().(proto.ContextData); !ok || m.Request != 2 || m.Status != proto.ContextStatusNotFound {
		t.Fatalf("got %#v", m)
	}
	h.send(runMessage(t, "/bin/true"))
	if m, ok := h.next().(proto.Ready); !ok {
		t.Fatalf("got %#v, want ready", m)
	}
	h.send(proto.ContextRead{Request: 3, Entry: "other", Index: 0})
	if m, ok := h.next().(proto.ContextData); !ok || m.Request != 3 || m.Status != proto.ContextStatusNotFound {
		t.Fatalf("got %#v", m)
	}
}

func TestGuestWithoutRunSupportAnswersContextNotFound(t *testing.T) {
	f := newFixture(t, nil)
	h := f.connect(true)
	h.hello()
	h.send(proto.ContextList{Request: 9, Entry: "memory"})
	if m, ok := h.next().(proto.ContextListed); !ok || m.Status != proto.ContextStatusNotFound {
		t.Fatalf("got %#v", m)
	}
}

// The ssh port takes many connections at once, up to MaxSSHConnections: a
// second connection opened while the first is closing, or Claude Desktop's
// parallel ones, are served; the ninth is refused.
func TestSSHPortTakesManyConnectionsUpToTheCap(t *testing.T) {
	var mu sync.Mutex
	served := 0
	release := make(chan struct{})
	f := newFixture(t, func(c *Config) {
		withRun(nil)(c)
		c.ServeSSH = func(ctx context.Context, conn net.Conn) error {
			mu.Lock()
			served++
			mu.Unlock()
			select {
			case <-release:
			case <-ctx.Done():
			}
			return nil
		}
	})
	h := f.connect(true)
	h.hello()
	h.send(runMessage(t, "/bin/true"))
	if _, ok := h.next().(proto.Ready); !ok {
		t.Fatal("no ready")
	}
	var conns []net.Conn
	for range MaxSSHConnections {
		conns = append(conns, f.dial(proto.PortSSH, agenttest.HostCID))
	}
	deadline := time.Now().Add(5 * time.Second)
	for {
		mu.Lock()
		n := served
		mu.Unlock()
		if n == MaxSSHConnections {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("%d of %d connections served", n, MaxSSHConnections)
		}
		time.Sleep(10 * time.Millisecond)
	}
	// Negative: the one above the cap is closed at once and never served.
	endedBeforeAnyByte(t, f.dial(proto.PortSSH, agenttest.HostCID))
	mu.Lock()
	if served != MaxSSHConnections {
		t.Fatalf("%d served", served)
	}
	mu.Unlock()
	_ = conns
	close(release)
}
