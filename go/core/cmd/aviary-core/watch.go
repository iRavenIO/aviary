package main

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"log/slog"
	"slices"
	"time"

	"github.com/iRavenIO/aviary/go/core"
	"github.com/iRavenIO/aviary/go/core/cluster"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
	api "github.com/iRavenIO/aviary/go/run"
)

// goneFor is how long a run must be over, or its object away, before the core ends the run in the log. The operator waits
// for the keeper to say what it has to say, so this is for a run that nobody ends any more: one whose keeper died with
// all it had, or one that waited for files and never started.
const goneFor = 5 * time.Minute

// allGoneFor is that time when the place lists no run at all and more than one has no end. That is what a place looks like
// that was emptied by mistake or is just being put back, and an end in the log cannot be taken back.
const allGoneFor = time.Hour

// The reasons that the log gives for such an end. The core did not see the end, so there is no end marker.
const (
	whyKeeperLost = "keeper_lost"
	whyNotStarted = "not_started"
)

// over is true when it is certain that the run does not go on: the operator says so, or its object is gone.
func over(l cluster.Listing, id string) bool {
	one, there := l.Runs[id]
	if !there {
		return l.Gone(id)
	}
	var says struct {
		ID    string    `json:"id"`
		State api.State `json:"state"`
	}
	if json.Unmarshal(one.Shown, &says) != nil || says.ID != id {
		return false
	}
	return says.State == api.Completed || says.State == api.Failed || says.State == api.Interrupted
}

// neverBegan gives the end of a run that its keeper said it ended before any program ran, with a whole log. Only that word
// counts: what the operator says of its own does not prove that nothing ran, and then the run is abandoned with its loss.
// The log has the last word: a run whose start it has is not closed as this.
func neverBegan(one cluster.Run, id string) (record.End, bool) {
	var says api.Run
	if !one.KeeperWholeEnd || json.Unmarshal(one.Shown, &says) != nil || says.ID != id || says.End == nil {
		return record.End{}, false
	}
	want, ok := map[api.EndReason]api.State{api.EndNotStarted: api.Failed, api.EndNotSupplied: api.Failed, api.EndStopped: api.Interrupted}[says.End.Reason]
	// A program that ran and was then stopped says `stopped` with a whole log too. The log has its start, but a core that
	// was restored from an older backup does not, so a start time there is believed.
	if !ok || says.State != want || says.End.Reason == api.EndStopped && !says.StartedAt.IsZero() {
		return record.End{}, false
	}
	end := record.End{State: string(says.State), Reason: string(says.End.Reason), Summary: "The run never began"}
	if says.Failure != nil {
		text := []rune(end.Summary + ": " + says.Failure.Message)
		end.Summary = string(text[:min(len(text), mostSummary)])
	}
	return end, true
}

// mostSummary is how much of the place's sentence the end marker takes.
const mostSummary = 500

// final says that the core will refuse the run at every look: asking again is of no use.
func final(err error) bool {
	var fault *intake.Fault
	return errors.As(err, &fault) && slices.Contains([]string{intake.CodeRefused, intake.CodeGone, intake.CodeRestored}, fault.Code)
}

// watcher compares the runs of the core with those of the place.
type watcher struct {
	core *core.Core
	log  *slog.Logger
	now  func() time.Time

	// missed is since when a run is over, and shown what the core was told of each run last.
	missed map[string]time.Time
	// empty: the place listed no run at the last look.
	empty bool
	shown map[string][sha256.Size]byte
	// refused are the runs that the core will never keep.
	refused map[string]bool
}

func newWatcher(c *core.Core, log *slog.Logger) *watcher {
	return &watcher{core: c, log: log, now: time.Now, missed: map[string]time.Time{}, shown: map[string][sha256.Size]byte{}, refused: map[string]bool{}}
}

// look is called with what the place says now, and never with a guess: whoever could not read it does not call.
func (w *watcher) look(ctx context.Context, l cluster.Listing) {
	for id, one := range l.Runs {
		// A keeper that could not start has said nothing. The core keeps such a run, so that its end can be written.
		if _, never := neverBegan(one, id); never && w.shown[id] == [sha256.Size]byte{} && !w.refused[id] {
			if _, there, err := w.core.Look(ctx, id); err != nil {
				w.log.Error("a run that never began was not looked at", "run", id, "error", err)
			} else if !there {
				if err := w.core.Hear(ctx, id); err != nil {
					w.refused[id] = final(err)
					w.log.Error("a run that never began is not kept", "run", id, "error", err)
				}
			}
		}
		sum := sha256.Sum256(one.Shown)
		if len(one.Shown) == 0 || w.shown[id] == sum {
			continue
		}
		if known, err := w.core.Show(id, one.Shown); err != nil {
			w.log.Error("the description of a run was not kept", "run", id, "error", err)
		} else if known {
			w.shown[id] = sum
		}
	}
	for id := range w.shown {
		if l.Gone(id) {
			delete(w.shown, id)
		}
	}
	for id := range w.refused {
		if l.Gone(id) {
			delete(w.refused, id)
		}
	}
	open, err := w.core.Unfinished(ctx)
	if err != nil {
		w.log.Error("the runs without an end were not read", "error", err)
		return
	}
	if w.empty && len(l.Runs) > 0 {
		// The place comes back, and the runs come back one after the other: the time that it was empty counts for none.
		clear(w.missed)
	}
	w.empty = len(l.Runs) == 0
	now, still, wait := w.now(), map[string]bool{}, goneFor
	if len(l.Runs) == 0 && len(open) > 1 {
		wait = allGoneFor
	}
	for _, one := range open {
		if !over(l, one.Run) {
			continue
		}
		still[one.Run] = true
		since, known := w.missed[one.Run]
		if !known || now.Before(since) {
			w.missed[one.Run] = now
			continue
		}
		if now.Sub(since) < wait || now.Sub(one.Heard).Abs() < goneFor {
			continue
		}
		why := whyNotStarted
		if one.Started {
			why = whyKeeperLost
		}
		var err error
		if end, never := neverBegan(l.Runs[one.Run], one.Run); never && !one.Started {
			err = w.core.NeverBegan(ctx, one.Run, end)
		} else {
			err = w.core.Abandon(ctx, one.Run, why)
		}
		if err != nil {
			w.log.Error("a run that is over was not ended in the log", "run", one.Run, "error", err)
			continue
		}
		w.log.Info("a run that is over was ended in the log", "run", one.Run, "why", why)
	}
	for id := range w.missed {
		if !still[id] {
			// It goes on, or has an end, or nobody can tell now. The time begins anew.
			delete(w.missed, id)
		}
	}
}
