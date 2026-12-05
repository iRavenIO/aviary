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

	mdvsock "github.com/mdlayher/vsock"

	"gitlab.com/koushamad/aviary/guest/linux/internal/agent/agenttest"
	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// vsockListener wraps an agenttest listener so that each connection's peer
// carries a *vsock.Addr, the address type the kernel listener gives.
type vsockListener struct{ *agenttest.Listener }

func (l vsockListener) Accept() (net.Conn, error) {
	c, err := l.Listener.Accept()
	if err != nil {
		return nil, err
	}
	a, ok := c.RemoteAddr().(agenttest.Addr)
	if !ok {
		_ = c.Close()
		return nil, errors.New("unexpected peer address")
	}
	return vsockConn{Conn: c, remote: &mdvsock.Addr{ContextID: a.CID, Port: a.Port}}, nil
}

type vsockConn struct {
	net.Conn
	remote net.Addr
}

func (c vsockConn) RemoteAddr() net.Addr { return c.remote }

// readsNothing reports whether the guest closed c without sending a byte.
func readsNothing(t *testing.T, c net.Conn) bool {
	t.Helper()
	_ = c.SetReadDeadline(time.Now().Add(5 * time.Second))
	n, err := c.Read(make([]byte, 64))
	return n == 0 && errors.Is(err, io.EOF)
}

func TestUseVsockServesTheHostOnly(t *testing.T) {
	transport(t, nil, nil)
	var mu sync.Mutex
	listeners := map[uint32]*agenttest.Listener{}
	var bound []uint32
	ready := make(chan struct{})
	useVsock(func(port uint32) (net.Listener, error) {
		mu.Lock()
		defer mu.Unlock()
		bound = append(bound, port)
		l := agenttest.NewListener(port)
		listeners[port] = l
		if len(listeners) == 4 {
			close(ready)
		}
		return vsockListener{l}, nil
	})

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	console := &lockedBuffer{}
	var errOut bytes.Buffer
	code := make(chan int, 1)
	go func() { code <- run(ctx, nil, console, &errOut) }()
	select {
	case <-ready:
	case <-time.After(10 * time.Second):
		t.Fatalf("the guest did not listen; stderr %q", errOut.String())
	}

	mu.Lock()
	for _, p := range bound {
		if p < proto.PortForward || p > proto.PortBulk {
			t.Fatalf("bound port %d", p)
		}
	}
	served := map[uint32]*agenttest.Listener{}
	for p, l := range listeners {
		served[p] = l
	}
	mu.Unlock()

	// Every peer that is not the host is closed before a byte, on every
	// port: the hypervisor, the local loopback, the guest's own CID and
	// another VM.
	for _, cid := range []uint32{0, 1, 3, 4, 0xFFFFFFFF} {
		for port, l := range served {
			c, err := l.Dial(cid)
			if err != nil {
				t.Fatal(err)
			}
			if !readsNothing(t, c) {
				t.Fatalf("CID %d on port %d was not refused", cid, port)
			}
			_ = c.Close()
		}
	}

	// The host gets hello on the control port.
	c, err := served[proto.PortControl].Dial(agenttest.HostCID)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = c.Close() }()
	_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
	f, err := proto.NewReader(c).ReadFrame()
	if err != nil {
		t.Fatal(err)
	}
	if m, err := proto.DecodeGuestControlFrame(f); err != nil {
		t.Fatal(err)
	} else if _, ok := m.(proto.Hello); !ok {
		t.Fatalf("first message %#v", m)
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
	if !strings.Contains(console.String(), "not the host") {
		t.Fatalf("console %q", console.String())
	}
}

func TestUseVsockRefusesAPortThatIsNotAChannel(t *testing.T) {
	transport(t, nil, nil)
	useVsock(func(port uint32) (net.Listener, error) {
		return vsockListener{agenttest.NewListener(port)}, nil
	})
	for _, port := range []uint32{1017, 1024, 1027} {
		if l, err := listen(port); err == nil {
			_ = l.Close()
			t.Fatalf("port %d was opened", port)
		}
	}
	if isHost(&mdvsock.Addr{ContextID: 1, Port: 1020}) {
		t.Fatal("the local CID passed the peer check")
	}
	if !isHost(&mdvsock.Addr{ContextID: 2, Port: 1020}) {
		t.Fatal("the host failed the peer check")
	}
}
