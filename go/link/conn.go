package link

import (
	"bufio"
	"crypto/tls"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"time"
)

// conn is one connection of a lane, after TLS. Two goroutines serve it. The reader never waits for the
// program or for the writer, so a stream that nobody reads holds up no other.
type conn struct {
	link *Link
	lane *lane
	raw  net.Conn
	sec  *tls.Conn
	in   *bufio.Reader
	buf  [headerSize + MaxData]byte // the reader's
	wake chan struct{}

	// Guarded by the mutex of the link.
	hello            []byte // the keeper's answer, which goes out first
	ack, ping, pong  bool   // due
	pongFor          uint64
	bye              []byte
	heard            time.Time // the last whole frame
	writing          time.Time // when the present write began, or zero
	over             bool
	stopTick, stopBy func() bool
}

func newConn(l *Link, raw net.Conn, sec *tls.Conn) *conn {
	return &conn{link: l, raw: raw, sec: sec, in: bufio.NewReaderSize(sec, 2*(headerSize+MaxData)), wake: make(chan struct{}, 1)}
}

func (c *conn) kick() {
	select {
	case c.wake <- struct{}{}:
	default:
	}
}

// next gives the bytes to write now, or nil. last says that nothing may follow them.
func (c *conn) next(now time.Time) (b []byte, last bool) {
	switch {
	case c.over:
		return nil, true
	case c.hello != nil:
		b, c.hello = c.hello, nil
		return b, false
	case c.bye != nil:
		return c.bye, true
	case c.link.err != nil:
		return nil, false
	case c.pong:
		c.pong = false
		return frame{kind: typePong, position: c.pongFor}.encode(), false
	case c.ack:
		c.ack = false
		return frame{kind: typeAck, position: c.lane.got}.encode(), false
	case c.ping:
		c.ping = false
		return frame{kind: typePing}.encode(), false
	}
	return c.lane.next(now), false
}

func (c *conn) write() {
	defer c.link.wg.Done()
	l := c.link
	for {
		l.mu.Lock()
		now := l.cfg.Clock.Now()
		b, last := c.next(now)
		if b != nil {
			c.writing = now
		}
		l.mu.Unlock()
		if b != nil {
			_, err := c.sec.Write(b)
			l.mu.Lock()
			c.writing = time.Time{}
			if err != nil {
				l.cut(c)
				last = true
			}
			l.mu.Unlock()
		}
		if last {
			return
		}
		if b == nil {
			<-c.wake
		}
	}
}

func (c *conn) read() {
	defer c.link.wg.Done()
	l := c.link
	for {
		f, err := readFrame(c.in, &c.buf)
		l.mu.Lock()
		if err == nil && l.err == nil && !c.over {
			err = c.take(f)
		} else if err == nil && f.kind == typeBye {
			l.cut(c) // both ends closed at the same time
		}
		var fault *FaultError
		if errors.As(err, &fault) {
			l.end(err, EndFault, true)
		} else if err != nil {
			l.cut(c)
		}
		l.mu.Unlock()
		if fault != nil {
			// The peer has until the end of byeWait to read the reason.
			_, _ = io.Copy(io.Discard, c.in)
			l.mu.Lock()
			l.cut(c)
			l.mu.Unlock()
			return
		}
		if err != nil {
			return
		}
	}
}

// take handles one frame from the peer.
func (c *conn) take(f frame) error {
	c.heard = c.link.cfg.Clock.Now()
	if f.numbered() {
		c.ack = true
		c.kick()
		return c.lane.take(f)
	}
	switch f.kind {
	case typeAck:
		c.kick()
		return c.lane.confirm(f.position, c.lane.written)
	case typePing:
		c.pong, c.pongFor = true, f.position
		c.kick()
	case typePong:
	case typeBye:
		c.link.end(&EndedError{EndCode(binary.BigEndian.Uint32(f.payload))}, EndClosed, false)
	default:
		return faultf("frame of type %d inside a connection", f.kind)
	}
	return nil
}

// tick looks at the deadlines of a connection and asks a quiet peer for a sign of life.
func (c *conn) tick() {
	l := c.link
	l.mu.Lock()
	defer l.mu.Unlock()
	if c.over || l.err != nil {
		return
	}
	now, limit := l.cfg.Clock.Now(), l.cfg.Silence
	late := func(since time.Time) bool { return !since.IsZero() && now.Sub(since) >= limit }
	if late(c.heard) || late(c.writing) || c.lane.written > 0 && late(c.lane.kept[0].at) {
		l.cut(c)
		return
	}
	if now.Sub(c.heard) >= limit/3 {
		c.ping = true
		c.kick()
	}
	c.stopTick = l.cfg.Clock.AfterFunc(limit/3, c.tick)
}
