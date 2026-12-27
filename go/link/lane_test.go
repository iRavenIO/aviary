package link

import (
	"bytes"
	"math/rand/v2"
	"testing"
	"time"
)

// bareLanes gives two lanes that face each other, with no connection and no goroutine. A test moves each
// frame by hand, so nothing depends on time.
func bareLanes(t *testing.T, cfg Config) (guest, keeper *lane) {
	t.Helper()
	g, k := newTestIdentity(t), newTestIdentity(t)
	cfg.Clock = newFakeClock()
	make := func(own identity, peer Pin, isGuest bool) *lane {
		cfg := cfg
		cfg.Identity, cfg.Peer = own.cert, peer
		l, err := newLink(cfg, isGuest)
		if err != nil {
			t.Fatal(err)
		}
		return l.lanes[Main]
	}
	guest, keeper = make(g, k.pin, true), make(k, g.pin, false)
	move(t, guest, keeper)
	move(t, keeper, guest)
	return guest, keeper
}

func decode(t *testing.T, b []byte) frame {
	t.Helper()
	var buf [headerSize + MaxData]byte
	f, err := readFrame(bytes.NewReader(b), &buf)
	if err != nil {
		t.Fatal(err)
	}
	return f
}

// step moves one frame without confirming it.
func step(t *testing.T, from, to *lane) (frame, bool) {
	t.Helper()
	b := from.next(time.Time{})
	if b == nil {
		return frame{}, false
	}
	f := decode(t, b)
	if err := to.take(f); err != nil {
		t.Fatal(err)
	}
	return f, true
}

// move moves and confirms all that from can send, and gives the count.
func move(t *testing.T, from, to *lane) (count int) {
	t.Helper()
	for {
		if _, ok := step(t, from, to); !ok {
			return count
		}
		count++
		if err := from.confirm(to.got, from.written); err != nil {
			t.Fatal(err)
		}
	}
}

func bareStream(t *testing.T, from, to *lane, class Class) (near, far *Stream) {
	t.Helper()
	near, err := from.link.Open(within(t), Main, class, "s")
	if err != nil {
		t.Fatal(err)
	}
	move(t, from, to)
	move(t, to, from)
	far, err = to.link.Accept(within(t), Main)
	if err != nil {
		t.Fatal(err)
	}
	return near, far
}

func TestControlGoesBeforeAllThatWaits(t *testing.T) {
	guest, keeper := bareLanes(t, Config{})
	stop, _ := bareStream(t, guest, keeper, Control)
	for range 40 {
		bulk, _ := bareStream(t, guest, keeper, Bulk)
		send(t, bulk, make([]byte, 256<<10))
	}
	for range 5 {
		step(t, guest, keeper)
	}
	send(t, stop, []byte("stop"))
	f, _ := step(t, guest, keeper)
	if f.kind != typeData || f.stream != stop.id {
		t.Fatalf("frame of type %d of stream %d went before the control stream %d", f.kind, f.stream, stop.id)
	}
}

func TestControlHasRoomWhenTheLaneIsFull(t *testing.T) {
	const inFlight = 64 << 10
	guest, keeper := bareLanes(t, Config{InFlight: inFlight})
	stop, _ := bareStream(t, guest, keeper, Control)
	bulk, _ := bareStream(t, guest, keeper, Bulk)
	send(t, bulk, make([]byte, 256<<10))
	for {
		if _, ok := step(t, guest, keeper); !ok {
			break
		}
	}
	// What is on its way is all that a Stop can wait behind.
	if most := inFlight + headerSize + MaxData + keptCost; guest.keptBytes > most {
		t.Fatalf("%d bytes are on their way, more than %d", guest.keptBytes, most)
	}
	send(t, stop, []byte("stop"))
	if f, ok := step(t, guest, keeper); !ok || f.stream != stop.id {
		t.Fatal("the control stream must wait for a confirmation")
	}
}

func TestAPeerThatConfirmsNothingGetsLittle(t *testing.T) {
	guest, keeper := bareLanes(t, Config{InFlight: 64 << 10})
	stop, _ := bareStream(t, guest, keeper, Control)
	for range 10000 {
		if len(stop.out) < 1000 {
			send(t, stop, []byte("x"))
		}
		step(t, guest, keeper)
	}
	if most := 64<<10 + reserve + headerSize + MaxData + keptCost; guest.keptBytes > most {
		t.Fatalf("%d bytes are kept, more than %d", guest.keptBytes, most)
	}
}

func TestInteractiveGoesFirstAndLeavesBulkAShare(t *testing.T) {
	guest, keeper := bareLanes(t, Config{InFlight: 16 << 20})
	bulk, _ := bareStream(t, guest, keeper, Bulk)
	terminal, _ := bareStream(t, guest, keeper, Interactive)
	guest.run = 0
	send(t, bulk, make([]byte, 256<<10))
	var order []uint32
	for range 18 {
		send(t, terminal, []byte("x"))
		f, _ := step(t, guest, keeper)
		order = append(order, f.stream)
	}
	for i, id := range order {
		want := terminal.id
		if i%9 == 8 {
			want = bulk.id
		}
		if id != want {
			t.Fatalf("the order is %v", order)
		}
	}
}

