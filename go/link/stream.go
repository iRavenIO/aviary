package link

import (
	"errors"
	"fmt"
	"io"
	"sync"
)

// Class says how urgent the bytes of a stream are. It is set when the stream is opened, and it holds
// for both directions.
type Class uint8

const (
	// Control goes before everything else. Use it for a few small messages, such as a Stop.
	Control Class = iota
	// Interactive is for what a person waits for, such as a terminal. It goes before Bulk, and still
	// leaves Bulk one frame in every nine.
	Interactive
	// Bulk is for everything large.
	Bulk
	classCount
)

// interactiveRun is how many Interactive frames may go out in a row while Bulk waits.
const interactiveRun = 8

var (
	// ErrClosed says that this end closed the stream or the link.
	ErrClosed = errors.New("link: closed")
	// ErrCut says that the connection of a Frames stream broke. The stream does not come back.
	ErrCut = errors.New("link: the connection of the stream broke")
)

// ResetError says that the peer gave up a stream. The meaning of Code is for the two ends to agree.
type ResetError struct{ Code uint32 }

func (e *ResetError) Error() string {
	return fmt.Sprintf("link: the peer reset the stream (%d)", e.Code)
}

// Stream is a two-way stream of bytes. Read and Write may be called at the same time.
type Stream struct {
	link  *Link
	lane  *lane
	class Class
	label string
	local bool   // opened by this end
	id    uint32 // zero until the open frame is made

	readable, writable sync.Cond // on link.mu, like every field below

	in      []byte
	got     uint64 // bytes received
	taken   uint64 // bytes read by the program, or thrown away
	offered uint64 // the position the peer may send up to, as it was told
	finGot  bool
	closed  bool // the program reads no more

	out      []byte
	sent     uint64 // bytes put into frames
	limit    uint64 // the position this end may send up to
	finAsked bool
	finSent  bool

	resetAsked bool
	resetCode  uint32

	err              error // why the stream ended early
	gone             bool  // the lane has forgotten it
	inSmall, inReady bool  // waits in a queue of the lane
}

func newStream(la *lane, class Class, label string, local bool) *Stream {
	s := &Stream{link: la.link, lane: la, class: class, label: label, local: local}
	s.readable.L, s.writable.L = &la.link.mu, &la.link.mu
	la.all[s] = struct{}{}
	return s
}

// Class gives the class that the opener chose.
func (s *Stream) Class() Class { return s.class }

// Label gives the text that the opener sent. From a peer it is any bytes, up to MaxLabel.
func (s *Stream) Label() string { return s.label }

// Read reads what has arrived. It gives io.EOF once everything was read and the peer closed its side.
// What arrived before the link ended can still be read.
func (s *Stream) Read(p []byte) (int, error) {
	s.link.mu.Lock()
	defer s.link.mu.Unlock()
	for {
		switch {
		case s.closed:
			if s.err != nil {
				return 0, s.err
			}
			return 0, ErrClosed
		case len(p) == 0:
			return 0, nil
		case len(s.in) > 0:
			n := copy(p, s.in)
			s.in = s.in[n:]
			if len(s.in) == 0 {
				s.in = nil
			}
			s.taken += uint64(n)
			s.lane.offer(s)
			s.lane.settle(s)
			return n, nil
		case s.finGot:
			return 0, io.EOF
		case s.err != nil:
			return 0, s.err
		}
		s.readable.Wait()
	}
}

// Write queues p. It waits while the peer does not take the bytes, also while the connection is broken.
// The end of Write does not mean that the peer has them.
func (s *Stream) Write(p []byte) (int, error) {
	s.link.mu.Lock()
	defer s.link.mu.Unlock()
	done := 0
	for {
		if s.err != nil {
			return done, s.err
		}
		if s.finAsked {
			return done, ErrClosed
		}
		n := min(len(p)-done, s.link.cfg.Window-len(s.out))
		if n > 0 {
			s.out = append(s.out, p[done:done+n]...)
			done += n
			s.lane.ready(s)
		}
		if done == len(p) {
			return done, nil
		}
		s.writable.Wait()
	}
}

// CloseWrite tells the peer that nothing more comes, after what was written. Reading goes on.
func (s *Stream) CloseWrite() error {
	s.link.mu.Lock()
	defer s.link.mu.Unlock()
	s.closeWrite()
	return nil
}

func (s *Stream) closeWrite() {
	if s.err != nil || s.finAsked {
		return
	}
	s.finAsked = true
	s.writable.Broadcast()
	s.lane.ready(s)
}

// Close ends both sides for this end. What was written still goes out, and what still arrives is thrown
// away. A stream counts against its opener until both ends closed it, so each end must call Close, Reset,
// or CloseWrite and read to the end.
func (s *Stream) Close() error {
	s.link.mu.Lock()
	defer s.link.mu.Unlock()
	if s.closed {
		return nil
	}
	s.closeWrite()
	s.closed = true
	s.in = nil
	s.taken = s.got
	s.readable.Broadcast()
	s.lane.offer(s)
	s.lane.settle(s)
	return nil
}

// Reset gives the stream up in both directions. What was not sent or not read is lost.
func (s *Stream) Reset(code uint32) {
	s.link.mu.Lock()
	defer s.link.mu.Unlock()
	if s.gone || s.err != nil {
		return
	}
	s.fail(ErrClosed)
	s.in, s.closed = nil, true
	if s.id == 0 {
		s.lane.drop(s)
		s.lane.opened--
		s.link.notify()
		return
	}
	s.resetAsked, s.resetCode = true, code
	s.lane.small(s)
}

// fail ends the stream for the program. What has arrived stays readable.
func (s *Stream) fail(err error) {
	if s.err == nil {
		s.err = err
	}
	s.out = nil
	s.readable.Broadcast()
	s.writable.Broadcast()
}
