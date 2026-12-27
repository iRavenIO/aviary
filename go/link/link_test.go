package link

import (
	"bytes"
	"context"
	"crypto/sha256"
	"errors"
	"io"
	"net"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// hastyClock is the system's clock with short pauses, so that a guest dials again soon.
type hastyClock struct{ systemClock }

func (hastyClock) AfterFunc(d time.Duration, f func()) func() bool {
	if d <= redialMax {
		d /= 50
	}
	return time.AfterFunc(d, f).Stop
}

func hasty(c *Config) { c.Clock, c.Silence = hastyClock{}, 2*time.Minute }

func TestBothEndsOpenOnBothLanes(t *testing.T) {
	e := connect(t, nil, nil)
	for _, kind := range []Lane{Main, Frames} {
		for _, way := range [][2]*Link{{e.guest, e.keeper}, {e.keeper, e.guest}} {
			near, far := stream(t, way[0], way[1], kind, Interactive, "terminal/1")
			data := pattern(1 << 20)
			go func() {
				_, _ = io.Copy(far, far) // echo until the end
				_ = far.Close()
			}()
			go func() {
				_, _ = near.Write(data)
				_ = near.CloseWrite()
			}()
			got, err := io.ReadAll(near)
			if err != nil || !bytes.Equal(got, data) {
				t.Fatalf("got %d bytes, %v", len(got), err)
			}
			if _, err := near.Write([]byte("x")); !errors.Is(err, ErrClosed) {
				t.Fatalf("write after the end: %v", err)
			}
		}
	}
}

// gate lets a number of writes through once it is shut.
type gate struct {
	net.Conn
	shut   *atomic.Bool
	tokens chan struct{}
	stuck  *atomic.Int32
	over   chan struct{}
	once   *sync.Once
}

func (g gate) Write(b []byte) (int, error) {
	if g.shut.Load() {
		g.stuck.Add(1)
		select {
		case <-g.tokens:
		case <-g.over:
			return 0, net.ErrClosed
		}
	}
	return g.Conn.Write(b)
}

func (g gate) Close() error {
	g.once.Do(func() { close(g.over) })
	return g.Conn.Close()
}

// With twenty transfers waiting, a Stop needs no more than the write that is under way and its own. The
// test counts writes, not time.
func TestStopPassesFullTransfers(t *testing.T) {
	var shut atomic.Bool
	var stuck atomic.Int32
	tokens := make(chan struct{}, 8)
	clock := newFakeClock() // no sign of life takes a token
	e := connect(t, func(c *Config) { c.Clock = clock }, func(_ int, a, b net.Conn) (net.Conn, net.Conn) {
		return gate{a, &shut, tokens, &stuck, make(chan struct{}), &sync.Once{}}, b
	})
	defer close(tokens)                               // everything may go again
	stream(t, e.guest, e.keeper, Frames, Bulk, "net") // its handshake must not take a token
	stop, far := stream(t, e.guest, e.keeper, Main, Control, "control")
	for range 20 {
		bulk, bulkFar := stream(t, e.guest, e.keeper, Main, Bulk, "bulk")
		go func() { _, _ = io.Copy(bulk, endless{}) }()
		go func() { _, _ = io.Copy(io.Discard, bulkFar) }()
	}
	shut.Store(true)
	for stuck.Load() == 0 {
		time.Sleep(time.Millisecond)
	}
	for { // until every transfer has bytes waiting
		e.guest.mu.Lock()
		waiting := len(e.guest.lanes[Main].queues[Bulk])
		e.guest.mu.Unlock()
		if waiting >= 19 {
			break
		}
		time.Sleep(time.Millisecond)
	}
	send(t, stop, []byte("stop"))
	// One write under way, one confirmation and one window that may be due, the Stop.
	for range 4 {
		tokens <- struct{}{}
	}
	arrived := make(chan struct{})
	go func() {
		defer close(arrived)
		_, _ = io.ReadFull(far, make([]byte, 4))
	}()
	select {
	case <-arrived:
	case <-time.After(20 * time.Second):
		t.Fatal("the Stop still waits behind the transfers")
	}
}

type endless struct{}

func (endless) Read(p []byte) (int, error) { return len(p), nil }

// A transfer over TCP whose reader has stopped half way holds up neither a Stop nor the other lane.
func TestLargeTransferBesideAStop(t *testing.T) {
	noLeaks(t)
	g, k := newTestIdentity(t), newTestIdentity(t)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	keeper, err := Keeper(Config{Identity: k.cert, Peer: g.pin})
	if err != nil {
		t.Fatal(err)
	}
	served := make(chan error, 1)
	go func() { served <- keeper.Serve(ln) }()
	guest, err := Guest(Config{Identity: g.cert, Peer: k.pin}, func(ctx context.Context) (net.Conn, error) {
		return new(net.Dialer).DialContext(ctx, "tcp", ln.Addr().String())
	})
	if err != nil {
		t.Fatal(err)
	}
	stop, stopFar := stream(t, keeper, guest, Main, Control, "control")
	bulk, bulkFar := stream(t, keeper, guest, Main, Bulk, "files")
	frames, framesFar := stream(t, keeper, guest, Frames, Bulk, "net")

	const size = 64 << 20
	block := pattern(1 << 20)
	want := sha256.New()
	for range size / len(block) {
		want.Write(block)
	}
	sent := make(chan struct{})
	go func() {
		defer close(sent)
		for range size / len(block) {
			_, _ = bulk.Write(block)
		}
		_ = bulk.Close()
	}()
	got := sha256.New()
	if _, err := io.CopyN(got, bulkFar, size/2); err != nil {
		t.Fatal(err)
	}
	send(t, stop, []byte("stop"))
	receive(t, stopFar, 4)
	send(t, frames, []byte("frame"))
	receive(t, framesFar, 5)
	select {
	case <-sent:
		t.Fatal("the transfer was over before the Stop")
	default:
	}
	if _, err := io.Copy(got, bulkFar); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got.Sum(nil), want.Sum(nil)) {
		t.Fatal("the bytes changed")
	}
	_ = bulkFar.Close()
	_ = guest.Close()
	var why *EndedError
	if err := <-served; !errors.As(err, &why) || why.Code != EndClosed {
		t.Fatalf("Serve gave %v", err)
	}
	_ = keeper.Close()
}

