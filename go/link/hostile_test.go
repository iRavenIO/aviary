package link

import (
	"context"
	"crypto/tls"
	"encoding/binary"
	"errors"
	"net"
	"slices"
	"testing"
	"time"
)

func numbered(n uint64, kind frameType, stream uint32, payload []byte) []byte {
	return frame{kind: kind, stream: stream, position: n, payload: payload}.encode()
}

func u32(n uint32) []byte { return binary.BigEndian.AppendUint32(nil, n) }

func TestAPeerThatBreaksARuleEndsTheLink(t *testing.T) {
	open := numbered(1, typeOpen, 1, []byte{byte(Bulk)})
	fin := numbered(2, typeFin, 1, nil)
	head := func(kind frameType, zero byte, size uint16, stream uint32, position uint64) []byte {
		b := frame{kind: kind, stream: stream, position: position}.encode()
		b[1] = zero
		binary.BigEndian.PutUint16(b[2:], size)
		return b
	}
	// The window is 1 KiB and the peer may open two streams.
	for name, frames := range map[string][][]byte{
		"unknown type":              {head(99, 0, 0, 0, 0)},
		"type zero":                 {head(0, 0, 0, 0, 0)},
		"reserved byte":             {head(typePing, 1, 0, 0, 0)},
		"frame too long":            {open, head(typeData, 0, MaxData+1, 1, 2)},
		"empty data":                {open, numbered(2, typeData, 1, nil)},
		"data for no stream":        {numbered(1, typeData, 0, []byte("x"))},
		"ping with a stream":        {head(typePing, 0, 0, 1, 0)},
		"bye with a position":       {frame{kind: typeBye, position: 1, payload: u32(0)}.encode()},
		"numbered without a number": {numbered(0, typeOpen, 1, []byte{0})},
		"lost frame":                {numbered(2, typeOpen, 1, []byte{0})},
		"repeated frame":            {open, open},
		"second hello":              {hello{attempt: 9, guest: linkID{1}}.encode()},
		"stream out of turn":        {numbered(1, typeOpen, 3, []byte{0})},
		"stream of the keeper":      {numbered(1, typeOpen, 2, []byte{0})},
		"stream opened twice":       {open, numbered(2, typeOpen, 1, []byte{0})},
		"class":                     {numbered(1, typeOpen, 1, []byte{byte(classCount)})},
		"too many streams": {open, numbered(2, typeOpen, 3, []byte{0}),
			numbered(3, typeOpen, 5, []byte{0})},
		"data for a stream never opened":        {numbered(1, typeData, 1, []byte("x"))},
		"data for a keeper stream never opened": {numbered(1, typeData, 2, []byte("x"))},
		"past the window":                       {open, numbered(2, typeData, 1, make([]byte, 1025))},
		"past the window, in two": {open, numbered(2, typeData, 1, make([]byte, 1024)),
			numbered(3, typeData, 1, []byte("x"))},
		"data after the end":      {open, fin, numbered(3, typeData, 1, []byte("x"))},
		"second end":              {open, fin, numbered(3, typeFin, 1, nil)},
		"window that stands":      {open, numbered(2, typeWindow, 1, number(0))},
		"window that goes back":   {open, numbered(2, typeWindow, 1, number(9)), numbered(3, typeWindow, 1, number(8))},
		"streams that stand":      {numbered(1, typeStreams, 0, number(0))},
		"streams without measure": {numbered(1, typeStreams, 0, number(1<<40))},
		"confirms the future":     {frame{kind: typeAck, position: 1000}.encode()},
		"confirms less": {frame{kind: typeAck, position: 1}.encode(),
			frame{kind: typeAck, position: 0}.encode()},
	} {
		t.Run(name, func(t *testing.T) {
			r := newRawSetup(t, func(c *Config) { c.Window, c.Streams = 1<<10, 2 })
			p, err := r.dial(t, r.hello(Main, 1, 0))
			if err != nil {
				t.Fatal(err)
			}
			p.until(t, of(typeStreams)) // now frame 1 may be confirmed
			for i, b := range frames {
				if i > 0 && frame.numbered(decode(t, frames[0])) && b[0] != byte(typeAck) {
					p.until(t, of(typeAck))
				}
				if i == 1 && frames[0][0] == byte(typeOpen) {
					p.until(t, of(typeWindow)) // so that the window counts, not its absence
				}
				p.send(b)
			}
			wantFault(t, ended(t, r.keeper))
			bye := p.until(t, of(typeBye))
			if code := EndCode(binary.BigEndian.Uint32(bye.payload)); code != EndFault {
				t.Fatalf("the peer was told %d", code)
			}
		})
	}
}

