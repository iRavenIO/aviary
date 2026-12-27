package run

import (
	"context"
	"errors"
	"io"
	"net"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/agent/agenttest"
	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// hostForward is the host's end of one forward connection.
type hostForward struct {
	conn   net.Conn
	served chan struct{} // closed when Forward returned
}

func openForward(t *testing.T, e *env) *hostForward {
	t.Helper()
	guestEnd, hostEnd, err := agenttest.Pair()
	if err != nil {
		t.Fatal(err)
	}
	h := &hostForward{conn: hostEnd, served: make(chan struct{})}
	go func() {
		defer close(h.served)
		e.r.Forward(context.Background(), guestEnd)
	}()
	t.Cleanup(func() { _ = hostEnd.Close(); _ = guestEnd.Close() })
	return h
}

// answer reads the guest's answer; nil is ready.
func (h *hostForward) answer(t *testing.T) error {
	t.Helper()
	_ = h.conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	defer func() { _ = h.conn.SetReadDeadline(time.Time{}) }()
	return proto.ReadForwardAnswer(h.conn)
}

func (h *hostForward) refusedWith(t *testing.T, want proto.ForwardRefusal) {
	t.Helper()
	err := h.answer(t)
	var re *proto.ForwardRefusedError
	if !errors.As(err, &re) || re.Reason != want {
		t.Fatalf("answer %v, want refused %s", err, want)
	}
	h.closed(t)
}

// closed waits until the guest closed the connection and Forward returned.
func (h *hostForward) closed(t *testing.T) {
	t.Helper()
	_ = h.conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	// Linux resets a socket that is closed with bytes still unread.
	if n, err := io.Copy(io.Discard, h.conn); n != 0 || err != nil && !errors.Is(err, syscall.ECONNRESET) {
		t.Fatalf("after the answer: %d bytes, %v", n, err)
	}
	select {
	case <-h.served:
	case <-time.After(5 * time.Second):
		t.Fatal("Forward did not return")
	}
}

// freeLoopback is a listener on 127.0.0.1 at a port chosen free now.
func freeLoopback(t *testing.T) (*net.TCPListener, int64) {
	t.Helper()
	l, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = l.Close() })
	return l, int64(l.Addr().(*net.TCPAddr).Port)
}

func forwardEnv(t *testing.T, ports ...int64) *env {
	t.Helper()
	e := newEnv(t, func(c *Config) {
		c.ForwardFirstFrameWait = 300 * time.Millisecond
		c.ForwardDialWait = 2 * time.Second
	})
	e.configure(func(m *proto.ConfigureRun) { m.ForwardPorts = ports }, "true")
	return e
}

func TestForwardBeforeTheRunIsRefused(t *testing.T) {
	e := newEnv(t, nil)
	h := openForward(t, e)
	h.refusedWith(t, proto.ForwardNotReady)
}

// The relay carries bytes both ways and handles half-close: the host's end
// of input reaches the service as EOF while the service still answers.
func TestForwardRelaysWithHalfClose(t *testing.T) {
	l, port := freeLoopback(t)
	e := forwardEnv(t, port)
	serviceGot := make(chan string, 1)
	go func() {
		c, err := l.Accept()
		if err != nil {
			return
		}
		defer func() { _ = c.Close() }()
		b, _ := io.ReadAll(c) // up to the host's half-close
		serviceGot <- string(b)
		_, _ = c.Write([]byte("answer after EOF"))
	}()
	h := openForward(t, e)
	if _, err := h.conn.Write(proto.EncodeForwardOpen(uint32(port))); err != nil {
		t.Fatal(err)
	}
	if err := h.answer(t); err != nil {
		t.Fatalf("answer %v", err)
	}
	if _, err := h.conn.Write([]byte("request")); err != nil {
		t.Fatal(err)
	}
	if err := h.conn.(*net.UnixConn).CloseWrite(); err != nil {
		t.Fatal(err)
	}
	select {
	case got := <-serviceGot:
		if got != "request" {
			t.Fatalf("the service got %q", got)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the service saw no EOF")
	}
	_ = h.conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	back, err := io.ReadAll(h.conn)
	if err != nil || string(back) != "answer after EOF" {
		t.Fatalf("the host got %q, %v", back, err)
	}
	select {
	case <-h.served:
	case <-time.After(5 * time.Second):
		t.Fatal("Forward did not return")
	}
	if n := e.r.openForwards(); n != 0 {
		t.Fatalf("%d forwards left", n)
	}
}

// A port not in the run's list is refused and never dialled.
func TestForwardRefusesAPortNotInTheList(t *testing.T) {
	l, port := freeLoopback(t)
	_, other := freeLoopback(t)
	e := forwardEnv(t, other)
	var accepted atomic.Int32
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			accepted.Add(1)
			_ = c.Close()
		}
	}()
	h := openForward(t, e)
	_, _ = h.conn.Write(proto.EncodeForwardOpen(uint32(port)))
	h.refusedWith(t, proto.ForwardNotForwarded)
	if accepted.Load() != 0 {
		t.Fatal("the guest dialled a port that is not forwarded")
	}
}

