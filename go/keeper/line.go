package keeper

import (
	"context"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/run"
)

// The Mac line (docs/adr/0025): the keeper carries bytes between the Mac of whoever made the run and av-line. It can read none
// of them. It tells av-line whose key to take, and the client whose key av-line has, in a statement that the core signed.

const (
	lineProtocol = "aviary.line.v1alpha1"
	// mostLineConns are the connections of one run at one time: two lanes, and two that replace them.
	mostLineConns = 4
	// lineRecordEvery is the shortest time between two records about the line, so that a relay that cuts it again and again
	// does not fill the log.
	lineRecordEvery = 5 * time.Second
)

var lineLink = regexp.MustCompile(`^[A-Z2-7]{26}$`)

type macLine struct {
	asked *run.LineRequest // nil: the run has no line
	keys  chan pod.LineKey
	up    atomic.Bool
	every time.Duration
	// How long the line may be broken before the program stands still, and the time between two looks.
	patience, look time.Duration
	signing        *signing

	mu     sync.Mutex
	conns  int
	public []byte // the key of av-line, for the one who holds talk of the gateway
}

func newMacLine(asked *run.LineRequest) *macLine {
	return &macLine{asked: asked, keys: make(chan pod.LineKey), every: lineRecordEvery, patience: standbyAfter, look: standbyLook, signing: newSigning()}
}

// lineKey gives the public key of av-line. It is made at the first call.
func (g *gateway) lineKey(ctx context.Context) ([]byte, error) {
	if err := g.hold(ctx); err != nil {
		return nil, err
	}
	defer g.release()
	if g.line.public == nil {
		pin, err := hex.DecodeString(strings.TrimPrefix(g.line.asked.Pin, "sha384:"))
		if err != nil {
			return nil, err
		}
		got, err := ask(ctx, g, "line", func(c *pod.Conns) net.Conn { return c.Line.Control },
			pod.LineConfig{Pin: base64.StdEncoding.EncodeToString(pin), Channels: g.line.asked.Channels}, g.line.keys)
		if err != nil {
			return nil, err
		}
		if g.line.public, err = base64.StdEncoding.DecodeString(got.Public); err != nil {
			return nil, err
		}
	}
	return g.line.public, nil
}

// openLine gives a new connection to av-line.
func (g *gateway) openLine() (net.Conn, error) {
	g.mu.Lock()
	conns, closing := g.conns, g.closing
	g.mu.Unlock()
	if conns == nil || conns.Streams == nil || closing {
		return nil, errors.New("keeper: the gateway is not open")
	}
	return conns.Streams.Open()
}

// notes is the record of the start about what the run may ask the Mac for.
func (l *macLine) notes(by run.Actor) []run.Record {
	if l.asked == nil {
		return nil
	}
	return []run.Record{{ID: "line", Kind: "system", Summary: "The run may ask the Mac of its person for: " + strings.Join(l.asked.Channels, ", "),
		Actor: &by, Attrs: map[string]any{"note": "line", "step": "allowed", "channels": l.asked.Channels}}}
}

// tell records when the line begins to stand and when it breaks, the first change at once. It ends with ctx.
func (l *macLine) tell(ctx context.Context, began func() bool, record func(context.Context, run.Record) error) {
	if l.asked == nil {
		return
	}
	t := time.NewTicker(l.every / 50)
	defer t.Stop()
	was := false
	var last time.Time
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		now := l.up.Load()
		if now == was || time.Since(last) < l.every || !began() {
			continue
		}
		step, summary := "up", "The line to the Mac stands"
		if !now {
			step, summary = "down", "The line to the Mac is broken"
		}
		if record(ctx, run.Record{Kind: "system", Outcome: outcomeOK, Summary: summary, Attrs: map[string]any{"note": "line", "step": step}}) == nil {
			was, last = now, time.Now()
		}
	}
}

// line carries one connection of the Mac to av-line.
func (c *calls) line(w http.ResponseWriter, r *http.Request, by run.Actor) error {
	l := c.k.gateway.line
	if l.asked == nil {
		return &run.Error{Code: run.NotOffered, Message: "This run has no line to a Mac.", Details: map[string]any{"member": "line", "reason": "its request does not name one"}}
	}
	if state, _ := c.k.driver.Run(); state.State.Ended() {
		return wrongState(string(state.State), "The run has ended.")
	}
	if by != c.k.cfg.Run.CreatedBy {
		return &run.Error{Code: run.InvalidAccess, Message: "Only the one who made the run has a line to it."}
	}
	id := r.URL.Query().Get("link")
	if !lineLink.MatchString(id) {
		return bad("The request breaks the contract: link is not the name of a link.")
	}
	accept, err := opening(r, lineProtocol)
	if err != nil {
		return err
	}
	l.mu.Lock()
	if l.conns >= mostLineConns {
		l.mu.Unlock()
		return &run.Error{Code: run.LimitReached, Message: "The line has all the connections that it may have at one time.", Details: map[string]any{"limit": "streams_per_run"}}
	}
	l.conns++
	l.mu.Unlock()
	defer func() {
		l.mu.Lock()
		l.conns--
		l.mu.Unlock()
	}()
	// Without its key av-line takes nothing, so a client that did not ask for it is no client of ours.
	if _, err := c.k.gateway.lineKey(r.Context()); err != nil {
		return err
	}
	to, err := c.k.gateway.openLine()
	if err != nil {
		return err
	}
	defer func() { _ = to.Close() }()
	if _, err := io.WriteString(to, id+"\n"); err != nil {
		return fmt.Errorf("keeper: %w", err)
	}
	ws, err := upgrade(w, accept, lineProtocol)
	if err != nil {
		return err
	}
	ws.carry(c.ctx, to)
	return nil
}

// carry passes the bytes of binary messages on to to, and its bytes back, until one end is gone or ctx ends.
func (s *socket) carry(ctx context.Context, to net.Conn) {
	shut := func() { _, _ = s.conn.Close(), to.Close() }
	defer shut()
	defer context.AfterFunc(ctx, shut)()
	var mu sync.Mutex // a pong goes out beside the bytes
	write := func(kind byte, b []byte) error {
		mu.Lock()
		defer mu.Unlock()
		return s.write(kind, b)
	}
	go func() {
		defer shut()
		b := make([]byte, 32<<10)
		for {
			n, err := to.Read(b)
			if n > 0 && write(wsBinary, b[:n]) != nil || err != nil {
				return
			}
		}
	}()
	for {
		kind, b, err := s.read()
		switch {
		case err != nil || kind == wsClose:
			return
		case kind == wsPing:
			err = write(wsPong, b)
		case kind == wsBinary:
			_ = to.SetWriteDeadline(time.Now().Add(takeWait))
			_, err = to.Write(b)
		}
		if err != nil {
			return
		}
	}
}
