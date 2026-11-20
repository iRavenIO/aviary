// Package agenttest gives tests a stand-in for the guest's vsock listeners:
// connections over Unix socket pairs whose remote address carries a CID, so
// the agent's peer check can be tested on the Mac.
package agenttest

import (
	"errors"
	"fmt"
	"net"
	"os"
	"sync"
	"syscall"
)

// HostCID is the context id of the host (spec 14.3).
const HostCID uint32 = 2

// Addr is the address of a vsock peer.
type Addr struct {
	CID  uint32
	Port uint32
}

// Network names the address family.
func (a Addr) Network() string { return "vsock" }

func (a Addr) String() string { return fmt.Sprintf("vm(%d):%d", a.CID, a.Port) }

// IsHost accepts an Addr with HostCID and nothing else.
func IsHost(addr net.Addr) bool {
	a, ok := addr.(Addr)
	return ok && a.CID == HostCID
}

// Listener is a net.Listener fed by Dial.
type Listener struct {
	port uint32
	ch   chan net.Conn
	done chan struct{}
	once sync.Once
}

// NewListener returns a listener for one port.
func NewListener(port uint32) *Listener {
	return &Listener{port: port, ch: make(chan net.Conn), done: make(chan struct{})}
}

// ErrClosed is returned by Dial after Close.
var ErrClosed = errors.New("agenttest: listener closed")

// Accept waits for the next Dial.
func (l *Listener) Accept() (net.Conn, error) {
	select {
	case c := <-l.ch:
		return c, nil
	case <-l.done:
		return nil, net.ErrClosed
	}
}

// Close stops Accept and Dial.
func (l *Listener) Close() error {
	l.once.Do(func() { close(l.done) })
	return nil
}

// Addr is the listener's own address, on the guest's CID.
func (l *Listener) Addr() net.Addr { return Addr{CID: 3, Port: l.port} }

// Dial connects as a peer with the given CID and returns the peer's end. It
// returns once the listener has taken the other end.
func (l *Listener) Dial(cid uint32) (net.Conn, error) {
	local, remote, err := Pair()
	if err != nil {
		return nil, err
	}
	guestEnd := &conn{Conn: local, remote: Addr{CID: cid, Port: 50000}, local: l.Addr()}
	select {
	case l.ch <- guestEnd:
		return remote, nil
	case <-l.done:
		_ = local.Close()
		_ = remote.Close()
		return nil, ErrClosed
	}
}

// Pair returns the two ends of a connected Unix stream socket pair. Unlike
// net.Pipe, writes are buffered by the kernel, as on vsock.
func Pair() (net.Conn, net.Conn, error) {
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err != nil {
		return nil, nil, err
	}
	a, err := fileConn(fds[0])
	if err != nil {
		_ = syscall.Close(fds[1])
		return nil, nil, err
	}
	b, err := fileConn(fds[1])
	if err != nil {
		_ = a.Close()
		return nil, nil, err
	}
	return a, b, nil
}

func fileConn(fd int) (net.Conn, error) {
	f := os.NewFile(uintptr(fd), "socketpair")
	defer func() { _ = f.Close() }()
	return net.FileConn(f)
}

type conn struct {
	net.Conn
	remote, local net.Addr
}

func (c *conn) RemoteAddr() net.Addr { return c.remote }
func (c *conn) LocalAddr() net.Addr  { return c.local }
