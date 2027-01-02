package keeper

import (
	"context"
	"slices"
	"time"

	"github.com/iRavenIO/aviary/go/line"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

const (
	// standbyAfter is how long the line may be broken before the whole program stands still.
	standbyAfter = 30 * time.Second
	standbyLook  = time.Second
)

// needsTheMac says whether the run can do nothing without its Mac: its model calls go through it, or its files stay there. A run that
// asks it for signatures only goes on, and only the command that asked waits.
func (l *macLine) needsTheMac() bool {
	return l.asked != nil && (slices.Contains(l.asked.Channels, string(line.Model)) || slices.Contains(l.asked.Channels, string(line.Files)))
}

// standby stops the program of a run that needs its Mac while the line is broken, and the time of the questions of every run with a
// line. It ends with ctx. The guest lets everything go on itself when the run ends.
func (k *Keeper) standby(ctx context.Context) {
	l := k.gateway.line
	if l.asked == nil {
		return
	}
	t := time.NewTicker(l.look)
	defer t.Stop()
	var away time.Time // since when the line is broken, in the time of the program
	still := false
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		up := l.up.Load()
		k.rules.asks.away(!up, k.rules.expire)
		state, _ := k.driver.Run()
		switch {
		case up || !k.calls.began():
			away = time.Time{}
		case away.IsZero():
			away = time.Now()
		}
		want := !away.IsZero() && time.Since(away) >= l.patience && l.needsTheMac()
		if want != still {
			if want && state.State != run.Running || k.machine.send(link.Halt{On: want}) != nil {
				continue // the run ends or is cut off, or its link is gone
			}
			still = want
			step, summary := "over", "The program goes on: the line to the Mac stands again"
			if still {
				step, summary = "begun", "The program stands still until the line to the Mac is back"
			}
			attrs := map[string]any{"note": "standby", "step": step}
			if still {
				attrs["since"] = away.UTC().Truncate(time.Millisecond).Format(time.RFC3339Nano)
			}
			k.store.observe(savedOf(run.Record{Time: time.Now(), Kind: "system", Outcome: outcomeOK, Summary: summary, Attrs: attrs}))
		}
		// Again after a cut, which takes the member away.
		if still {
			k.driver.Standby(&run.Standby{Reason: run.StandbyLine, Since: run.Time{Time: away.UTC().Truncate(time.Millisecond)}})
		} else {
			k.driver.Standby(nil)
		}
	}
}

// away stops the time of the questions while the line is broken, and lets it run on when it stands.
func (a *asks) away(broken bool, expire func(*question)) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if broken == !a.since.IsZero() {
		return
	}
	now := time.Now()
	if broken {
		a.since = now
	}
	for _, q := range a.all {
		switch {
		case q.answer != "":
		case broken:
			q.late.Stop()
		default:
			q.about.ExpiresAt = a.endOf(q, now)
			q.late = time.AfterFunc(q.about.ExpiresAt.Sub(now), func() { expire(q) })
		}
	}
	if !broken {
		a.since = time.Time{}
	}
}

// endOf is when the time of an open question is over, as it looks at now. mu is held.
func (a *asks) endOf(q *question, now time.Time) run.Time {
	if a.since.IsZero() {
		return q.about.ExpiresAt
	}
	from := a.since
	if q.about.RaisedAt.After(from) {
		from = q.about.RaisedAt.Time
	}
	return run.Time{Time: q.about.ExpiresAt.Add(now.Sub(from)).UTC().Truncate(time.Millisecond)}
}
