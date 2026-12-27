package pod

import (
	"context"
	"errors"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/link"
)

// tunnel carries packets between the program's network device and the keeper. While it is down, and it is
// down unless both connections of the link stand, every packet of the program is thrown away.
type tunnel struct {
	dev Device

	mu     sync.Mutex
	stream *link.Stream // nil while down
}

const (
	// firstReopen is the pause before a tunnel that ended is opened again while the link stands. Each next
	// pause is twice as long, up to lastReopen. A tunnel that lived for steady begins again with the first.
	firstReopen = 100 * time.Millisecond
	lastReopen  = 5 * time.Second
	steady      = time.Minute
)

// errTunnel says that the tunnel ended and not the link.
var errTunnel = errors.New("the tunnel ended")

// pump reads the device until it fails. It never stops reading, so nothing waits in the device from before
// a break to leave after it.
func (t *tunnel) pump() error {
	buf := make([]byte, link.MaxPacket+1)
	for {
		n, err := t.dev.Read(buf)
		if err != nil {
			return err
		}
		t.mu.Lock()
		s := t.stream
		t.mu.Unlock()
		if s == nil || n < link.MinPacket || n > link.MaxPacket {
			continue
		}
		// down resets the stream, which ends a Write that waits and drops what is still queued.
		_ = link.WritePacket(s, buf[:n])
	}
}

// down stops the network. When it returns, no packet of the program gets as far as the link.
func (t *tunnel) down() error {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.stream != nil {
		t.stream.Reset(0)
		t.stream = nil
	}
	return t.dev.Carrier(false)
}

// up starts the network on a new stream. ended is called when the stream is over, also when it could not be
// opened, and broken when the keeper broke the protocol.
func (t *tunnel) up(ctx context.Context, l *link.Link, ended, broken func()) error {
	s, err := l.OpenChannel(ctx, link.TunnelChannel, "")
	if err != nil {
		ended()
		return nil
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	if err := t.dev.Carrier(true); err != nil {
		s.Reset(0)
		return err
	}
	t.stream = s
	go func() {
		defer ended()
		buf := make([]byte, link.MaxPacket)
		for {
			p, err := link.ReadPacket(s, buf)
			if err != nil {
				if errors.Is(err, link.ErrChannel) {
					broken()
				}
				return
			}
			// A packet that the kernel does not take is lost, as on any network.
			_, _ = t.dev.Write(p)
		}
	}()
	return nil
}

// follow keeps the network up while the link stands and takes it down at each break. It returns when the
// link ends or the device fails, with the network down. first is called when the network is up the first time.
func (t *tunnel) follow(ctx context.Context, l *link.Link, first, broken func()) error {
	var last link.State
	up := false
	since, pause := time.Now(), firstReopen
	// one ends with ctx and with the present tunnel.
	one, end := context.WithCancelCause(ctx)
	defer func() { end(nil) }()
	for {
		now, err := l.WaitState(one, last)
		alone := err != nil && ctx.Err() == nil && l.Err() == nil // the tunnel ended, the link did not
		// Breaks also counts a break that was mended before this loop saw it.
		if up && (err != nil || now.Breaks != last.Breaks || !now.Main || !now.Frames) {
			up = false
			if err := t.down(); err != nil {
				return err
			}
		}
		if alone {
			if time.Since(since) > steady {
				pause = firstReopen
			}
			select {
			case <-ctx.Done():
				return nil
			case <-l.Done():
				return nil
			case <-time.After(pause):
			}
			pause = min(2*pause, lastReopen)
			end(nil)
			one, end = context.WithCancelCause(ctx)
			last = link.State{} // so that the present state is looked at, whatever it is
			continue
		}
		if err != nil {
			return nil
		}
		last = now
		if !up && now.Main && now.Frames {
			end(nil)
			one, end = context.WithCancelCause(ctx)
			mine := end
			if err := t.up(ctx, l, func() { mine(errTunnel) }, broken); err != nil {
				return err
			}
			up, since = true, time.Now()
			if first != nil && one.Err() == nil {
				first()
				first = nil
			}
		}
	}
}
