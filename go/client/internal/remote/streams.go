package remote

import (
	"context"
	"encoding/json/jsontext"
	"errors"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/client"
)

const (
	mostPause = 30 * time.Second
	// messageCost is what one message counts beside its data, so that many small ones have a limit too.
	messageCost = 256
)

// mostPosition is far past the output of any program. Past it a sum of positions could begin again at zero, and what the
// daemon has not taken would count as taken.
const mostPosition = 1 << 62

var errPlace = errors.New("the place answered in a way that this helper does not understand")

// keep makes connections until one of them comes to the end, or an error stays. once says whether it got anything.
func (c *call) keep(ctx context.Context, once func() (moved bool, err error)) error {
	wait := c.s.pause
	for {
		moved, err := once()
		if err == nil || ctx.Err() != nil {
			return errors.Join(err, ctx.Err())
		}
		if !client.Passing(err) {
			return err
		}
		if moved {
			wait = c.s.pause
		}
		f := failureOf(err)
		if err := c.s.out.send("waiting", c.id, waiting{f.Code, f.Message, wait.Milliseconds()}); err != nil {
			return err
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(wait):
		}
		wait = min(2*wait, mostPause)
	}
}

// follow gives the log of a run. What the daemon has not taken holds up this stream and no other.
func (c *call) follow(ctx context.Context, b follow) (any, error) {
	place, err := c.s.long()
	if err != nil {
		return nil, err
	}
	defer place.Close()
	watch, err := place.Watch(b.Run, b.After, b.Head)
	if err != nil {
		return nil, err
	}
	// Every event has a number, and counts until the daemon has taken it.
	type sent struct {
		number int64
		cost   int
	}
	var open []sent
	cost, number, at := 0, int64(0), b.After
	give := func(e event) error {
		for {
			c.mu.Lock()
			have := c.event
			c.mu.Unlock()
			for len(open) > 0 && open[0].number <= have {
				cost, open = cost-open[0].cost, open[1:]
			}
			if cost < window {
				break
			}
			select {
			case <-c.told:
			case <-ctx.Done():
				return ctx.Err()
			}
		}
		number++
		e.Number = number
		one := sent{number, len(e.Data) + messageCost}
		open, cost = append(open, one), cost+one.cost
		return c.s.out.send("event", c.id, e)
	}
	stuck := false
	err = c.keep(ctx, func() (bool, error) {
		before, from := at, at
		// A seal can have been lost with the connection, so the records since the last good one come again. When that
		// brought nothing new the last time, the next try goes on at the last record.
		if again := watch.Again(); !stuck && again < at {
			from = again
		}
		err := place.Events(ctx, b.Run, from, func(e client.Event) error {
			out := event{Kind: e.Kind, Record: e.Seq, Data: e.Data}
			switch e.Kind {
			case "end":
				return nil
			case "record":
				if e.Seq <= at {
					return watch.Same(e.Seq, e.Data)
				}
				if err := watch.Record(e.Data); err != nil {
					return err
				}
				at = e.Seq
			case "seal":
				if err := watch.Seal(e.Data); err != nil {
					return err
				}
				out.Verified = watch.Verified()
			}
			return give(out)
		})
		stuck = from < before && at == before
		return at > before, err
	})
	return followed{at, watch.Verified()}, err
}

// attach connects the daemon with a program, both ways.
func (c *call) attach(ctx context.Context, b attach) (any, error) {
	place, err := c.s.long()
	if err != nil {
		return nil, err
	}
	defer place.Close()
	l := &link{call: c, at: [3]uint64{0, b.Stdout, b.Stderr}}
	c.mu.Lock()
	c.position[1], c.position[2] = max(c.position[1], b.Stdout), max(c.position[2], b.Stderr)
	c.mu.Unlock()
	err = c.keep(ctx, func() (bool, error) {
		before := l.at
		t, err := place.OpenTerminal(ctx, b.Run, b.Exec, l.at[1], l.at[2])
		if err != nil {
			return false, err
		}
		if c.s.write > 0 {
			t.Limit(c.s.write)
		}
		err = l.run(ctx, t)
		return l.at != before, err
	})
	return exited{l.exit}, err
}

// link is what outlives one connection to a program. One goroutine reads frames, one gives them to the daemon, one
// writes to the place. mu of the call is held for memory only, never while something is written.
type link struct {
	*call
	at   [3]uint64 // of the output that was given on
	exit jsontext.Value
	seen bool // there was a connection before

	// open are the messages with output or a gap that the daemon has not taken: which stream, and where they end.
	open []mark
	cost int
}

type mark struct {
	stream int
	to     uint64
	cost   int
}

func (l *link) run(ctx context.Context, t *client.Terminal) error {
	var tasks sync.WaitGroup
	defer tasks.Wait()
	done := make(chan struct{})
	defer close(done)
	defer t.Close() // before the others are waited for: it ends what they do
	if err := l.begin(t.Attached); err != nil {
		return err
	}
	// What the daemon types after this message is typed into this connection.
	if err := l.s.out.send("attached", l.id, t.Attached); err != nil {
		return err
	}
	tasks.Go(func() { l.write(t, done) })
	type got struct {
		client.Frame
		err error
	}
	frames := make(chan got)
	tasks.Go(func() {
		for {
			f, err := t.Read()
			select {
			case frames <- got{f, err}:
			case <-done:
				return
			}
			if err != nil {
				return
			}
		}
	})
	for {
		select {
		case f := <-frames:
			if f.err != nil {
				return f.err
			}
			if over, err := l.frame(ctx, f.Frame); err != nil || over {
				return err
			}
		case <-ctx.Done():
			return ctx.Err()
		}
	}
}

