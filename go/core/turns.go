package core

import (
	"context"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
)

// turns lets one request with items of each run in at a time. The others wait outside of c.mu, so they hold nobody.
type turns struct {
	mu   sync.Mutex
	runs map[string]*turn
}

type turn struct {
	busy  chan struct{}
	users int
}

func (t *turns) wait(ctx context.Context, run string) (done func(), err error) {
	t.mu.Lock()
	if t.runs == nil {
		t.runs = map[string]*turn{}
	}
	mine := t.runs[run]
	if mine == nil {
		mine = &turn{busy: make(chan struct{}, 1)}
		t.runs[run] = mine
	}
	mine.users++
	t.mu.Unlock()
	leave := func() {
		t.mu.Lock()
		defer t.mu.Unlock()
		if mine.users--; mine.users == 0 {
			delete(t.runs, run)
		}
	}
	select {
	case mine.busy <- struct{}{}:
		return func() { <-mine.busy; leave() }, nil
	case <-ctx.Done():
		leave()
		return nil, ctx.Err()
	}
}

// beats counts the heartbeats of each run against the interval that its start marker names. A few may come together,
// as after a break; many cost a commit and a signature each and say nothing.
type beats struct {
	mu   sync.Mutex
	runs map[string]*pulse
}

type pulse struct {
	left float64
	last time.Time
}

const (
	// mostBeats may come at once, and beatPace is how much faster than the interval they may come for long.
	mostBeats = intake.MaxBeats
	beatPace  = 4
)

func (b *beats) next(run string, interval time.Duration, now time.Time) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.runs == nil {
		b.runs = map[string]*pulse{}
	}
	p := b.runs[run]
	if p == nil {
		p = &pulse{left: mostBeats, last: now}
		b.runs[run] = p
	}
	if passed := now.Sub(p.last); passed > 0 {
		p.left = min(mostBeats, p.left+beatPace*float64(passed)/float64(interval))
	}
	p.last = now
	if p.left < 1 {
		return &intake.Fault{Code: intake.CodeBusy, Message: "the heartbeats come much faster than the start marker says"}
	}
	p.left--
	return nil
}

func (b *beats) forget(run string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	delete(b.runs, run)
}

// interval gives the time between two heartbeats of a run.
func (c *Core) interval(run string) time.Duration {
	seconds := int64(60)
	if there, err := c.state.one("SELECT beat FROM runs WHERE id = ?", []any{run}, &seconds); err != nil || !there || seconds < 1 {
		seconds = 60
	}
	return time.Duration(min(seconds, 86400)) * time.Second
}
