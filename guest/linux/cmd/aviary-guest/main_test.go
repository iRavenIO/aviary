package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/agent/agenttest"
	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
	"github.com/iRavenIO/aviary/guest/linux/internal/rosetta"
)

// noMount is a system whose mounts fail.
type noMount struct{}

func (noMount) Run(context.Context, string, ...string) ([]byte, error) {
	return nil, errors.New("no mount")
}

// A Rosetta share that cannot be set up reaches the agent's configuration, so
// the run is refused and not only the console knows.
func TestARosettaFaultReachesTheAgent(t *testing.T) {
	t.Cleanup(func() { rosettaFault = nil })
	dir := t.TempDir()
	device := filepath.Join(dir, "sys/bus/virtio/drivers/virtiofs/virtio3")
	if err := os.MkdirAll(device, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(device, "tag"), []byte(rosetta.Tag), 0o644); err != nil {
		t.Fatal(err)
	}
	quiet := func(string, ...any) {}
	setupRosetta(context.Background(), &rosetta.Setup{Root: dir, Runner: noMount{}}, quiet)
	if config(io.Discard).RosettaFault == nil {
		t.Fatal("the fault did not reach the agent")
	}
	setupRosetta(context.Background(), &rosetta.Setup{Root: t.TempDir(), Runner: noMount{}}, quiet)
	if err := config(io.Discard).RosettaFault; err != nil {
		t.Fatalf("a VM without the share has a fault: %v", err)
	}
}

// lockedBuffer is a console that the guest and the test share.
type lockedBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (l *lockedBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}

func (l *lockedBuffer) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.String()
}

// transport replaces the vsock transport for one test.
func transport(t *testing.T, l func(uint32) (net.Listener, error), h func(net.Addr) bool) {
	t.Helper()
	oldListen, oldHost, oldPrepare := listen, isHost, prepare
	listen, isHost = l, h
	prepare = func(context.Context, io.Writer) func() { return func() {} }
	t.Cleanup(func() { listen, isHost, prepare = oldListen, oldHost, oldPrepare })
}

func TestVersion(t *testing.T) {
	var out, errOut bytes.Buffer
	if code := run(context.Background(), []string{"--version"}, &out, &errOut); code != 0 {
		t.Fatalf("exit code %d", code)
	}
	if got, want := out.String(), "aviary-guest 0.0.0\n"; got != want {
		t.Fatalf("got %q, want %q", got, want)
	}
}

func TestUsage(t *testing.T) {
	var out, errOut bytes.Buffer
	if code := run(context.Background(), []string{"--nope"}, &out, &errOut); code != 2 {
		t.Fatalf("exit code %d", code)
	}
	if !strings.Contains(errOut.String(), "usage") {
		t.Fatalf("stderr %q", errOut.String())
	}
}

func TestWithoutAListenerTheGuestStops(t *testing.T) {
	transport(t, nil, nil)
	var out, errOut bytes.Buffer
	if code := run(context.Background(), nil, &out, &errOut); code != 1 {
		t.Fatalf("exit code %d", code)
	}
	if !strings.Contains(errOut.String(), "no vsock listener") {
		t.Fatalf("stderr %q", errOut.String())
	}
}

func TestServesTheInjectedListeners(t *testing.T) {
	var mu sync.Mutex
	listeners := map[uint32]*agenttest.Listener{}
	ready := make(chan struct{})
	transport(t, func(port uint32) (net.Listener, error) {
		mu.Lock()
		defer mu.Unlock()
		l := agenttest.NewListener(port)
		listeners[port] = l
		if len(listeners) == len(ports) {
			close(ready)
		}
		return l, nil
	}, agenttest.IsHost)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	console := &lockedBuffer{}
	var errOut bytes.Buffer
	code := make(chan int, 1)
	go func() { code <- run(ctx, nil, console, &errOut) }()

	select {
	case <-ready:
	case <-time.After(10 * time.Second):
		t.Fatal("the guest did not listen")
	}
	mu.Lock()
	for _, p := range []uint32{proto.PortControl, proto.PortTerminal, proto.PortEvents, proto.PortBulk, proto.PortShell, proto.PortForward, proto.PortSSH, proto.PortBrowser} {
		if listeners[p] == nil {
			t.Fatalf("port %d is not served", p)
		}
		if p >= proto.FirstUnprivilegedPort {
			t.Fatalf("port %d is not below 1024", p)
		}
	}
	control := listeners[proto.PortControl]
	mu.Unlock()

	c, err := control.Dial(agenttest.HostCID)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = c.Close() }()
	f, err := proto.NewReader(c).ReadFrame()
	if err != nil {
		t.Fatal(err)
	}
	m, err := proto.DecodeGuestControlFrame(f)
	if err != nil {
		t.Fatal(err)
	}
	hello, ok := m.(proto.Hello)
	if !ok || hello.GuestVersion != version || hello.ProtocolNumber != proto.ProtocolNumber {
		t.Fatalf("hello %#v", m)
	}

	cancel()
	select {
	case got := <-code:
		if got != 0 {
			t.Fatalf("exit code %d, stderr %q", got, errOut.String())
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the guest did not stop")
	}
	if !strings.HasPrefix(console.String(), "aviary-guest 0.0.0\n") {
		t.Fatalf("console %q", console.String())
	}
}

