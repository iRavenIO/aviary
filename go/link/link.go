package link

import (
	"context"
	"crypto/rand"
	"crypto/tls"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"sync"
	"time"
)

const (
	redialMin = 100 * time.Millisecond
	redialMax = 5 * time.Second
	// byeWait is how long an ended link gives the peer to read why.
	byeWait = 2 * time.Second
)

// EndCode says why the peer ended a link.
type EndCode uint32

const (
	EndClosed  EndCode = 0 // it closed the link
	EndFault   EndCode = 1 // this end broke the protocol
	EndUnknown EndCode = 2 // it does not know this link: the keeper or the guest is a new one
	EndGone    EndCode = 3 // a connection did not come back in time
)

// EndedError says that the peer ended the link.
type EndedError struct{ Code EndCode }

func (e *EndedError) Error() string { return fmt.Sprintf("link: the peer ended the link (%d)", e.Code) }

var (
	// ErrGone says that a connection did not come, or did not come back, in time.
	ErrGone = errors.New("link: the peer is gone")
	// ErrBusy says that too many connections were in their handshake at one time.
	ErrBusy = errors.New("link: too many handshakes")

	errRefused = errors.New("link: the connection does not belong to this link")
)

// Link is one end of a link. Its methods may be called at the same time.
type Link struct {
	cfg    Config
	guest  bool
	id     linkID // of this end
	dial   func(context.Context) (net.Conn, error)
	ctx    context.Context // ends with the link
	cancel context.CancelFunc
	wg     sync.WaitGroup // every goroutine that the link started, and every Attach

	mu       sync.Mutex
	err      error
	changed  chan struct{} // closed and replaced at each change that Open, Accept or WaitState waits for
	peer     linkID        // zero until the first connection
	lanes    [laneCount]*lane
	attempts [laneCount]uint64
	breaks   uint64
	pending  map[net.Conn]struct{}
	down     [laneCount]*absence
	lastErr  error // of the last connection that did not come about
}

// absence is the wait for a lane to come back.
type absence struct{ stop func() bool }

func newLink(cfg Config, guest bool) (*Link, error) {
	cfg, err := cfg.checked()
	if err != nil {
		return nil, err
	}
	l := &Link{cfg: cfg, guest: guest, changed: make(chan struct{}), pending: map[net.Conn]struct{}{}}
	if _, err := rand.Read(l.id[:]); err != nil {
		return nil, err
	}
	l.ctx, l.cancel = context.WithCancel(context.Background())
	for kind := range laneCount {
		l.lanes[kind] = newLane(l, kind)
	}
	l.mu.Lock()
	l.expect(Main, cfg.Connect)
	l.mu.Unlock()
	return l, nil
}

// Guest starts the guest's end. It dials at once, and again after each break, until the link ends. dial
// must give up when its context ends.
func Guest(cfg Config, dial func(context.Context) (net.Conn, error)) (*Link, error) {
	l, err := newLink(cfg, true)
	if err != nil {
		return nil, err
	}
	l.dial = dial
	l.wg.Add(int(laneCount))
	for kind := range laneCount {
		go l.hold(kind)
	}
	return l, nil
}

// Keeper starts the keeper's end. It dials nobody. Hand it connections with Serve or Attach.
func Keeper(cfg Config) (*Link, error) { return newLink(cfg, false) }

// Serve attaches every connection of a listener until the link ends, and then closes the listener.
func (l *Link) Serve(ln net.Listener) error {
	defer context.AfterFunc(l.ctx, func() { _ = ln.Close() })()
	for {
		raw, err := ln.Accept()
		if err != nil {
			if ended := l.Err(); ended != nil {
				return ended
			}
			return err
		}
		go func() { _ = l.Attach(raw) }()
	}
}

