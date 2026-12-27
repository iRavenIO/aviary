package link

import (
	"context"
	"crypto/tls"
	"errors"
	"io"
	"net"
	"runtime"
	"slices"
	"sync"
	"testing"
	"time"
)

// fakeClock moves only when a test says so.
type fakeClock struct {
	mu     sync.Mutex
	now    time.Time
	timers map[*fakeTimer]struct{}
}

type fakeTimer struct {
	at time.Time
	f  func()
}

func newFakeClock() *fakeClock {
	return &fakeClock{now: time.Unix(1_800_000_000, 0), timers: map[*fakeTimer]struct{}{}}
}

func (c *fakeClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

func (c *fakeClock) AfterFunc(d time.Duration, f func()) func() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	timer := &fakeTimer{c.now.Add(d), f}
	c.timers[timer] = struct{}{}
	return func() bool {
		c.mu.Lock()
		defer c.mu.Unlock()
		_, waiting := c.timers[timer]
		delete(c.timers, timer)
		return waiting
	}
}

// Advance runs what falls due, in its order, and waits for each.
func (c *fakeClock) Advance(d time.Duration) {
	c.mu.Lock()
	end := c.now.Add(d)
	for {
		var due *fakeTimer
		for timer := range c.timers {
			if !timer.at.After(end) && (due == nil || timer.at.Before(due.at)) {
				due = timer
			}
		}
		if due == nil {
			break
		}
		delete(c.timers, due)
		if due.at.After(c.now) {
			c.now = due.at
		}
		c.mu.Unlock()
		due.f()
		c.mu.Lock()
	}
	c.now = end
	c.mu.Unlock()
}

type identity struct {
	cert tls.Certificate
	pin  Pin
}

func newTestIdentity(t testing.TB) identity {
	t.Helper()
	cert, pin, err := NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	return identity{cert, pin}
}

// noLeaks fails the test if goroutines are left when it ends. Call it first.
func noLeaks(t *testing.T) {
	t.Helper()
	before := runtime.NumGoroutine()
	t.Cleanup(func() {
		for range 1000 {
			if runtime.NumGoroutine() <= before {
				return
			}
			time.Sleep(10 * time.Millisecond)
		}
		buf := make([]byte, 1<<20)
		t.Errorf("goroutines left behind:\n%s", buf[:runtime.Stack(buf, true)])
	})
}

// ends is a guest and a keeper that reach each other over pipes.
type ends struct {
	guest, keeper *Link
}

// connect starts both ends. shape may change a configuration. through may wrap the guest's side and the
// keeper's side of each connection, n counts them from 1.
func connect(t *testing.T, shape func(*Config), through func(n int, guest, keeper net.Conn) (net.Conn, net.Conn)) ends {
	t.Helper()
	noLeaks(t)
	g, k := newTestIdentity(t), newTestIdentity(t)
	gc, kc := Config{Identity: g.cert, Peer: k.pin}, Config{Identity: k.cert, Peer: g.pin}
	if shape != nil {
		shape(&gc)
		shape(&kc)
	}
	keeper, err := Keeper(kc)
	if err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	count := 0
	guest, err := Guest(gc, func(context.Context) (net.Conn, error) {
		a, b := net.Pipe()
		mu.Lock()
		count++
		n := count
		mu.Unlock()
		if through != nil {
			a, b = through(n, a, b)
		}
		go func() { _ = keeper.Attach(b) }()
		return a, nil
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_ = guest.Close()
		_ = keeper.Close()
	})
	return ends{guest, keeper}
}

func within(t testing.TB) context.Context {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	t.Cleanup(cancel)
	return ctx
}

// stream opens a stream at from and takes it at to.
func stream(t *testing.T, from, to *Link, kind Lane, class Class, label string) (near, far *Stream) {
	t.Helper()
	near, err := from.Open(within(t), kind, class, label)
	if err != nil {
		t.Fatal(err)
	}
	far, err = to.Accept(within(t), kind)
	if err != nil {
		t.Fatal(err)
	}
	if far.Label() != label || far.Class() != class {
		t.Fatalf("got stream %q of class %d", far.Label(), far.Class())
	}
	return near, far
}

// pattern gives bytes whose order can be checked.
func pattern(n int) []byte {
	b := make([]byte, n)
	x := uint32(1)
	for i := range b {
		x = x*1664525 + 1013904223
		b[i] = byte(x >> 24)
	}
	return b
}