func TestListenFailureClosesTheOthers(t *testing.T) {
	var opened []*agenttest.Listener
	transport(t, func(port uint32) (net.Listener, error) {
		if port == proto.PortBulk {
			return nil, errors.New("address in use")
		}
		l := agenttest.NewListener(port)
		opened = append(opened, l)
		return l, nil
	}, agenttest.IsHost)
	var out, errOut bytes.Buffer
	if code := run(context.Background(), nil, &out, &errOut); code != 1 {
		t.Fatalf("exit code %d", code)
	}
	if !strings.Contains(errOut.String(), "1023") {
		t.Fatalf("stderr %q", errOut.String())
	}
	for _, l := range opened {
		if _, err := l.Dial(agenttest.HostCID); !errors.Is(err, agenttest.ErrClosed) {
			t.Fatalf("listener %v left open", l.Addr())
		}
	}
}

// The hook command runs as the agent's user: it is reached before the banner,
// the vsock listeners and the root-only setup, and answers from stdin alone.
func TestHookCapOutputRunsBeforeAnySetup(t *testing.T) {
	formOf(t, "claude-code")
	oldStdin, oldPrepare, oldListen := stdin, prepare, listen
	t.Cleanup(func() { stdin, prepare, listen = oldStdin, oldPrepare, oldListen })
	prepare = func(context.Context, io.Writer) func() {
		t.Error("the hook ran the system setup")
		return func() {}
	}
	listen = func(uint32) (net.Listener, error) {
		t.Error("the hook opened a listener")
		return nil, errors.New("no")
	}
	long := strings.Repeat("x", 40_000)
	stdin = strings.NewReader(`{"hook_event_name":"PostToolUse","tool_name":"mcp__s__t","tool_response":"` + long + `"}`)
	var out, errOut bytes.Buffer
	if code := run(context.Background(), []string{"hook", "cap-output"}, &out, &errOut); code != 0 {
		t.Fatalf("exit code %d, stderr %q", code, errOut.String())
	}
	if !strings.HasPrefix(out.String(), `{"hookSpecificOutput":{"hookEventName":"PostToolUse","updatedToolOutput":"xxx`) ||
		!strings.Contains(out.String(), "[Aviary cut ") || errOut.Len() != 0 {
		t.Errorf("stdout %.100q, stderr %q", out.String(), errOut.String())
	}
	// Not JSON: nothing, exit 0.
	stdin = strings.NewReader("not json")
	out.Reset()
	if code := run(context.Background(), []string{"hook", "cap-output"}, &out, &errOut); code != 0 || out.Len() != 0 {
		t.Errorf("exit code %d, stdout %q", code, out.String())
	}
	// Another hook name is a usage error.
	if code := run(context.Background(), []string{"hook", "other"}, &out, &errOut); code != 2 {
		t.Errorf("hook other: exit code %d", code)
	}
}

// The hook cap-effort runs as the agent's user: no setup, exit 0, and the
// updatedInput keeps every key.
func TestCapEffortHookRunsBeforeAnySetup(t *testing.T) {
	formOf(t, "claude-code")
	oldStdin, oldPrepare, oldListen := stdin, prepare, listen
	t.Cleanup(func() { stdin, prepare, listen = oldStdin, oldPrepare, oldListen })
	prepare = func(context.Context, io.Writer) func() {
		t.Error("the hook ran the system setup")
		return func() {}
	}
	listen = func(uint32) (net.Listener, error) {
		t.Error("the hook opened a listener")
		return nil, errors.New("no")
	}
	stdin = strings.NewReader(`{"hook_event_name":"PreToolUse","tool_name":"Agent","tool_input":{"prompt":"p","subagent_type":"zz-none","effort":"max","extra":1.50}}`)
	var out, errOut bytes.Buffer
	if code := run(context.Background(), []string{"hook", "cap-effort"}, &out, &errOut); code != 0 || errOut.Len() != 0 {
		t.Fatalf("exit code %d, stderr %q", code, errOut.String())
	}
	if !strings.Contains(out.String(), `"permissionDecision":"allow"`) ||
		!strings.Contains(out.String(), `"effort":"medium"`) || !strings.Contains(out.String(), `"extra":1.50`) {
		t.Errorf("stdout %q", out.String())
	}
	stdin = strings.NewReader("not json")
	out.Reset()
	if code := run(context.Background(), []string{"hook", "cap-effort"}, &out, &errOut); code != 0 || out.Len() != 0 {
		t.Errorf("exit code %d, stdout %q", code, out.String())
	}
}