// Attach takes one connection from the guest and owns it from then on. It returns after the handshake.
// An error is about this connection. A stranger's connection does not disturb the link.
func (l *Link) Attach(raw net.Conn) error {
	if l.guest {
		_ = raw.Close()
		return errors.New("link: only a keeper takes connections")
	}
	done, err := l.begin(raw)
	if err != nil {
		return err
	}
	defer l.wg.Done()
	defer done()
	c := newConn(l, raw, tls.Server(raw, tlsConfig(l.cfg.Identity, l.cfg.Peer)))
	h, err := c.greet()
	if err == nil {
		err = l.admit(c, h)
	}
	if err != nil {
		if errors.Is(err, errRefused) {
			_, _ = c.sec.Write(byeFrame(EndUnknown))
		}
		_ = raw.Close()
	}
	return err
}

// begin enters a connection as one in its handshake, with a deadline. done takes it out again.
func (l *Link) begin(raw net.Conn) (done func(), err error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if err = l.err; err == nil && len(l.pending) >= maxHandshakes {
		err = ErrBusy
	}
	if err != nil {
		_ = raw.Close()
		return nil, err
	}
	l.wg.Add(1)
	l.pending[raw] = struct{}{}
	stop := l.cfg.Clock.AfterFunc(l.cfg.Handshake, func() { _ = raw.Close() })
	return func() {
		stop()
		l.mu.Lock()
		delete(l.pending, raw)
		l.mu.Unlock()
	}, nil
}

// greet completes TLS and reads the first frame.
func (c *conn) greet() (hello, error) {
	if err := c.sec.Handshake(); err != nil {
		return hello{}, err
	}
	f, err := readFrame(c.in, &c.buf)
	if err != nil {
		return hello{}, err
	}
	return asHello(f)
}

// admit decides about a connection whose sender has proved the guest's key.
func (l *Link) admit(c *conn, h hello) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.err != nil {
		return l.err
	}
	if h.keeper != (linkID{}) && h.keeper != l.id || l.peer != (linkID{}) && h.guest != l.peer {
		return errRefused
	}
	if l.peer == (linkID{}) && h.lane != Main {
		return faultf("lane %d before the main one", h.lane)
	}
	if h.attempt <= l.attempts[h.lane] {
		return faultf("connection %d after connection %d", h.attempt, l.attempts[h.lane])
	}
	l.attempts[h.lane] = h.attempt
	l.peer = h.guest
	if old := l.lanes[h.lane].conn; old != nil {
		l.cut(old) // the guest knows better that it is broken
	}
	answer := h
	answer.keeper, answer.received = l.id, l.lanes[h.lane].got
	c.hello = answer.encode()
	return l.install(c, h)
}

// install makes a connection the one of its lane. The streams go on from where the peer says it is.
func (l *Link) install(c *conn, h hello) error {
	la := l.lanes[h.lane]
	if err := la.confirm(h.received, len(la.kept)); err != nil {
		l.end(err, EndFault, true)
		return err
	}
	la.written = 0
	la.conn, c.lane = c, la
	c.heard = l.cfg.Clock.Now()
	c.stopTick = l.cfg.Clock.AfterFunc(l.cfg.Silence/3, c.tick)
	l.arrived(h.lane)
	if h.lane == Main && l.lanes[Frames].conn == nil && l.down[Frames] == nil {
		l.expect(Frames, l.cfg.Resume)
	}
	l.wg.Add(2)
	go c.read()
	go c.write()
	l.notify()
	return nil
}

// hold keeps one lane of the guest connected.
func (l *Link) hold(kind Lane) {
	defer l.wg.Done()
	if kind != Main && l.await(l.ctx, func() bool { return l.peer != linkID{} }) != nil {
		return
	}
	for pause := redialMin; ; {
		err := l.connect(kind)
		if err == nil {
			pause = redialMin
			if l.await(l.ctx, func() bool { return l.lanes[kind].conn == nil }) != nil {
				return
			}
		} else {
			l.mu.Lock()
			l.lastErr = err
			l.mu.Unlock()
		}
		if !l.sleep(pause) {
			return
		}
		if err != nil {
			pause = min(2*pause, redialMax)
		}
	}
}

