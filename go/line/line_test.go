package line

import (
	"bytes"
	"context"
	"crypto/tls"
	"errors"
	"io"
	"net"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/link"
)

func identity(t *testing.T) (tls.Certificate, link.Pin) {
	t.Helper()
	c, p, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	return c, p
}

// relay is what lies between the two ends. It keeps what it sees, and change may do to each piece what it likes.
type relay struct {
	mu     sync.Mutex
	seen   bytes.Buffer
	change func([]byte) []byte
	conns  []net.Conn
	shut   bool
}

func (r *relay) carry(from, to net.Conn) {
	defer func() { _, _ = from.Close(), to.Close() }()
	b := make([]byte, 32<<10)
	for {
		n, err := from.Read(b)
		if n > 0 {
			p := bytes.Clone(b[:n])
			r.mu.Lock()
			r.seen.Write(p)
			if r.change != nil {
				p = r.change(p)
			}
			r.mu.Unlock()
			if _, err := to.Write(p); err != nil {
				return
			}
		}
		if err != nil {
			return
		}
	}
}

// cut breaks every connection, and lets no new one through as long as shut is set.
func (r *relay) cut(shut bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.shut = shut
	for _, c := range r.conns {
		_ = c.Close()
	}
	r.conns = nil
}

// dial gives the way through the relay to a gateway.
func (r *relay) dial(g *Gateway) func(context.Context, string) (net.Conn, error) {
	return func(_ context.Context, id string) (net.Conn, error) {
		r.mu.Lock()
		defer r.mu.Unlock()
		if r.shut {
			return nil, errors.New("no way")
		}
		mac, near := net.Pipe()
		far, end := net.Pipe()
		r.conns = append(r.conns, mac, near, far, end)
		go r.carry(near, far)
		go r.carry(far, near)
		go func() { _ = g.Attach(end, id) }()
		return mac, nil
	}
}

func eventually(t *testing.T, what string, f func() bool) {
	t.Helper()
	for end := time.Now().Add(30 * time.Second); !f(); time.Sleep(5 * time.Millisecond) {
		if time.Now().After(end) {
			t.Fatal("never: " + what)
		}
	}
}

type pair struct {
	g    *Gateway
	m    Mac
	r    *relay
	stop context.CancelFunc
	done chan error
}

// echo answers with what was asked.
func echo(_ context.Context, r *Request) error {
	b, err := io.ReadAll(io.LimitReader(r, 1<<20))
	if err != nil {
		return err
	}
	_, err = r.Write(append([]byte("answer to "), b...))
	return err
}

func newPair(t *testing.T, allowed []Channel, answer map[Channel]func(context.Context, *Request) error) *pair {
	t.Helper()
	macKey, macPin := identity(t)
	gateKey, gatePin := identity(t)
	g, err := NewGateway(gateKey, macPin, allowed, nil)
	if err != nil {
		t.Fatal(err)
	}
	p := &pair{g: g, r: &relay{}, done: make(chan error, 1)}
	p.m = Mac{Own: macKey, Gateway: gatePin, Answer: answer, Dial: p.r.dial(g), Pause: 10 * time.Millisecond}
	p.start(t)
	return p
}

func (p *pair) start(t *testing.T) {
	ctx, stop := context.WithCancel(t.Context())
	p.stop = stop
	go func() { p.done <- p.m.Run(ctx) }()
	t.Cleanup(stop)
}

func ask(g *Gateway, c Channel, text string) (string, error) {
	r, err := g.Ask(context.Background(), c)
	if err != nil {
		return "", err
	}
	defer func() { _ = r.Close() }()
	if _, err := r.Write([]byte(text)); err != nil {
		return "", err
	}
	if err := r.CloseWrite(); err != nil {
		return "", err
	}
	b, err := io.ReadAll(r)
	return string(b), err
}

func TestTheMacAnswers(t *testing.T) {
	t.Parallel()
	p := newPair(t, []Channel{Sign, Model}, map[Channel]func(context.Context, *Request) error{Sign: echo, Model: func(_ context.Context, r *Request) error {
		_, _ = r.Write([]byte("half an ans"))
		return errors.New("the provider went away")
	}})
	eventually(t, "the line stands", p.g.Up)
	if got, err := ask(p.g, Sign, "a-word-nobody-else-reads"); err != nil || got != "answer to a-word-nobody-else-reads" {
		t.Fatal(got, err)
	}
	if _, err := ask(p.g, Files, "x"); !errors.Is(err, ErrNotAllowed) {
		t.Error("a channel that the run has not:", err)
	}
	if got, err := ask(p.g, Model, "x"); !errors.Is(err, ErrFailed) {
		t.Errorf("half an answer went for a whole one: %q %v", got, err)
	}
	p.r.mu.Lock()
	seen := p.r.seen.String()
	p.r.mu.Unlock()
	if len(seen) == 0 || strings.Contains(seen, "a-word-nobody") || strings.Contains(seen, string(Sign)) {
		t.Error("the relay read something")
	}
	p.g.End()
	eventually(t, "the end", func() bool { return !p.g.Up() })
	if _, err := ask(p.g, Sign, "x"); !errors.Is(err, ErrOver) {
		t.Error("an ended line was used:", err)
	}
	time.Sleep(100 * time.Millisecond)
	if p.g.Up() {
		t.Error("an ended line came back")
	}
}

