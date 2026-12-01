package agent

import (
	"errors"
	"io/fs"
	"os"
	"strings"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/agent/agenttest"
	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
	"gitlab.com/koushamad/aviary/guest/linux/internal/run"
)

// runHost does nothing to the kernel; configureRun's own logic is tested in
// package run.
type runHost struct{ mountErr error }

func (h runHost) Mount(string, string, string) error           { return h.mountErr }
func (runHost) Bind(string, string) error                      { return nil }
func (runHost) MkdirAll(string, fs.FileMode) error             { return nil }
func (runHost) MkdirOwned(string, fs.FileMode, int, int) error { return nil }
func (runHost) ReadDir(string) ([]fs.DirEntry, error)          { return nil, nil }
func (runHost) IsDir(string) (bool, error)                     { return false, nil }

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
			Host:    runHost{mountErr: mountErr},
			Spawner: plainSpawner{},
			Log:     func(string, ...any) {},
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