// breaking closes a connection inside its write number left, after half of the bytes.
type breaking struct {
	net.Conn
	left *atomic.Int32
}

func (b breaking) Write(p []byte) (int, error) {
	if b.left.Add(-1) == 0 {
		n, _ := b.Conn.Write(p[:len(p)/2])
		_ = b.Close()
		return n, net.ErrClosed
	}
	return b.Conn.Write(p)
}

func TestACutAtAnyFrameLosesNothing(t *testing.T) {
	e := connect(t, func(c *Config) { hasty(c); c.Window, c.InFlight = 32<<10, 32<<10 },
		func(n int, a, b net.Conn) (net.Conn, net.Conn) {
			// From inside the handshake on, one frame later each time, at the one end or the other.
			left := &atomic.Int32{}
			left.Store(int32(n/2 + 1))
			if n%2 == 0 {
				return breaking{a, left}, b
			}
			return a, breaking{b, left}
		})
	data := pattern(6 << 20)
	var all sync.WaitGroup
	for _, way := range [][2]*Link{{e.guest, e.keeper}, {e.keeper, e.guest}} {
		near, far := stream(t, way[0], way[1], Main, Bulk, "files")
		all.Go(func() {
			_, _ = near.Write(data)
			_ = near.Close()
		})
		all.Go(func() {
			got, err := io.ReadAll(far)
			if err != nil || !bytes.Equal(got, data) {
				t.Errorf("got %d of %d bytes, %v", len(got), len(data), err)
			}
			_ = far.Close()
		})
	}
	all.Wait()
	state, err := e.guest.WaitState(within(t), State{})
	if err != nil || state.Breaks < 10 {
		t.Fatalf("only %d breaks, %v", state.Breaks, err)
	}
}

func TestABreakEndsTheStreamsOfFramesOnly(t *testing.T) {
	var mu sync.Mutex
	var conns []net.Conn
	e := connect(t, hasty, func(_ int, a, b net.Conn) (net.Conn, net.Conn) {
		mu.Lock()
		conns = append(conns, a)
		mu.Unlock()
		return a, b
	})
	network, networkFar := stream(t, e.guest, e.keeper, Frames, Bulk, "net")
	control, controlFar := stream(t, e.guest, e.keeper, Main, Control, "control")
	before, err := e.guest.WaitState(within(t), State{})
	if err != nil || before != (State{Main: true, Frames: true}) {
		t.Fatalf("%+v, %v", before, err)
	}
	mu.Lock()
	for _, c := range conns {
		_ = c.Close()
	}
	mu.Unlock()
	for _, s := range []*Stream{network, networkFar} {
		if _, err := s.Read(make([]byte, 1)); !errors.Is(err, ErrCut) {
			t.Fatalf("read gave %v", err)
		}
		if _, err := s.Write([]byte("x")); !errors.Is(err, ErrCut) {
			t.Fatalf("write gave %v", err)
		}
	}
	send(t, control, []byte("still here"))
	receive(t, controlFar, 10)
	again, againFar := stream(t, e.guest, e.keeper, Frames, Bulk, "net")
	send(t, again, []byte("x"))
	receive(t, againFar, 1)
	if after, err := e.guest.WaitState(within(t), before); err != nil || after.Breaks != 2 {
		t.Fatalf("%+v, %v", after, err)
	}
}

func TestResetReachesThePeer(t *testing.T) {
	e := connect(t, nil, nil)
	near, far := stream(t, e.guest, e.keeper, Main, Bulk, "x")
	near.Reset(7)
	var reset *ResetError
	if _, err := far.Read(make([]byte, 1)); !errors.As(err, &reset) || reset.Code != 7 {
		t.Fatalf("read gave %v", err)
	}
	if _, err := far.Write([]byte("x")); !errors.As(err, &reset) {
		t.Fatalf("write gave %v", err)
	}
	if _, err := near.Read(make([]byte, 1)); !errors.Is(err, ErrClosed) {
		t.Fatalf("own read gave %v", err)
	}
}