// The Mac decides for itself what it answers, whatever the gateway believes.
func TestTheMacRefusesWhatItDidNotAllow(t *testing.T) {
	t.Parallel()
	var asked atomic.Int32
	p := newPair(t, []Channel{Sign, Files}, map[Channel]func(context.Context, *Request) error{Sign: func(context.Context, *Request) error { asked.Add(1); return nil }})
	eventually(t, "the line stands", p.g.Up)
	if _, err := ask(p.g, Files, "x"); !errors.Is(err, ErrNotAllowed) {
		t.Error(err)
	}
	p.g.mu.Lock()
	l := p.g.cur
	p.g.mu.Unlock()
	for _, lane := range []link.Lane{link.Main, link.Frames} {
		s, err := l.Open(t.Context(), lane, link.Control, "ssh://example.com")
		if err != nil {
			t.Fatal(err)
		}
		if _, err := s.Read(make([]byte, 1)); err == nil {
			t.Error("a channel of its own was taken")
		}
	}
	if asked.Load() != 0 {
		t.Error("the wrong function answered")
	}
}

func TestARelayThatChangesBytes(t *testing.T) {
	t.Parallel()
	for name, change := range map[string]func([]byte) []byte{
		"a bit":  func(p []byte) []byte { p[len(p)-1] ^= 1; return p },
		"twice":  func(p []byte) []byte { return append(p, p...) },
		"lost":   func(p []byte) []byte { return p[:len(p)-1] },
		"a word": func(p []byte) []byte { return append([]byte("GET / HTTP/1.1\r\n\r\n"), p...) },
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			var got atomic.Value
			p := newPair(t, []Channel{Sign}, map[Channel]func(context.Context, *Request) error{Sign: func(_ context.Context, r *Request) error {
				b, err := io.ReadAll(io.LimitReader(r, 1<<20))
				if err == nil {
					got.Store(string(b))
				}
				return err
			}})
			eventually(t, "the line stands", p.g.Up)
			r, err := p.g.Ask(t.Context(), Sign)
			if err != nil {
				t.Fatal(err)
			}
			p.r.mu.Lock()
			p.r.change = change
			p.r.mu.Unlock()
			_, _ = r.Write([]byte("the true bytes"))
			_ = r.CloseWrite()
			eventually(t, "the line breaks", func() bool { return !p.g.Up() })
			p.r.mu.Lock()
			p.r.change = nil
			p.r.mu.Unlock()
			eventually(t, "the line comes back", p.g.Up)
			eventually(t, "the request goes on", func() bool { return got.Load() != nil })
			if got.Load() != "the true bytes" {
				t.Errorf("the Mac got %q", got.Load())
			}
		})
	}
}

// The Mac slept, or Aviary on it began again: a new link with the same keys. What had no answer has failed, and is not asked twice.
func TestTheMacComesBack(t *testing.T) {
	t.Parallel()
	var asked atomic.Int32
	hold := make(chan struct{})
	p := newPair(t, []Channel{Model}, map[Channel]func(context.Context, *Request) error{Model: func(ctx context.Context, r *Request) error {
		if asked.Add(1) == 1 {
			select {
			case <-hold:
			case <-ctx.Done():
			}
			return ctx.Err()
		}
		return echo(ctx, r)
	}})
	defer close(hold)
	eventually(t, "the line stands", p.g.Up)
	said := make(chan error, 1)
	go func() { _, err := ask(p.g, Model, "x"); said <- err }()
	eventually(t, "the request is there", func() bool { return asked.Load() == 1 })
	p.stop()
	<-p.done
	eventually(t, "the line is down", func() bool { return !p.g.Up() })
	if _, err := ask(p.g, Model, "x"); !errors.Is(err, ErrDown) {
		t.Error("a request without the Mac:", err)
	}
	p.start(t)
	eventually(t, "the line stands again", p.g.Up)
	if err := <-said; err == nil {
		t.Error("a request without an answer went well")
	}
	if got, err := ask(p.g, Model, "y"); err != nil || got != "answer to y" || asked.Load() != 2 {
		t.Error(got, err, asked.Load())
	}
}