func TestForwardRefusesBadOpenFrames(t *testing.T) {
	_, port := freeLoopback(t)
	e := forwardEnv(t, port)
	cases := map[string][]byte{
		"port zero":  proto.EncodeForwardOpen(0),
		"port 65536": proto.EncodeForwardOpen(65536),
		"wrong type": append([]byte{0, 0, 0, 4, 0x02}, 0, 0, 0x1f, 0x90),
		"oversized":  append([]byte{0, 0x10, 0, 0, proto.ForwardTypeOpen}, make([]byte, 64)...),
		"too short":  {0, 0, 0, 2, proto.ForwardTypeOpen, 0x1f, 0x90},
	}
	for what, b := range cases {
		t.Run(what, func(t *testing.T) {
			h := openForward(t, e)
			_, _ = h.conn.Write(b)
			h.refusedWith(t, proto.ForwardMalformed)
		})
	}
}

// No open frame within the wait closes the connection.
func TestForwardClosesWithoutAnOpenFrame(t *testing.T) {
	_, port := freeLoopback(t)
	e := forwardEnv(t, port)
	h := openForward(t, e)
	start := time.Now()
	h.closed(t)
	if time.Since(start) > 3*time.Second {
		t.Fatal("the wait was not applied")
	}
}

func TestForwardReportsADialFailure(t *testing.T) {
	l, port := freeLoopback(t)
	_ = l.Close() // nothing listens on the port now
	e := forwardEnv(t, port)
	h := openForward(t, e)
	_, _ = h.conn.Write(proto.EncodeForwardOpen(uint32(port)))
	h.refusedWith(t, proto.ForwardDialFailed)
}

// MaxForwards connections at once; one more is refused. A connection that
// waits for its open frame counts.
func TestForwardLimit(t *testing.T) {
	_, port := freeLoopback(t)
	e := newEnv(t, func(c *Config) { c.ForwardFirstFrameWait = 30 * time.Second })
	e.configure(func(m *proto.ConfigureRun) { m.ForwardPorts = []int64{port} }, "true")
	held := make([]*hostForward, 0, MaxForwards)
	for range MaxForwards {
		held = append(held, openForward(t, e))
	}
	deadline := time.Now().Add(5 * time.Second)
	for e.r.openForwards() < MaxForwards && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if n := e.r.openForwards(); n != MaxForwards {
		t.Fatalf("%d admitted", n)
	}
	openForward(t, e).refusedWith(t, proto.ForwardFull)
	// One place frees up: the next one is taken again.
	_ = held[0].conn.Close()
	<-held[0].served
	h := openForward(t, e)
	_, _ = h.conn.Write(proto.EncodeForwardOpen(0))
	h.refusedWith(t, proto.ForwardMalformed)
}

// Stop (poweroff) and the flush end every relay; none starts after.
func TestForwardEndsAtStop(t *testing.T) {
	l, port := freeLoopback(t)
	e := forwardEnv(t, port)
	go func() {
		c, err := l.Accept()
		if err != nil {
			return
		}
		_, _ = io.Copy(io.Discard, c)
		_ = c.Close()
	}()
	h := openForward(t, e)
	_, _ = h.conn.Write(proto.EncodeForwardOpen(uint32(port)))
	if err := h.answer(t); err != nil {
		t.Fatal(err)
	}
	e.r.Stop()
	h.closed(t)
	if n := e.r.openForwards(); n != 0 {
		t.Fatalf("%d forwards left", n)
	}
	openForward(t, e).refusedWith(t, proto.ForwardNotReady)
}