func TestABadFirstFrameIsRefusedAndTheLinkWaitsOn(t *testing.T) {
	r := newRawSetup(t, nil)
	reserved := r.hello(Main, 1, 0)
	reserved[headerSize+1] = 1
	nameless := hello{attempt: 1}.encode()
	for name, first := range map[string][]byte{
		"garbage":            []byte("GET / HTTP/1.1\r\nHost: keeper\r\n\r\n"),
		"another frame":      frame{kind: typePing}.encode(),
		"lane out of range":  r.hello(laneCount, 1, 0),
		"reserved":           reserved,
		"attempt zero":       r.hello(Main, 0, 0),
		"no name":            nameless,
		"frames before main": r.hello(Frames, 1, 0),
	} {
		_, err := r.dial(t, first)
		var fault *FaultError
		if !errors.As(err, &fault) {
			t.Errorf("%s: Attach gave %v", name, err)
		}
	}
	if err := r.keeper.Err(); err != nil {
		t.Fatalf("the link ended: %v", err)
	}
	if _, err := r.dial(t, r.hello(Main, 1, 0)); err != nil {
		t.Fatalf("a good connection was refused: %v", err)
	}
}

func TestOnlyANewerConnectionTakesOver(t *testing.T) {
	r := newRawSetup(t, nil)
	if _, err := r.dial(t, r.hello(Main, 5, 0)); err != nil {
		t.Fatal(err)
	}
	for _, attempt := range []uint64{4, 5} {
		if _, err := r.dial(t, r.hello(Main, attempt, 0)); err == nil {
			t.Fatalf("connection %d took over from connection 5", attempt)
		}
	}
	other := hello{lane: Main, attempt: 6, guest: linkID{2}}
	if p, err := r.dial(t, other.encode()); !errors.Is(err, errRefused) {
		t.Fatalf("another guest: %v", err)
	} else {
		p.until(t, of(typeBye))
	}
	now, err := r.keeper.WaitState(within(t), State{})
	if err != nil || now != (State{Main: true}) {
		t.Fatalf("the connection was disturbed: %+v, %v", now, err)
	}
	if _, err := r.dial(t, r.hello(Main, 6, 0)); err != nil {
		t.Fatal(err)
	}
	if now, err = r.keeper.WaitState(within(t), now); err != nil || now != (State{Main: true, Breaks: 1}) {
		t.Fatalf("%+v, %v", now, err)
	}
}

func TestAPositionThatCannotBeEndsTheLink(t *testing.T) {
	r := newRawSetup(t, nil)
	p, err := r.dial(t, r.hello(Main, 1, 0))
	if err != nil {
		t.Fatal(err)
	}
	p.until(t, of(typeStreams))
	p.send(frame{kind: typeAck, position: 1}.encode())
	r.until(t, func(la *lane) bool { return la.acked == 1 })
	if _, err := r.dial(t, r.hello(Main, 2, 0)); err == nil {
		t.Fatal("the peer may lose what it confirmed")
	}
	wantFault(t, ended(t, r.keeper))
}