// The hook read-gate runs as the agent's user: no setup, exit 0, silent on a
// bad input.
func TestReadGateHookRunsBeforeAnySetup(t *testing.T) {
	formOf(t, "claude-code")
	oldStdin, oldPrepare, oldListen := stdin, prepare, listen
	t.Cleanup(func() { stdin, prepare, listen = oldStdin, oldPrepare, oldListen })
	prepare = func(context.Context, io.Writer) func() {
		t.Error("the hook ran the system setup")
		return func() {}
	}
	listen = func(uint32) (net.Listener, error) {
		t.Error("the hook opened a listener")
		return nil, errors.New("no")
	}
	for _, in := range []string{"not json", `{"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"/nonexistent/zz"}}`} {
		stdin = strings.NewReader(in)
		var out, errOut bytes.Buffer
		if code := run(context.Background(), []string{"hook", "read-gate"}, &out, &errOut); code != 0 || out.Len() != 0 || errOut.Len() != 0 {
			t.Errorf("exit code %d, stdout %q, stderr %q", code, out.String(), errOut.String())
		}
	}
}

// The hook report-mode runs as the agent's user too: no setup, nothing on
// stdout or stderr, exit 0 also when the socket is missing.
func TestReportModeHookRunsBeforeAnySetup(t *testing.T) {
	formOf(t, "claude-code")
	oldStdin, oldPrepare, oldListen, oldSocket := stdin, prepare, listen, modeSocket
	t.Cleanup(func() { stdin, prepare, listen, modeSocket = oldStdin, oldPrepare, oldListen, oldSocket })
	prepare = func(context.Context, io.Writer) func() {
		t.Error("the hook ran the system setup")
		return func() {}
	}
	listen = func(uint32) (net.Listener, error) {
		t.Error("the hook opened a listener")
		return nil, errors.New("no")
	}
	modeSocket = t.TempDir() + "/none.sock"
	// Negative: every outcome exits 0, so the agent's prompt hook never
	// blocks: bad input, an empty one, a long one, a missing socket and extra
	// arguments.
	inputs := []string{
		`{"permission_mode":"plan"}`, "not json", "", `{"permission_mode":"yolo"}`,
		strings.Repeat("x", 1<<20),
	}
	for _, args := range [][]string{{"hook", "report-mode"}, {"hook", "report-mode", "extra", "--x"}} {
		for _, in := range inputs {
			stdin = strings.NewReader(in)
			var out, errOut bytes.Buffer
			if code := run(context.Background(), args, &out, &errOut); code != 0 ||
				out.Len() != 0 || errOut.Len() != 0 {
				t.Errorf("%q %.20q: exit code %d, stdout %q, stderr %q", args, in, code, out.String(), errOut.String())
			}
		}
	}
	// A socket that is a plain file, not a socket, is a send failure: still 0.
	modeSocket = t.TempDir() + "/file"
	if err := os.WriteFile(modeSocket, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	stdin = strings.NewReader(`{"permission_mode":"plan"}`)
	if code := run(context.Background(), []string{"hook", "report-mode"}, io.Discard, io.Discard); code != 0 {
		t.Errorf("exit code %d with a file for the socket", code)
	}
}

// The context-read child runs as the agent's user too: no setup, no banner,
// the answer on stdout alone.
func TestContextReadRunsBeforeAnySetup(t *testing.T) {
	oldStdin, oldPrepare, oldListen := stdin, prepare, listen
	t.Cleanup(func() { stdin, prepare, listen = oldStdin, oldPrepare, oldListen })
	prepare = func(context.Context, io.Writer) func() {
		t.Error("the child ran the system setup")
		return func() {}
	}
	listen = func(uint32) (net.Listener, error) {
		t.Error("the child opened a listener")
		return nil, errors.New("no")
	}
	base := t.TempDir()
	stdin = strings.NewReader(`{"base":"` + base + `","path":"absent","folder":false,"op":"list","index":0}`)
	var out, errOut bytes.Buffer
	if code := run(context.Background(), []string{"context-read"}, &out, &errOut); code != 0 {
		t.Fatalf("exit code %d, stderr %q", code, errOut.String())
	}
	if out.String() != `{"status":"notFound"}` || errOut.Len() != 0 {
		t.Errorf("stdout %q, stderr %q", out.String(), errOut.String())
	}
	// A malformed request: exit 2, nothing written.
	stdin = strings.NewReader(`{"base":"` + base + `","path":"../x","folder":false,"op":"list","index":0}`)
	out.Reset()
	if code := run(context.Background(), []string{"context-read"}, &out, &errOut); code != 2 || out.Len() != 0 {
		t.Errorf("exit code %d, stdout %q", code, out.String())
	}
}