// rawPeer speaks to a keeper as a guest with the right key that follows no rule.
type rawPeer struct {
	sec     *tls.Conn
	mu      sync.Mutex
	seen    []frame
	arrived chan struct{}
}

type rawSetup struct {
	keeper *Link
	guest  identity
	clock  *fakeClock
	id     linkID
}

func newRawSetup(t *testing.T, shape func(*Config)) *rawSetup {
	t.Helper()
	noLeaks(t)
	g, k := newTestIdentity(t), newTestIdentity(t)
	clock := newFakeClock()
	cfg := Config{Identity: k.cert, Peer: g.pin, Clock: clock}
	if shape != nil {
		shape(&cfg)
	}
	keeper, err := Keeper(cfg)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		over := make(chan struct{})
		go func() { _ = keeper.Close(); close(over) }()
		for {
			select {
			case <-over:
				return
			case <-time.After(5 * time.Millisecond):
				clock.Advance(time.Second)
			}
		}
	})
	return &rawSetup{keeper: keeper, guest: g, clock: clock, id: linkID{1}}
}

// dial makes a connection and sends first. It gives the peer and what Attach said.
func (r *rawSetup) dial(t *testing.T, first []byte) (*rawPeer, error) {
	t.Helper()
	a, b := net.Pipe()
	t.Cleanup(func() { _ = a.Close() })
	attached := make(chan error, 1)
	go func() { attached <- r.keeper.Attach(b) }()
	cfg := tlsConfig(r.guest.cert, Pin{})
	cfg.VerifyConnection = nil
	p := &rawPeer{sec: tls.Client(a, cfg), arrived: make(chan struct{}, 1)}
	if err := p.sec.Handshake(); err != nil {
		t.Fatal(err)
	}
	go p.collect()
	p.send(first)
	return p, <-attached
}

// until waits until the main lane of the keeper is as the test needs it before it moves the clock.
func (r *rawSetup) until(t *testing.T, ready func(*lane) bool) {
	t.Helper()
	for range 60_000 {
		r.keeper.mu.Lock()
		ok := ready(r.keeper.lanes[Main])
		r.keeper.mu.Unlock()
		if ok {
			return
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatal("the keeper did not get there")
}

func (r *rawSetup) hello(lane Lane, attempt, received uint64) []byte {
	return hello{lane: lane, attempt: attempt, guest: r.id, received: received}.encode()
}

func (p *rawPeer) send(b []byte) { _, _ = p.sec.Write(b) }

func (p *rawPeer) collect() {
	var buf [headerSize + MaxData]byte
	for {
		f, err := readFrame(p.sec, &buf)
		if err != nil {
			close(p.arrived)
			return
		}
		f.payload = slices.Clone(f.payload)
		p.mu.Lock()
		p.seen = append(p.seen, f)
		p.mu.Unlock()
		select {
		case p.arrived <- struct{}{}:
		default:
		}
	}
}

// until waits for a frame that fits.
func (p *rawPeer) until(t *testing.T, fits func(frame) bool) frame {
	t.Helper()
	for open := true; ; {
		p.mu.Lock()
		i := slices.IndexFunc(p.seen, fits)
		var f frame
		if i >= 0 {
			f = p.seen[i]
		}
		p.mu.Unlock()
		if i >= 0 {
			return f
		}
		if !open {
			t.Fatal("the connection ended without the frame that was waited for")
		}
		_, open = <-p.arrived
	}
}

func of(kind frameType) func(frame) bool { return func(f frame) bool { return f.kind == kind } }

func ended(t *testing.T, l *Link) error {
	t.Helper()
	select {
	case <-l.Done():
	case <-within(t).Done():
		t.Fatal("the link did not end")
	}
	return l.Err()
}

func wantFault(t *testing.T, err error) {
	t.Helper()
	var fault *FaultError
	if !errors.As(err, &fault) {
		t.Fatalf("got %v, not a fault", err)
	}
}

func send(t *testing.T, s *Stream, b []byte) {
	t.Helper()
	if _, err := s.Write(b); err != nil {
		t.Fatal(err)
	}
}

func receive(t *testing.T, s *Stream, n int) []byte {
	t.Helper()
	b := make([]byte, n)
	if _, err := io.ReadFull(s, b); err != nil {
		t.Fatal(err)
	}
	return b
}
