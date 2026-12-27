package link

import (
	"encoding/binary"
	"time"
)

// Lane names one of the two connections of a link.
type Lane uint8

const (
	// Main carries everything but network frames. Its streams outlive a broken connection.
	Main Lane = iota
	// Frames carries the frames of the program's network. Its streams end with their connection.
	Frames
	laneCount
)

// maxStreamsEver is how many streams one end can open on one lane, since the numbers of streams have
// 32 bits and the two ends share them.
const maxStreamsEver = 1<<31 - 1

// reserve is what small and urgent frames may add to InFlight, so that a full transfer leaves them room.
const reserve = 64 << 10

// keptCost is what a kept frame counts beside its bytes. It bounds the number of tiny frames kept.
const keptCost = 64

// kept is a numbered frame that the peer has not confirmed.
type kept struct {
	bytes []byte
	at    time.Time // when it was last given to a connection
}

// lane is one direction pair of numbered frames with the streams in them. It lives longer than its
// connection. The mutex of the link guards all of it.
type lane struct {
	link *Link
	conn *conn // nil while broken

	// Sending. kept holds the frames acked+1 to acked+len(kept). The first written of them were given to
	// the present connection.
	acked     uint64
	kept      []kept
	keptBytes int
	written   int

	got uint64 // the number of the last frame received

	streams map[uint32]*Stream   // by number
	all     map[*Stream]struct{} // also those without a number yet

	opened   uint64 // streams this end opened, also those without a number yet
	assigned uint64 // streams this end gave a number
	credit   uint64 // how many the peer allows, since the start

	peerOpened uint64
	allowed    uint64 // how many this end allows the peer, since the start
	granted    uint64 // the last value the peer was told

	accept []*Stream // opened by the peer, not yet taken by Accept

	smalls []*Stream             // have a reset or a window to send
	queues [classCount][]*Stream // have an open, data or an end to send
	run    int                   // Interactive frames since the last Bulk frame
}

func newLane(l *Link, kind Lane) *lane {
	la := &lane{link: l, streams: map[uint32]*Stream{}, all: map[*Stream]struct{}{}}
	la.allowed = uint64(l.cfg.Streams)
	if kind == Frames {
		la.allowed = frameStreams
	}
	return la
}

// firstID gives the first stream number of one end: the guest has the odd ones, the keeper the even.
func (la *lane) firstID(local bool) uint32 {
	if local == la.link.guest {
		return 1
	}
	return 2
}

func (la *lane) kick() {
	if la.conn != nil {
		la.conn.kick()
	}
}

// The stream side.

// ready puts a stream in the queue of its class if it has something to send.
func (la *lane) ready(s *Stream) {
	if !s.inReady && s.sendable() {
		s.inReady = true
		la.queues[s.class] = append(la.queues[s.class], s)
		la.kick()
	}
}

func (s *Stream) sendable() bool {
	if s.gone || s.err != nil || s.finSent {
		return false
	}
	return s.id == 0 || len(s.out) > 0 && s.sent < s.limit || len(s.out) == 0 && s.finAsked
}

// small puts a stream in the queue for a reset or a window.
func (la *lane) small(s *Stream) {
	if !s.inSmall && !s.gone {
		s.inSmall = true
		la.smalls = append(la.smalls, s)
		la.kick()
	}
}

// offer tells the peer of new room, in steps of half a window.
func (la *lane) offer(s *Stream) {
	if s.id != 0 && s.err == nil && !s.finGot && s.room()-s.offered >= uint64(la.link.cfg.Window/2) {
		la.small(s)
	}
}

// room is the position up to which this end can take bytes.
func (s *Stream) room() uint64 { return s.taken + uint64(s.link.cfg.Window) }

// settle forgets a stream that both ends have finished and whose bytes were read.
func (la *lane) settle(s *Stream) {
	if s.finSent && s.finGot && len(s.in) == 0 {
		la.drop(s)
	}
}

// drop forgets a stream. One that the peer opened makes room for another.
func (la *lane) drop(s *Stream) {
	if s.gone {
		return
	}
	s.gone = true
	delete(la.all, s)
	delete(la.streams, s.id)
	if s.local {
		return
	}
	for i, waiting := range la.accept {
		if waiting == s {
			la.accept = append(la.accept[:i], la.accept[i+1:]...)
			break
		}
	}
	la.allowed = min(la.allowed+1, maxStreamsEver)
	la.kick()
}

// The sending side.

// next gives the next numbered frame to write, or nil if there is none or the peer must first confirm
// some. This order is what keeps a Stop from waiting behind bulk data.
func (la *lane) next(now time.Time) []byte {
	if la.written < len(la.kept) { // sent before the connection broke
		k := &la.kept[la.written]
		la.written++
		k.at = now
		return k.bytes
	}
	if la.keptBytes >= la.link.cfg.InFlight+reserve {
		return nil
	}
	for len(la.smalls) > 0 {
		s := la.smalls[0]
		la.smalls = la.smalls[1:]
		s.inSmall = false
		if f, ok := la.smallFrame(s); ok {
			return la.keep(f, now)
		}
	}
	if la.allowed > la.granted {
		la.granted = la.allowed
		return la.keep(frame{kind: typeStreams, payload: number(la.granted)}, now)
	}
	if f, ok := la.pop(Control); ok {
		return la.keep(f, now)
	}
	if la.keptBytes >= la.link.cfg.InFlight {
		return nil
	}
	first, second := Interactive, Bulk
	if la.run >= interactiveRun {
		first, second = Bulk, Interactive
	}
	for _, class := range []Class{first, second} {
		if f, ok := la.pop(class); ok {
			if la.run++; class == Bulk {
				la.run = 0
			}
			return la.keep(f, now)
		}
	}
	return nil
}