// A connection that breaks for a moment costs nothing: the same request goes on.
func TestAShortBreak(t *testing.T) {
	t.Parallel()
	var asked atomic.Int32
	p := newPair(t, []Channel{Files}, map[Channel]func(context.Context, *Request) error{Files: func(ctx context.Context, r *Request) error { asked.Add(1); return echo(ctx, r) }})
	eventually(t, "the line stands", p.g.Up)
	r, err := p.g.Ask(t.Context(), Files)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = r.Write([]byte("one "))
	p.r.cut(true)
	eventually(t, "the break", func() bool { return !p.g.Up() })
	_, _ = r.Write([]byte("two"))
	_ = r.CloseWrite()
	p.r.cut(false)
	b, err := io.ReadAll(r)
	if err != nil || string(b) != "answer to one two" || asked.Load() != 1 {
		t.Error(string(b), err, asked.Load())
	}
}

func TestAnotherMac(t *testing.T) {
	t.Parallel()
	p := newPair(t, []Channel{Sign}, map[Channel]func(context.Context, *Request) error{Sign: echo})
	eventually(t, "the line stands", p.g.Up)
	other, _ := identity(t)
	var stood atomic.Bool
	thief := p.m
	thief.Own, thief.Told = other, func(up bool) { stood.Store(stood.Load() || up) }
	ctx, stop := context.WithTimeout(t.Context(), 500*time.Millisecond)
	defer stop()
	_ = thief.Run(ctx)
	if stood.Load() {
		t.Error("another key got the line")
	}
	if got, err := ask(p.g, Sign, "x"); err != nil || got != "answer to x" {
		t.Error("the line of the owner suffered:", got, err)
	}
	// And a gateway with another key gets no Mac.
	_, macPin := identity(t)
	false_, _ := identity(t)
	g, err := NewGateway(false_, macPin, []Channel{Sign}, nil)
	if err != nil {
		t.Fatal(err)
	}
	victim := p.m
	victim.Told, victim.Dial = func(up bool) { stood.Store(stood.Load() || up) }, p.r.dial(g)
	ctx, stop = context.WithTimeout(t.Context(), 300*time.Millisecond)
	defer stop()
	_ = victim.Run(ctx)
	if stood.Load() || g.Up() {
		t.Error("the Mac spoke with another gateway")
	}
}

func TestAFlood(t *testing.T) {
	t.Parallel()
	hold := make(chan struct{})
	var open, most atomic.Int32
	p := newPair(t, []Channel{Sign}, map[Channel]func(context.Context, *Request) error{Sign: func(context.Context, *Request) error {
		most.Store(max(most.Load(), open.Add(1)))
		<-hold
		open.Add(-1)
		return nil
	}})
	eventually(t, "the line stands", p.g.Up)
	for range Limits[Sign].Open {
		if _, err := p.g.Ask(t.Context(), Sign); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := p.g.Ask(t.Context(), Sign); !errors.Is(err, ErrTooMany) {
		t.Error("the gateway has no limit:", err)
	}
	p.g.mu.Lock()
	l := p.g.cur
	p.g.mu.Unlock()
	eventually(t, "all are open", func() bool { return open.Load() == int32(Limits[Sign].Open) }) //nolint:gosec // a small number
	for range 20 {                                                                                // a gateway that holds no limit
		s, err := l.Open(t.Context(), link.Main, link.Control, string(Sign))
		if err != nil {
			t.Fatal(err)
		}
		if _, err := s.Read(make([]byte, 1)); err == nil {
			t.Error("the Mac took one more")
		}
	}
	close(hold)
	if int(most.Load()) != Limits[Sign].Open {
		t.Error(most.Load(), "at one time")
	}
}

func TestTheRate(t *testing.T) {
	t.Parallel()
	g, now := newGauge(), time.Unix(0, 0)
	g.now = func() time.Time { return now }
	for i := range Limits[Sign].Minute {
		if !g.take(Sign) {
			t.Fatal("refused", i)
		}
		g.give(Sign)
	}
	if g.take(Sign) || !g.take(Model) {
		t.Error("the limit of a minute")
	}
	now = now.Add(time.Minute)
	if !g.take(Sign) {
		t.Error("a minute later")
	}
}

func TestTheListOfChannels(t *testing.T) {
	t.Parallel()
	for _, list := range [][]Channel{nil, {"tunnel"}, {Sign, Sign}, {""}} {
		if Check(list) == nil {
			t.Errorf("%q was taken", list)
		}
	}
}