func TestQuietAndSlowPeersAreCut(t *testing.T) {
	cut := func(t *testing.T, r *rawSetup) {
		t.Helper()
		state, err := r.keeper.WaitState(within(t), State{Main: true})
		if err != nil || state != (State{Breaks: 1}) {
			t.Fatalf("%+v, %v", state, err)
		}
	}
	// pinging sends signs of life while the time passes.
	pinging := func(r *rawSetup, p *rawPeer, seconds int) {
		for i := range seconds {
			p.send(frame{kind: typePing, position: uint64(i)}.encode())
			// The keeper must have the ping before the time goes on.
			for range 1000 {
				r.keeper.mu.Lock()
				c := r.keeper.lanes[Main].conn
				ok := c == nil || c.heard.Equal(r.clock.Now())
				r.keeper.mu.Unlock()
				if ok {
					break
				}
				time.Sleep(time.Millisecond)
			}
			r.clock.Advance(time.Second)
		}
	}
	t.Run("silent", func(t *testing.T) {
		r := newRawSetup(t, nil)
		p, err := r.dial(t, r.hello(Main, 1, 0))
		if err != nil {
			t.Fatal(err)
		}
		p.until(t, of(typeStreams))
		p.send(frame{kind: typeAck, position: 1}.encode())
		r.until(t, func(la *lane) bool { return la.acked == 1 })
		r.clock.Advance(6 * time.Second)
		p.until(t, of(typePing))
		r.clock.Advance(15 * time.Second)
		cut(t, r)
		r.clock.Advance(time.Minute)
		if err := ended(t, r.keeper); !errors.Is(err, ErrGone) {
			t.Fatalf("the link ended with %v", err)
		}
	})
	t.Run("one byte at a time", func(t *testing.T) {
		r := newRawSetup(t, nil)
		p, err := r.dial(t, r.hello(Main, 1, 0))
		if err != nil {
			t.Fatal(err)
		}
		p.until(t, of(typeStreams))
		p.send(frame{kind: typeAck, position: 1}.encode())
		r.until(t, func(la *lane) bool { return la.acked == 1 })
		for _, b := range numbered(1, typeOpen, 1, []byte("\x00abcdefgh"))[:21] {
			p.send([]byte{b})
			r.clock.Advance(time.Second)
		}
		cut(t, r)
	})
	t.Run("confirms nothing", func(t *testing.T) {
		r := newRawSetup(t, nil)
		p, err := r.dial(t, r.hello(Main, 1, 0))
		if err != nil {
			t.Fatal(err)
		}
		p.until(t, of(typeStreams))
		pinging(r, p, 21)
		cut(t, r)
	})
	t.Run("reads nothing", func(t *testing.T) {
		r := newRawSetup(t, nil)
		a, b := net.Pipe()
		defer func() { _ = a.Close() }()
		attached := make(chan error, 1)
		go func() { attached <- r.keeper.Attach(b) }()
		cfg := tlsConfig(r.guest.cert, Pin{})
		cfg.VerifyConnection = nil
		p := &rawPeer{sec: tls.Client(a, cfg)}
		if err := p.sec.Handshake(); err != nil {
			t.Fatal(err)
		}
		p.send(r.hello(Main, 1, 0))
		if err := <-attached; err != nil {
			t.Fatal(err)
		}
		r.until(t, func(la *lane) bool { return !la.conn.writing.IsZero() })
		pinging(r, p, 21)
		cut(t, r)
	})
}

func TestAHandshakeHasADeadlineAndANumber(t *testing.T) {
	r := newRawSetup(t, nil)
	results := make(chan error, maxHandshakes)
	for range maxHandshakes {
		a, b := net.Pipe()
		defer func() { _ = a.Close() }()
		go func() { results <- r.keeper.Attach(b) }()
	}
	for { // until all are inside
		r.keeper.mu.Lock()
		n := len(r.keeper.pending)
		r.keeper.mu.Unlock()
		if n == maxHandshakes {
			break
		}
		time.Sleep(time.Millisecond)
	}
	_, b := net.Pipe()
	if err := r.keeper.Attach(b); !errors.Is(err, ErrBusy) {
		t.Fatalf("one more: %v", err)
	}
	r.clock.Advance(10 * time.Second)
	for range maxHandshakes {
		if err := <-results; err == nil {
			t.Fatal("a silent stranger was attached")
		}
	}
	if _, err := r.dial(t, r.hello(Main, 1, 0)); err != nil {
		t.Fatalf("the guest was refused afterwards: %v", err)
	}
}