func number(n uint64) []byte { return binary.BigEndian.AppendUint64(nil, n) }

// keep numbers a frame and holds it until the peer confirms it.
func (la *lane) keep(f frame, now time.Time) []byte {
	f.position = la.acked + uint64(len(la.kept)) + 1
	b := f.encode()
	la.kept = append(la.kept, kept{b, now})
	la.keptBytes += len(b) + keptCost
	la.written++
	return b
}

// confirm forgets the frames up to n, which the peer says it has.
func (la *lane) confirm(n uint64, atMost int) error {
	if n < la.acked || n-la.acked > uint64(atMost) {
		return faultf("confirms frame %d, outside %d to %d", n, la.acked, la.acked+uint64(atMost))
	}
	count := int(n - la.acked)
	for i := range la.kept[:count] {
		la.keptBytes -= len(la.kept[i].bytes) + keptCost
		la.kept[i].bytes = nil
	}
	la.kept = la.kept[count:]
	la.written -= min(la.written, count)
	la.acked = n
	return nil
}

func (la *lane) smallFrame(s *Stream) (frame, bool) {
	switch {
	case s.gone:
		return frame{}, false
	case s.resetAsked:
		la.drop(s)
		return frame{kind: typeReset, stream: s.id, payload: binary.BigEndian.AppendUint32(nil, s.resetCode)}, true
	case s.finGot || s.err != nil:
		return frame{}, false
	}
	s.offered = s.room()
	return frame{kind: typeWindow, stream: s.id, payload: number(s.offered)}, true
}

// pop makes one frame of the first stream of a class and puts the stream back at the end.
func (la *lane) pop(class Class) (frame, bool) {
	for len(la.queues[class]) > 0 {
		s := la.queues[class][0]
		la.queues[class] = la.queues[class][1:]
		s.inReady = false
		if !s.sendable() {
			continue
		}
		f := la.streamFrame(s)
		la.ready(s)
		return f, true
	}
	return frame{}, false
}

func (la *lane) streamFrame(s *Stream) frame {
	switch {
	case s.id == 0:
		s.id = la.firstID(true) + uint32(2*la.assigned)
		la.assigned++
		la.streams[s.id] = s
		la.offer(s)
		return frame{kind: typeOpen, stream: s.id, payload: append([]byte{byte(s.class)}, s.label...)}
	case len(s.out) > 0:
		n := int(min(uint64(min(len(s.out), MaxData)), s.limit-s.sent))
		f := frame{kind: typeData, stream: s.id, payload: append([]byte(nil), s.out[:n]...)}
		s.out = s.out[n:]
		s.sent += uint64(n)
		if len(s.out) == 0 {
			s.out = nil
		}
		s.writable.Broadcast()
		return f
	}
	s.finSent = true
	la.settle(s)
	return frame{kind: typeFin, stream: s.id}
}

// The receiving side. Every error is a fault of the peer.

// take handles a numbered frame.
func (la *lane) take(f frame) error {
	if f.position != la.got+1 {
		return faultf("frame %d after frame %d", f.position, la.got)
	}
	la.got++
	switch f.kind {
	case typeStreams:
		n := binary.BigEndian.Uint64(f.payload)
		if n <= la.credit || n > maxStreamsEver {
			return faultf("allows %d streams after %d", n, la.credit)
		}
		la.credit = n
		la.link.notify()
		return nil
	case typeOpen:
		return la.takeOpen(f)
	}
	s := la.streams[f.stream]
	if s == nil {
		local := f.stream%2 == la.firstID(true)%2
		known := la.peerOpened
		if local {
			known = la.assigned
		}
		if uint64(f.stream-la.firstID(local))/2 >= known {
			return faultf("frame of type %d for stream %d, which was never opened", f.kind, f.stream)
		}
		return nil // sent before the peer knew that the stream is over
	}
	switch f.kind {
	case typeData:
		return la.takeData(s, f.payload)
	case typeWindow:
		n := binary.BigEndian.Uint64(f.payload)
		if n <= s.limit {
			return faultf("window of stream %d goes from %d to %d", s.id, s.limit, n)
		}
		s.limit = n
		la.ready(s)
	case typeFin:
		if s.finGot {
			return faultf("second end of stream %d", s.id)
		}
		s.finGot = true
		s.readable.Broadcast()
		la.settle(s)
	case typeReset:
		if s.err == nil {
			s.in = nil
			s.finGot = false
			s.fail(&ResetError{binary.BigEndian.Uint32(f.payload)})
		}
		la.drop(s)
	}
	return nil
}

func (la *lane) takeOpen(f frame) error {
	if la.peerOpened >= la.granted {
		return faultf("opens more than the %d streams allowed", la.granted)
	}
	if want := la.firstID(false) + uint32(2*la.peerOpened); f.stream != want {
		return faultf("opens stream %d instead of %d", f.stream, want)
	}
	class := Class(f.payload[0])
	if class >= classCount {
		return faultf("opens a stream of class %d", class)
	}
	la.peerOpened++
	s := newStream(la, class, string(f.payload[1:]), false)
	s.id = f.stream
	la.streams[s.id] = s
	la.accept = append(la.accept, s)
	la.offer(s)
	la.link.notify()
	return nil
}

func (la *lane) takeData(s *Stream, p []byte) error {
	if s.finGot {
		return faultf("data after the end of stream %d", s.id)
	}
	if uint64(len(p)) > s.offered-s.got {
		return faultf("stream %d goes past its window at %d", s.id, s.offered)
	}
	s.got += uint64(len(p))
	if s.closed || s.err != nil {
		s.taken = s.got
		la.offer(s)
		return nil
	}
	s.in = append(s.in, p...)
	s.readable.Broadcast()
	return nil
}
