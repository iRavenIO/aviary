package run

import (
	"context"
	"errors"
	"io"
	"net"
	"slices"
	"strconv"
	"sync"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// Port forwarding (ruling M1 of M5 wave 13). Each host connection on
// proto.PortForward is one forwarded TCP connection. Its open frame names a
// guest TCP port; the guest dials 127.0.0.1:<port> inside the VM, never any
// other address, and relays the bytes both ways until both sides closed.
//
// Nothing of a forwarded connection is logged beyond its port and the reason
// of a refusal: no bytes, no peer data.

const (
	// MaxForwards is the most forwarded connections at once for the run. A
	// connection that waits for its open frame counts.
	MaxForwards = 32
	// ForwardFirstFrameWait is how long a new connection may take to send
	// its open frame. Spec is silent: 10 seconds, the shells' number.
	ForwardFirstFrameWait = 10 * time.Second
	// ForwardDialWait bounds the dial to 127.0.0.1 in the VM. Spec is
	// silent: 5 seconds; a local dial answers at once or not at all.
	ForwardDialWait = 5 * time.Second
	// forwardAnswerWait bounds the write of the answer frame.
	forwardAnswerWait = 10 * time.Second
	// forwardHost is the only address the guest dials for a forwarded port.
	forwardHost = "127.0.0.1"
)

// forwardSet holds the run's forwarded connections.
type forwardSet struct {
	mu     sync.Mutex
	count  int                   // admitted: waiting for the open frame, dialling or relaying
	conns  map[net.Conn]struct{} // every connection of an admitted relay, both sides
	closed bool                  // the flush or poweroff began: no new relay
}

// Forward serves one connection of the forward port until the relay ends.
func (r *Runner) Forward(ctx context.Context, c net.Conn) {
	defer func() { _ = c.Close() }()
	stop := context.AfterFunc(ctx, func() { _ = c.Close() })
	defer stop()

	if why := r.admitForward(c); why != 0 {
		r.refuseForward(c, why)
		return
	}
	defer r.releaseForward(c)

	port, ok := r.forwardOpen(c)
	if !ok {
		return
	}
	r.mu.Lock()
	allowed := slices.Contains(r.conf.ForwardPorts, int64(port))
	r.mu.Unlock()
	if !allowed {
		r.refuseForward(c, proto.ForwardNotForwarded)
		return
	}
	dialer := net.Dialer{Timeout: r.cfg.ForwardDialWait}
	t, err := dialer.DialContext(ctx, "tcp4", net.JoinHostPort(forwardHost, strconv.FormatUint(uint64(port), 10)))
	if err != nil {
		r.cfg.Log("forward channel: port %d: dial failed", port)
		r.refuseForward(c, proto.ForwardDialFailed)
		return
	}
	defer func() { _ = t.Close() }()
	if !r.trackForward(t) {
		r.refuseForward(c, proto.ForwardNotReady)
		return
	}
	defer r.untrackForward(t)
	_ = c.SetWriteDeadline(time.Now().Add(forwardAnswerWait))
	if _, err := c.Write(proto.EncodeForwardReady()); err != nil {
		return
	}
	_ = c.SetWriteDeadline(time.Time{})
	relay(c, t)
}

// admitForward takes a place for c, or returns the reason of the refusal.
func (r *Runner) admitForward(c net.Conn) proto.ForwardRefusal {
	r.mu.Lock()
	st := r.st
	r.mu.Unlock()
	if st < stateConfigured {
		return proto.ForwardNotReady
	}
	r.forwards.mu.Lock()
	defer r.forwards.mu.Unlock()
	switch {
	case r.forwards.closed:
		return proto.ForwardNotReady
	case r.forwards.count >= MaxForwards:
		return proto.ForwardFull
	}
	r.forwards.count++
	if r.forwards.conns == nil {
		r.forwards.conns = map[net.Conn]struct{}{}
	}
	r.forwards.conns[c] = struct{}{}
	return 0
}

func (r *Runner) releaseForward(c net.Conn) {
	r.forwards.mu.Lock()
	r.forwards.count--
	delete(r.forwards.conns, c)
	r.forwards.mu.Unlock()
}

// trackForward records the dialled side, so endForwards closes it too.
func (r *Runner) trackForward(t net.Conn) bool {
	r.forwards.mu.Lock()
	defer r.forwards.mu.Unlock()
	if r.forwards.closed {
		return false
	}
	r.forwards.conns[t] = struct{}{}
	return true
}

func (r *Runner) untrackForward(t net.Conn) {
	r.forwards.mu.Lock()
	delete(r.forwards.conns, t)
	r.forwards.mu.Unlock()
}

// refuseForward sends one refused frame; the caller closes.
func (r *Runner) refuseForward(c net.Conn, why proto.ForwardRefusal) {
	r.cfg.Log("forward channel: refused: %s", why)
	_ = c.SetWriteDeadline(time.Now().Add(forwardAnswerWait))
	_, _ = c.Write(proto.EncodeForwardRefused(why))
}

// forwardOpen reads the open frame, which must come within
// ForwardFirstFrameWait. A refused frame gets a refused answer; a late or
// missing one closes the connection.
func (r *Runner) forwardOpen(c net.Conn) (uint32, bool) {
	timer := time.AfterFunc(r.cfg.ForwardFirstFrameWait, func() { _ = c.Close() })
	port, err := proto.ReadForwardOpen(c)
	if !timer.Stop() {
		r.cfg.Log("forward channel: no open frame in %s; connection closed", r.cfg.ForwardFirstFrameWait)
		return 0, false
	}
	if err != nil {
		var fe *proto.FrameError
		if errors.As(err, &fe) {
			r.cfg.Log("forward channel: %v", err)
			r.refuseForward(c, proto.ForwardMalformed)
		}
		return 0, false
	}
	return port, true
}

// halfCloser is a connection that can end its writing side alone.
type halfCloser interface{ CloseWrite() error }

// relay copies both ways until both directions ended. The end of one
// direction's input ends the other side's output only (half-close). An error
// in either direction ends both.
func relay(a, b net.Conn) {
	var wg sync.WaitGroup
	one := func(dst, src net.Conn) {
		defer wg.Done()
		if _, err := io.Copy(dst, src); err != nil {
			_ = a.Close()
			_ = b.Close()
			return
		}
		if hc, ok := dst.(halfCloser); ok {
			if hc.CloseWrite() == nil {
				return
			}
		}
		_ = a.Close()
		_ = b.Close()
	}
	wg.Add(2)
	go one(a, b)
	go one(b, a)
	wg.Wait()
}

// endForwards ends every forwarded connection and takes no new one from here
// on: for the flush and for poweroff.
func (r *Runner) endForwards() {
	r.forwards.mu.Lock()
	r.forwards.closed = true
	n := 0
	for c := range r.forwards.conns {
		_ = c.Close()
		n++
	}
	r.forwards.mu.Unlock()
	if n > 0 {
		r.cfg.Log("forward channel: %d connections closed for the end of the run", n)
	}
}

// openForwards reports how many forwarded connections are admitted. For
// tests.
func (r *Runner) openForwards() int {
	r.forwards.mu.Lock()
	defer r.forwards.mu.Unlock()
	return r.forwards.count
}
