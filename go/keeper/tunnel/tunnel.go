// Package tunnel is the keeper's end of the program's network: it carries Ethernet frames between the guest's
// tunnel stream (go/link, SPEC.md, section 8.4) and the helper av-netstack.
package tunnel

import (
	"errors"
	"io"
	"sync"

	"github.com/iRavenIO/aviary/go/link"
)

// ErrEnded says that a stream was over before it could be taken.
var ErrEnded = errors.New("tunnel: the stream has ended")

// ErrReplaced says that a newer stream took the place of this one.
var ErrReplaced = errors.New("tunnel: another stream took its place")

// Tunnel joins one helper to the guest's streams, one after another.
type Tunnel struct {
	// helper keeps the boundaries of messages: one Read or Write is one frame.
	helper io.ReadWriteCloser

	mu     sync.Mutex
	stream *link.Stream // nil while there is no tunnel
	err    error        // why the helper is gone
}

// New makes a Tunnel. helper is the socket for frames of av-netstack, which must keep the boundaries of
// messages. The Tunnel closes it when it fails.
func New(helper io.ReadWriteCloser) *Tunnel { return &Tunnel{helper: helper} }

// Run reads the helper until it is gone, and says why. No stream is carried after it.
func (t *Tunnel) Run() error {
	buf := make([]byte, link.MaxPacket+1) // one more, so that a frame that is too long shows
	for {
		n, err := t.helper.Read(buf)
		if err != nil {
			return t.lose(err)
		}
		t.mu.Lock()
		s := t.stream
		t.mu.Unlock()
		if s == nil || n < link.MinPacket || n > link.MaxPacket {
			continue
		}
		// A guest that takes nothing holds up its own network only. When its stream ends, so does this Write.
		_ = link.WritePacket(s, buf[:n])
	}
}

func (t *Tunnel) lose(err error) error {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.err == nil {
		t.err = err
	}
	if t.stream != nil {
		t.stream.Reset(0)
		t.stream = nil
	}
	_ = t.helper.Close()
	return t.err
}

// Take puts s in the place of the stream before it. Call it in the order in which Accept gave the streams, before
// the next Accept: a goroutine for each stream could take them in another order, and a dead one would then
// push out the live one. Take refuses a stream that has ended, and does not wait.
func (t *Tunnel) Take(s *link.Stream) error {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.err != nil {
		s.Reset(0)
		return t.err
	}
	if s.Ended() {
		s.Reset(0)
		return ErrEnded
	}
	if t.stream != nil {
		t.stream.Reset(0)
	}
	t.stream = s
	return nil
}

// Carry hands the guest's packets on s, which Take took, to the helper until the stream ends. An error that is
// link.ErrChannel says that the guest broke the protocol: the caller ends the link. After any other the caller
// waits for the guest's next stream, or for Run.
func (t *Tunnel) Carry(s *link.Stream) error {
	buf := make([]byte, link.MaxPacket)
	for {
		p, err := link.ReadPacket(s, buf)
		if err == nil {
			var mine bool
			if mine, err = t.give(s, p); mine && err != nil {
				return t.lose(err)
			}
		}
		if err != nil {
			t.mu.Lock()
			defer t.mu.Unlock()
			if t.stream != s {
				if t.err != nil {
					return t.err
				}
				return ErrReplaced
			}
			t.stream = nil
			s.Reset(0)
			return err
		}
	}
}

// give writes one frame, unless another stream took the place of s.
func (t *Tunnel) give(s *link.Stream, p []byte) (mine bool, err error) {
	t.mu.Lock()
	mine = t.stream == s
	t.mu.Unlock()
	if !mine {
		return false, ErrReplaced
	}
	_, err = t.helper.Write(p)
	return true, err
}