func TestAStreamThatNobodyReadsStopsAtItsWindow(t *testing.T) {
	const window = 8 << 10
	guest, keeper := bareLanes(t, Config{Window: window})
	near, far := bareStream(t, guest, keeper, Bulk)
	other, otherFar := bareStream(t, guest, keeper, Bulk)
	data := pattern(2 * window)
	send(t, near, data[:window])
	move(t, guest, keeper)
	send(t, near, data[window:])
	if move(t, guest, keeper) != 0 || len(far.in) != window {
		t.Fatalf("the peer holds %d bytes of a window of %d", len(far.in), window)
	}
	send(t, other, []byte("on"))
	move(t, guest, keeper)
	if string(receive(t, otherFar, 2)) != "on" {
		t.Fatal("another stream was held up")
	}
	got := receive(t, far, window)
	move(t, keeper, guest)
	move(t, guest, keeper)
	if got = append(got, receive(t, far, window)...); !bytes.Equal(got, data) {
		t.Fatal("the bytes changed")
	}
}

func TestStreamsMakeRoomOnlyWhenBothEndsAreDone(t *testing.T) {
	guest, keeper := bareLanes(t, Config{Streams: 1})
	near, far := bareStream(t, guest, keeper, Bulk)
	free := func() bool { move(t, keeper, guest); return guest.opened < guest.credit }
	send(t, near, []byte("last words"))
	_ = near.Close()
	move(t, guest, keeper)
	_ = far.CloseWrite()
	if free() {
		t.Fatal("a stream with unread bytes made room")
	}
	receive(t, far, 10)
	if !free() {
		t.Fatal("a finished stream made no room")
	}
	if len(guest.all)+len(guest.streams)+len(keeper.all)+len(keeper.streams) != 0 {
		t.Fatal("a finished stream is still kept")
	}
}

// A peer that opens and resets without end must not fill the queues of this end.
func TestOpenAndResetWithoutEndLeavesNothing(t *testing.T) {
	guest, keeper := bareLanes(t, Config{Streams: 4})
	for range 5000 {
		s, err := guest.link.Open(within(t), Main, Bulk, "")
		if err != nil {
			t.Fatal(err)
		}
		step(t, guest, keeper)
		s.Reset(1)
		move(t, guest, keeper)
		move(t, keeper, guest)
	}
	if n := len(keeper.accept) + len(keeper.all) + len(keeper.streams) + len(keeper.smalls) + len(keeper.kept); n != 0 {
		t.Fatalf("%d things are left", n)
	}
}

// Whatever breaks, and wherever: each stream gives the same bytes once, in order.
func TestStreamsSurviveBreaksAtRandomFrames(t *testing.T) {
	for seed := range uint64(60) {
		rnd := rand.New(rand.NewPCG(seed, 1))
		guest, keeper := bareLanes(t, Config{Window: 2 << 10, InFlight: 16 << 10, Streams: 8})
		data := pattern(30_000)
		type pair struct {
			near, far *Stream
			put       int
			got       []byte
		}
		pairs := make([]*pair, 6)
		for i := range pairs {
			from, to := guest, keeper
			if i%2 == 1 {
				from, to = keeper, guest
			}
			p := &pair{}
			p.near, p.far = bareStream(t, from, to, Class(i%int(classCount)))
			pairs[i] = p
		}
		// Frames given to the present connection and not yet arrived, each way.
		var flying [2][][]byte
		lanes := [2]*lane{guest, keeper}
		for done := 0; done < len(pairs); {
			switch way := rnd.IntN(2); rnd.IntN(12) {
			default:
				if b := lanes[way].next(time.Time{}); b != nil {
					flying[way] = append(flying[way], b)
				}
			case 1, 2, 3, 4:
				if len(flying[way]) > 0 {
					if err := lanes[1-way].take(decode(t, flying[way][0])); err != nil {
						t.Fatalf("seed %d: %v", seed, err)
					}
					flying[way] = flying[way][1:]
				}
			case 5, 6:
				if err := lanes[way].confirm(lanes[1-way].got, lanes[way].written); err != nil {
					t.Fatalf("seed %d: %v", seed, err)
				}
			case 7: // the connection breaks: what flew is lost, and both say what they have
				if rnd.IntN(4) != 0 {
					break
				}
				flying = [2][][]byte{}
				for i, la := range lanes {
					if err := la.confirm(lanes[1-i].got, len(la.kept)); err != nil {
						t.Fatalf("seed %d: %v", seed, err)
					}
					la.written = 0
				}
			case 8, 9:
				p := pairs[rnd.IntN(len(pairs))]
				n := min(rnd.IntN(3000), len(data)-p.put, 2<<10-len(p.near.out))
				if n > 0 {
					send(t, p.near, data[p.put:p.put+n])
					if p.put += n; p.put == len(data) {
						_ = p.near.CloseWrite()
					}
				}
			case 10, 11:
				p := pairs[rnd.IntN(len(pairs))]
				if len(p.far.in) > 0 {
					p.got = append(p.got, receive(t, p.far, 1+rnd.IntN(len(p.far.in)))...)
				}
			}
			done = 0
			for _, p := range pairs {
				if p.far.finGot && len(p.far.in) == 0 {
					done++
				}
			}
		}
		for i, p := range pairs {
			if !bytes.Equal(p.got, data) {
				t.Fatalf("seed %d: stream %d gave %d bytes, not the ones sent", seed, i, len(p.got))
			}
		}
	}
}