// begin forgets, after a break, everything that was typed for the connection before and not accepted, and says so.
// Nothing is typed again: a relay can still hold it and deliver it later, whatever the place shows now.
func (l *link) begin(a client.Attached) error {
	l.mu.Lock()
	lost := unsure{Bytes: len(l.pending), End: l.ended, Reason: "break"}
	if l.seen {
		clear(l.pending)
		l.pending, l.ended, l.size = nil, false, nil
	}
	first := !l.seen
	l.seen, l.sent, l.base, l.allow = true, 0, a.Stdin, [3]uint64{}
	l.mu.Unlock()
	if first || lost.Bytes == 0 && !lost.End {
		return nil
	}
	return l.s.out.send("unsure", l.id, lost)
}

// write passes on what the daemon said, in copies.
func (l *link) write(t *client.Terminal, done <-chan struct{}) {
	a := t.Attached
	over := false
	for first := true; ; first = false {
		l.mu.Lock()
		var allow [3]uint64
		for i := 1; i <= 2 && (i == 1 || !a.Terminal); i++ {
			// Not for each small piece that was taken.
			if to := l.position[i] + window; to > l.allow[i] && (first || to-l.allow[i] >= window/4) {
				l.allow[i], allow[i] = to, to
			}
		}
		size := l.size
		l.size = nil
		var data []byte
		var refused unsure
		at := l.base + uint64(l.sent) //nolint:gosec // small
		switch {
		case a.Input:
			data = append(data, l.pending[l.sent:]...)
			l.sent = len(l.pending)
		case len(l.pending) > 0 || l.ended:
			refused = unsure{Bytes: len(l.pending), End: l.ended, Reason: "no_input"}
			clear(l.pending)
			l.pending, l.ended = nil, false
		}
		end := l.ended && !over && a.Input && !a.Terminal
		over = over || end
		l.mu.Unlock()

		// A place that reads nothing holds up this goroutine and no other. The terminal has a limit for each frame.
		var err error
		for i := 1; i <= 2; i++ {
			if allow[i] > 0 {
				err = errors.Join(err, t.Allow(i, allow[i]))
			}
		}
		if size != nil && a.Terminal {
			err = errors.Join(err, t.Resize(size.Columns, size.Rows))
		}
		err = errors.Join(err, t.Type(at, data))
		if end {
			err = errors.Join(err, t.TypeEnd(at+uint64(len(data))))
		}
		clear(data)
		if refused.Reason != "" {
			err = errors.Join(err, l.s.out.send("unsure", l.id, refused))
		}
		if err != nil {
			t.Close()
			return
		}
		select {
		case <-l.told:
		case <-done:
			return
		}
	}
}

// room waits until the daemon has taken enough. No more is read from this place until then.
func (l *link) room(ctx context.Context) error {
	for {
		l.mu.Lock()
		have := l.position
		l.mu.Unlock()
		kept := l.open[:0]
		for _, m := range l.open {
			if m.to > have[m.stream] {
				kept = append(kept, m)
			} else {
				l.cost -= m.cost
			}
		}
		if l.open = kept; l.cost < window+window/2 {
			return nil
		}
		select {
		case <-l.took:
		case <-ctx.Done():
			return ctx.Err()
		}
	}
}

func (l *link) give(ctx context.Context, kind string, i int, body any, data int) error {
	if l.cost >= window+window/2 {
		if err := l.room(ctx); err != nil {
			return err
		}
	}
	l.open, l.cost = append(l.open, mark{i, l.at[i], data + messageCost}), l.cost+data+messageCost
	return l.s.out.send(kind, l.id, body)
}

func (l *link) frame(ctx context.Context, f client.Frame) (over bool, err error) {
	i, n := f.Stream, uint64(len(f.Data))
	switch f.Kind {
	case "output":
		l.mu.Lock()
		allow := l.allow[i]
		l.mu.Unlock()
		if f.At != l.at[i] || f.At > mostPosition || f.At+n > allow {
			return false, errPlace
		}
		l.at[i] += n
		return false, l.give(ctx, "output", i, output{i, f.At, f.Data}, len(f.Data))
	case "gap":
		if f.At != l.at[i] || f.To > mostPosition {
			return false, errPlace
		}
		l.at[i] = f.To // the daemon takes it as it takes output, and only that allows more
		return false, l.give(ctx, "gap", i, gap{i, f.At, f.To}, 0)
	case "accept":
		l.mu.Lock()
		if f.At <= l.base {
			l.mu.Unlock()
			return false, nil
		}
		n := f.At - l.base
		if n > uint64(l.sent) { //nolint:gosec // small
			l.mu.Unlock()
			return false, errPlace
		}
		clear(l.pending[:n])
		l.pending, l.base, l.sent, l.given = l.pending[n:], f.At, l.sent-int(n), l.given+n //nolint:gosec // small
		given := l.given
		l.mu.Unlock()
		return false, l.s.out.send("accepted", l.id, accepted{given})
	case "end":
		if f.At != l.at[i] {
			return false, errPlace
		}
	case "exit":
		l.exit = f.Data
		return true, nil
	case "error":
		if f.Error.Code != "wrong_state" {
			return false, f.Error
		}
		l.mu.Lock() // input to a program that takes none; its output goes on
		lost := l.sent
		clear(l.pending[:lost])
		l.pending, l.sent = l.pending[lost:], 0
		l.base += uint64(lost) //nolint:gosec // small
		l.mu.Unlock()
		if lost > 0 {
			return false, l.s.out.send("unsure", l.id, unsure{Bytes: lost, Reason: "no_input"})
		}
	}
	return false, nil
}