func TestAStrangerIsRefusedAndDisturbsNothing(t *testing.T) {
	r := newRawSetup(t, nil)
	if _, err := r.dial(t, r.hello(Main, 1, 0)); err != nil {
		t.Fatal(err)
	}
	other := newTestIdentity(t)
	for name, shape := range map[string]func(*tls.Config){
		"another key":    func(c *tls.Config) { c.Certificates = []tls.Certificate{other.cert} },
		"no certificate": func(c *tls.Config) { c.Certificates = nil },
		"the certificate of the guest without its key": func(c *tls.Config) {
			c.Certificates[0].PrivateKey = other.cert.PrivateKey
		},
		"a second certificate": func(c *tls.Config) {
			c.Certificates[0].Certificate = [][]byte{r.guest.cert.Certificate[0], other.cert.Certificate[0]}
		},
		"TLS 1.2":           func(c *tls.Config) { c.MinVersion, c.MaxVersion = tls.VersionTLS12, tls.VersionTLS12 },
		"a classical group": func(c *tls.Config) { c.CurvePreferences = []tls.CurveID{tls.CurveP384} },
		"a weaker hybrid":   func(c *tls.Config) { c.CurvePreferences = []tls.CurveID{tls.X25519MLKEM768} },
		"another protocol":  func(c *tls.Config) { c.NextProtos = []string{"h2"} },
		"no protocol":       func(c *tls.Config) { c.NextProtos = nil },
	} {
		a, b := net.Pipe()
		attached := make(chan error, 1)
		go func() { attached <- r.keeper.Attach(b) }()
		cfg := tlsConfig(r.guest.cert, Pin{})
		cfg.Certificates = slices.Clone(cfg.Certificates)
		cfg.VerifyConnection = nil
		shape(cfg)
		sec := tls.Client(a, cfg)
		go func() {
			if sec.Handshake() == nil {
				// A pipe holds nothing, so the refusal needs a reader while the hello is written.
				go func() { _, _ = sec.Write(r.hello(Main, 2, 0)) }()
				_, _ = sec.Read(make([]byte, 1))
			}
			_ = a.Close()
		}()
		if err := <-attached; err == nil {
			t.Errorf("%s: attached", name)
		} else if name == "another key" && !errors.Is(err, ErrPeerKey) {
			t.Errorf("%s: %v", name, err)
		}
	}
	now, err := r.keeper.WaitState(within(t), State{})
	if err != nil || now != (State{Main: true}) {
		t.Fatalf("the link was disturbed: %+v, %v", now, err)
	}
}

func TestAGuestKnowsItsKeeper(t *testing.T) {
	noLeaks(t)
	g, k, impostor := newTestIdentity(t), newTestIdentity(t), newTestIdentity(t)
	clock := newFakeClock()
	guest, err := Guest(Config{Identity: g.cert, Peer: k.pin, Clock: clock},
		func(context.Context) (net.Conn, error) {
			a, b := net.Pipe()
			go func() {
				sec := tls.Server(b, tlsConfig(impostor.cert, g.pin))
				if sec.Handshake() == nil {
					_, _ = sec.Read(make([]byte, 1))
				}
				_ = b.Close()
			}()
			return a, nil
		})
	if err != nil {
		t.Fatal(err)
	}
	for { // until it has met the impostor
		guest.mu.Lock()
		met := guest.lastErr != nil
		guest.mu.Unlock()
		if met {
			break
		}
		// Over a pipe, the refusal and the impostor's last write can wait for each other. The deadline
		// of the handshake ends that.
		clock.Advance(time.Second)
		time.Sleep(20 * time.Millisecond)
	}
	guest.mu.Lock()
	err, sessions := guest.lastErr, guest.peer
	guest.mu.Unlock()
	if !errors.Is(err, ErrPeerKey) || sessions != (linkID{}) {
		t.Fatalf("the impostor was refused with %v", err)
	}
	clock.Advance(5 * time.Minute)
	if err := ended(t, guest); !errors.Is(err, ErrGone) {
		t.Fatalf("the guest ended with %v", err)
	}
	_ = guest.Close()
}