func (l *Link) sleep(d time.Duration) bool {
	over := make(chan struct{})
	defer l.cfg.Clock.AfterFunc(d, func() { close(over) })()
	select {
	case <-over:
		return true
	case <-l.ctx.Done():
		return false
	}
}

// connect dials the keeper once for a lane.
func (l *Link) connect(kind Lane) error {
	ctx, cancel := context.WithCancel(l.ctx)
	defer cancel()
	stop := l.cfg.Clock.AfterFunc(l.cfg.Handshake, cancel)
	raw, err := l.dial(ctx)
	stop()
	if err != nil {
		return err
	}
	done, err := l.begin(raw)
	if err != nil {
		return err
	}
	defer l.wg.Done()
	defer done()

	l.mu.Lock()
	l.attempts[kind]++
	mine := hello{lane: kind, attempt: l.attempts[kind], guest: l.id, keeper: l.peer, received: l.lanes[kind].got}
	l.mu.Unlock()

	c := newConn(l, raw, tls.Client(raw, tlsConfig(l.cfg.Identity, l.cfg.Peer)))
	err = c.sec.Handshake()
	if err == nil {
		_, err = c.sec.Write(mine.encode())
	}
	var f frame
	if err == nil {
		f, err = readFrame(c.in, &c.buf)
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	if err == nil {
		err = l.answered(c, mine, f)
	}
	if err != nil {
		var fault *FaultError
		if errors.As(err, &fault) {
			l.end(err, EndFault, true)
		}
		_ = raw.Close()
	}
	return err
}

// answered handles the keeper's first frame. The keeper has proved its key.
func (l *Link) answered(c *conn, mine hello, f frame) error {
	if l.err != nil {
		return l.err
	}
	if f.kind == typeBye {
		l.end(&EndedError{EndCode(binary.BigEndian.Uint32(f.payload))}, EndClosed, false)
		return l.err
	}
	h, err := asHello(f)
	if err != nil {
		return err
	}
	if h.lane != mine.lane || h.attempt != mine.attempt || h.guest != mine.guest || h.keeper == (linkID{}) {
		return faultf("answer to another connection")
	}
	if l.peer != (linkID{}) && h.keeper != l.peer {
		return faultf("answer of another keeper")
	}
	l.peer = h.keeper
	return l.install(c, h)
}

// The functions below need the mutex.

func (l *Link) notify() {
	close(l.changed)
	l.changed = make(chan struct{})
}

// expect ends the link if a lane is not there after d.
// SetResume changes how long a connection that breaks from now on may take to come back.
func (l *Link) SetResume(d time.Duration) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if d > 0 {
		l.cfg.Resume = d
	}
}

func (l *Link) expect(kind Lane, d time.Duration) {
	l.arrived(kind)
	wait := &absence{}
	wait.stop = l.cfg.Clock.AfterFunc(d, func() {
		l.mu.Lock()
		defer l.mu.Unlock()
		if l.down[kind] != wait {
			return
		}
		err := ErrGone
		if l.lastErr != nil {
			err = fmt.Errorf("%w: %w", ErrGone, l.lastErr)
		}
		l.end(err, EndGone, true)
	})
	l.down[kind] = wait
}

func (l *Link) arrived(kind Lane) {
	if l.down[kind] != nil {
		l.down[kind].stop()
		l.down[kind] = nil
	}
}

// cut closes a connection. If its lane still used it, the lane waits for the next one.
func (l *Link) cut(c *conn) {
	if c.over {
		return
	}
	c.over = true
	_ = c.raw.Close()
	c.kick()
	if c.stopTick != nil {
		c.stopTick()
	}
	if c.stopBy != nil {
		c.stopBy()
	}
	la := c.lane
	if la.conn != c {
		return
	}
	la.conn = nil
	l.breaks++
	kind := Main
	if la == l.lanes[Frames] {
		kind = Frames
		for s := range la.all {
			s.fail(ErrCut)
			s.gone = true
		}
		l.lanes[Frames] = newLane(l, Frames)
	}
	l.expect(kind, l.cfg.Resume)
	l.notify()
}