func TestCloseTellsThePeerAndLeavesWhatArrived(t *testing.T) {
	e := connect(t, nil, nil)
	near, far := stream(t, e.keeper, e.guest, Main, Control, "x")
	send(t, near, []byte("last"))
	for { // until it has arrived
		e.guest.mu.Lock()
		n := len(far.in)
		e.guest.mu.Unlock()
		if n == 4 {
			break
		}
		time.Sleep(time.Millisecond)
	}
	_ = e.keeper.Close()
	var why *EndedError
	if err := ended(t, e.guest); !errors.As(err, &why) || why.Code != EndClosed {
		t.Fatalf("the guest ended with %v", err)
	}
	if string(receive(t, far, 4)) != "last" {
		t.Fatal("what arrived is gone")
	}
	if _, err := far.Read(make([]byte, 1)); !errors.As(err, &why) {
		t.Fatalf("read gave %v", err)
	}
	if _, err := e.guest.Open(within(t), Main, Bulk, ""); !errors.As(err, &why) {
		t.Fatalf("open gave %v", err)
	}
}

func TestBothEndsCloseAtOnce(t *testing.T) {
	clock := newFakeClock() // byeWait never passes
	e := connect(t, func(c *Config) { c.Clock = clock }, nil)
	stream(t, e.guest, e.keeper, Main, Bulk, "x")
	stream(t, e.guest, e.keeper, Frames, Bulk, "x")
	e.guest.mu.Lock()
	e.keeper.mu.Lock()
	e.guest.end(ErrClosed, EndClosed, true)
	e.keeper.end(ErrClosed, EndClosed, true)
	e.guest.mu.Unlock()
	e.keeper.mu.Unlock()
	_ = e.guest.Close()
	_ = e.keeper.Close()
}

func TestANewKeeperEndsTheLinkOfTheOld(t *testing.T) {
	noLeaks(t)
	g, k := newTestIdentity(t), newTestIdentity(t)
	cfg := Config{Identity: k.cert, Peer: g.pin}
	first, err := Keeper(cfg)
	if err != nil {
		t.Fatal(err)
	}
	second, err := Keeper(cfg)
	if err != nil {
		t.Fatal(err)
	}
	var keeper atomic.Pointer[Link]
	keeper.Store(first)
	var conns sync.Map
	guest, err := Guest(Config{Identity: g.cert, Peer: k.pin}, func(context.Context) (net.Conn, error) {
		a, b := net.Pipe()
		conns.Store(a, nil)
		go func() { _ = keeper.Load().Attach(b) }()
		return a, nil
	})
	if err != nil {
		t.Fatal(err)
	}
	stream(t, guest, first, Main, Control, "control")
	keeper.Store(second)
	conns.Range(func(c, _ any) bool { _ = c.(net.Conn).Close(); return true })
	var why *EndedError
	if err := ended(t, guest); !errors.As(err, &why) || why.Code != EndUnknown {
		t.Fatalf("the guest ended with %v", err)
	}
	if second.Err() != nil {
		t.Fatal("the new keeper ended too")
	}
	for _, l := range []*Link{guest, first, second} {
		_ = l.Close()
	}
}

func TestAGuestWithoutAKeeperGivesUp(t *testing.T) {
	noLeaks(t)
	g, k := newTestIdentity(t), newTestIdentity(t)
	clock := newFakeClock()
	refused := errors.New("refused")
	var dials atomic.Int32
	guest, err := Guest(Config{Identity: g.cert, Peer: k.pin, Clock: clock},
		func(context.Context) (net.Conn, error) { dials.Add(1); return nil, refused })
	if err != nil {
		t.Fatal(err)
	}
	for passed := time.Duration(0); guest.Err() == nil; passed += time.Second {
		if passed > 6*time.Minute {
			t.Fatal("the guest still waits after its time")
		}
		clock.Advance(time.Second)
		time.Sleep(100 * time.Microsecond)
	}
	if err := guest.Err(); !errors.Is(err, ErrGone) || !errors.Is(err, refused) {
		t.Fatalf("the guest ended with %v", err)
	}
	_ = guest.Close()
}

func TestConfigurationIsChecked(t *testing.T) {
	a, b := newTestIdentity(t), newTestIdentity(t)
	good := Config{Identity: a.cert, Peer: b.pin}
	for name, spoil := range map[string]func(*Config){
		"no identity":       func(c *Config) { c.Identity = Config{}.Identity },
		"no pin":            func(c *Config) { c.Peer = Pin{} },
		"own pin":           func(c *Config) { c.Peer = a.pin },
		"window":            func(c *Config) { c.Window = 1 << 30 },
		"negative window":   func(c *Config) { c.Window = -1 },
		"streams":           func(c *Config) { c.Streams = 1 << 20 },
		"in flight":         func(c *Config) { c.InFlight = 1 },
		"negative deadline": func(c *Config) { c.Silence = -1 },
	} {
		cfg := good
		spoil(&cfg)
		if _, err := Keeper(cfg); err == nil {
			t.Errorf("%s: no error", name)
		}
	}
}
