package line

import (
	"context"
	"crypto/tls"
	"errors"
	"net"
	"slices"
	"sync"

	"github.com/iRavenIO/aviary/go/link"
)

// Gateway is the end in the cluster. It asks.
type Gateway struct {
	own     tls.Certificate
	mac     link.Pin
	allowed []Channel
	gauge   *gauge
	told    func(up bool)

	mu    sync.Mutex
	cur   *link.Link
	id    string // of the link, by the word of the Mac
	up    bool
	ended bool
}

// NewGateway makes the end in the cluster. told is called with each change of whether the line stands, one call at a time.
func NewGateway(own tls.Certificate, mac link.Pin, allowed []Channel, told func(up bool)) (*Gateway, error) {
	if err := Check(allowed); err != nil {
		return nil, err
	}
	// A wrong key shows here and not at the first connection.
	l, err := link.Keeper(config(own, mac))
	if err != nil {
		return nil, err
	}
	_ = l.Close()
	return &Gateway{own: own, mac: mac, allowed: slices.Clone(allowed), gauge: newGauge(), told: told}, nil
}

// Attach takes a connection that came for the link with this id and returns when it is over or refused. The id is no secret and proves
// nothing: it only tells a connection that comes back from a Mac that started again. The key of the Mac decides. A new
// link takes the place of the old one only when that one is broken.
func (g *Gateway) Attach(raw net.Conn, id string) error {
	l, err := g.linkFor(id)
	if err != nil {
		_ = raw.Close()
		return err
	}
	return l.Attach(raw)
}

func (g *Gateway) linkFor(id string) (*link.Link, error) {
	g.mu.Lock()
	defer g.mu.Unlock()
	switch {
	case g.ended:
		return nil, ErrOver
	case g.cur != nil && g.id == id && g.cur.Err() == nil:
		return g.cur, nil
	case g.cur != nil && g.up:
		return nil, errors.New("line: another line of this run stands")
	}
	l, err := link.Keeper(config(g.own, g.mac))
	if err != nil {
		return nil, err
	}
	if g.cur != nil {
		_ = g.cur.Close()
	}
	g.cur, g.id = l, id
	go g.watch(l)
	return l, nil
}

// watch follows one link to its end.
func (g *Gateway) watch(l *link.Link) {
	var s link.State
	for {
		now, err := l.WaitState(context.Background(), s)
		if err != nil {
			g.set(l, false)
			return
		}
		s = now
		g.set(l, now.Main && now.Frames)
	}
}

func (g *Gateway) set(l *link.Link, up bool) {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.cur != l || g.up == up {
		return
	}
	g.up = up
	if g.told != nil {
		g.told(up)
	}
}

// Up says whether the line stands.
func (g *Gateway) Up() bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.up
}

// Ask opens a request on a channel. ErrDown: nothing was asked.
func (g *Gateway) Ask(ctx context.Context, c Channel) (*Request, error) {
	if !slices.Contains(g.allowed, c) {
		return nil, ErrNotAllowed
	}
	g.mu.Lock()
	l, up, ended := g.cur, g.up, g.ended
	g.mu.Unlock()
	switch {
	case ended:
		return nil, ErrOver
	case !up:
		return nil, ErrDown
	case !g.gauge.take(c):
		return nil, ErrTooMany
	}
	class := link.Bulk
	if c == Sign {
		class = link.Interactive
	}
	s, err := l.Open(ctx, link.Main, class, string(c))
	if err != nil {
		g.gauge.give(c)
		if l.Err() != nil {
			return nil, ErrDown
		}
		return nil, err
	}
	return &Request{s: s, over: l.Done(), close: func() { g.gauge.give(c) }}, nil
}

// End ends the line for good.
func (g *Gateway) End() {
	g.mu.Lock()
	l := g.cur
	g.ended = true
	g.mu.Unlock()
	if l != nil {
		_ = l.Close()
	}
}
