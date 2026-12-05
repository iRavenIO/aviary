package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"strings"
	"sync"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/agent/agenttest"
	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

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
	for _, p := range []uint32{proto.PortControl, proto.PortTerminal, proto.PortEvents, proto.PortBulk, proto.PortShell, proto.PortForward} {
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