func byeFrame(code EndCode) []byte {
	return frame{kind: typeBye, payload: binary.BigEndian.AppendUint32(nil, uint32(code))}.encode()
}

// end ends the link. With say, the peer is told the code if it reads it soon.
func (l *Link) end(err error, code EndCode, say bool) {
	if l.err != nil {
		return
	}
	l.err = err
	l.cancel()
	for raw := range l.pending {
		_ = raw.Close()
	}
	for kind := range laneCount {
		l.arrived(kind)
		la := l.lanes[kind]
		for s := range la.all {
			s.fail(err)
			s.gone = true
		}
		c := la.conn
		la.conn, la.kept, la.accept = nil, nil, nil
		if c == nil {
			continue
		}
		if !say {
			l.cut(c)
			continue
		}
		c.bye = byeFrame(code)
		c.kick()
		c.stopBy = l.cfg.Clock.AfterFunc(byeWait, func() { _ = c.raw.Close() })
	}
	l.notify()
}

// await calls ready under the mutex, at once and after each change, until it says true. A link that
// ended or a context that is over gives an error.
func (l *Link) await(ctx context.Context, ready func() bool) error {
	for {
		l.mu.Lock()
		err, changed := l.err, l.changed
		ok := err == nil && ready()
		l.mu.Unlock()
		if ok || err != nil {
			return err
		}
		select {
		case <-changed:
		case <-ctx.Done():
			return ctx.Err()
		}
	}
}

// Open opens a stream. It waits while the lane had no connection yet, and while the peer allows no
// further stream. The label tells the peer what the stream is for.
func (l *Link) Open(ctx context.Context, kind Lane, class Class, label string) (*Stream, error) {
	if kind >= laneCount || class >= classCount || len(label) > MaxLabel {
		return nil, errors.New("link: a stream cannot be opened with these values")
	}
	var s *Stream
	err := l.await(ctx, func() bool {
		la := l.lanes[kind]
		if la.opened >= la.credit {
			return false
		}
		la.opened++
		s = newStream(la, class, label, true)
		la.ready(s)
		return true
	})
	return s, err
}

// Accept gives the next stream that the peer opened on a lane.
func (l *Link) Accept(ctx context.Context, kind Lane) (*Stream, error) {
	if kind >= laneCount {
		return nil, errors.New("link: no such lane")
	}
	var s *Stream
	err := l.await(ctx, func() bool {
		la := l.lanes[kind]
		if len(la.accept) == 0 {
			return false
		}
		s = la.accept[0]
		la.accept = la.accept[1:]
		return true
	})
	return s, err
}

// State says which lanes have a connection, and how often one broke since the start.
type State struct {
	Main, Frames bool
	Breaks       uint64
}

// WaitState waits until the state is another than last and gives it. Breaks counts, so a break that was
// mended before the call still shows.
func (l *Link) WaitState(ctx context.Context, last State) (State, error) {
	var now State
	err := l.await(ctx, func() bool {
		now = State{l.lanes[Main].conn != nil, l.lanes[Frames].conn != nil, l.breaks}
		return now != last
	})
	return now, err
}

// Done is closed when the link has ended.
func (l *Link) Done() <-chan struct{} { return l.ctx.Done() }

// Err says why the link ended, or nil.
func (l *Link) Err() error {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.err
}

// Close ends the link and waits until nothing of it runs. What was not delivered is lost: a program that
// needs it delivered first closes its streams and reads them to the end.
func (l *Link) Close() error {
	l.mu.Lock()
	l.end(ErrClosed, EndClosed, true)
	l.mu.Unlock()
	l.wg.Wait()
	return nil
}
