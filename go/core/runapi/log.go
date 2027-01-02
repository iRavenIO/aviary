package runapi

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net/http"
	"slices"
	"time"
	"unicode/utf8"

	"github.com/iRavenIO/aviary/go/core"
	"github.com/iRavenIO/aviary/go/record"
	"github.com/iRavenIO/aviary/go/run"
)

type entry struct {
	Seq    int64  `json:"seq"`
	Hash   string `json:"hash"`
	Record string `json:"record"`
}

type page struct {
	Events []entry  `json:"events"`
	Seals  []string `json:"seals"`
	Next   *int64   `json:"next_after"`
	Head   int64    `json:"head_seq"`
}

func (c *call) listEvents() error {
	after, err := c.number("after", 0, 0, mostWhole)
	if err != nil {
		return err
	}
	limit, err := c.number("limit", 200, 1, 1000)
	if err != nil {
		return err
	}
	out := page{Events: []entry{}, Seals: []string{}}
	if !c.there {
		// The place knows the run, and its keeper has not come yet.
		return c.reply(out)
	}
	found, err := c.Core.Read(c.r.Context(), c.run, after, after, int(limit), pageBytes)
	if err != nil {
		return err
	}
	out.Head = found.Head
	for _, one := range found.Records {
		out.Events = append(out.Events, entry{Seq: one.Seq, Hash: one.Hash, Record: string(one.Bytes)})
		if one.Seq < found.Head {
			out.Next = &out.Events[len(out.Events)-1].Seq
		} else {
			out.Next = nil
		}
	}
	for _, seal := range found.Seals {
		out.Seals = append(out.Seals, base64.StdEncoding.EncodeToString(seal))
	}
	return c.reply(out)
}

// enter counts a call that lasts: one that follows a run, sends a part of an input or speaks to the keeper.
func (a *API) enter(id, person string) (leave func(), err error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.all >= allStreams || a.streams[id] >= runStreams || a.people[person] >= personStreams {
		return nil, refuse(run.LimitReached, "Too many calls that last are open at one time.", map[string]any{"limit": "streams_per_run"})
	}
	if a.streams == nil {
		a.streams, a.people = map[string]int{}, map[string]int{}
	}
	a.all++
	a.streams[id]++
	a.people[person]++
	return func() {
		a.mu.Lock()
		defer a.mu.Unlock()
		a.all--
		less(a.streams, id)
		less(a.people, person)
	}, nil
}

// brief counts the short orders to a keeper that are on their way: a few for one person and one run.
func (a *API) brief(id, person string) (leave func(), err error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	of := id + "\x00" + person
	if a.orders[of] >= runOrders {
		return nil, refuse(run.LimitReached, "Too many orders to this run are on their way.", nil)
	}
	if a.orders == nil {
		a.orders = map[string]int{}
	}
	a.orders[of]++
	return func() {
		a.mu.Lock()
		defer a.mu.Unlock()
		less(a.orders, of)
	}, nil
}

// begin counts a check or an export, which both hold a place in the core for some time.
func (a *API) begin(person string) (done func(), err error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.work[person] >= personWork {
		return nil, refuse(run.LimitReached, "You have as many checks and exports on their way as one person can have.", nil)
	}
	if a.work == nil {
		a.work = map[string]int{}
	}
	a.work[person]++
	return func() {
		a.mu.Lock()
		defer a.mu.Unlock()
		less(a.work, person)
	}, nil
}

func less(counts map[string]int, of string) {
	if counts[of]--; counts[of] == 0 {
		delete(counts, of)
	}
}

type stateEvent struct {
	State run.State `json:"state"`
	Since run.Time  `json:"since"`
}

// followEvents sends what is there and then what comes. After its first byte an error closes the connection with no
// word, as the contract says.
func (c *call) followEvents() error {
	after, err := c.number("after", 0, 0, mostWhole)
	if err != nil {
		return err
	}
	if last := c.r.Header.Values("last-event-id"); len(last) > 0 {
		if after, err = whole("last-event-id", last[len(last)-1], 0, mostWhole); err != nil {
			return err
		}
	}
	leave, err := c.enter(c.run, c.access.By)
	if err != nil {
		return err
	}
	defer leave()
	changed, stop := c.Core.Watch(c.run)
	defer stop()
	now, err := c.state(c.r.Context())
	if err != nil {
		return err
	}
	c.w.Header().Set("content-type", "text/event-stream")
	c.stream(changed, now, after)
	// The end of the answer would say that all is well. Only after `end` it is.
	return nil
}

func (c *call) stream(changed <-chan struct{}, now stateEvent, after int64) {
	ctx, control := c.r.Context(), http.NewResponseController(c.w)
	keep := time.NewTicker(or(c.Keep, keepEvery))
	defer keep.Stop()
	send := func(text []byte) bool {
		c.patience()
		_, err := c.w.Write(text)
		return err == nil && control.Flush() == nil
	}
	var told stateEvent
	// The client may have lost its connection between a record and the seal at it, so that seal comes again.
	sealed := max(after-1, 0)
	for {
		if now != told {
			text, err := json.Marshal(now)
			if err != nil || !send(fmt.Appendf(nil, "event: state\ndata: %s\n\n", text)) {
				broken()
			}
			told = now
		}
		for c.there {
			found, err := c.Core.Read(ctx, c.run, after, sealed, 1000, streamBytes)
			if err != nil {
				broken()
			}
			var out bytes.Buffer
			for _, one := range found.Records {
				if bytes.ContainsAny(one.Bytes, "\r\n") || !utf8.Valid(one.Bytes) {
					// Damaged, and it could look like an event of ours. The export shows it.
					broken()
				}
				fmt.Fprintf(&out, "id: %d\nevent: record\ndata: %s\n\n", one.Seq, one.Bytes)
				after = one.Seq
			}
			for _, seal := range found.Seals {
				fmt.Fprintf(&out, "event: seal\ndata: %s\n\n", base64.StdEncoding.EncodeToString(seal))
			}
			sealed = found.SealedTo
			if found.Ended {
				out.WriteString("event: end\ndata: {}\n\n")
			}
			if out.Len() > 0 && !send(out.Bytes()) {
				broken()
			}
			if found.Ended {
				return
			}
			if len(found.Records) == 0 || c.still() != nil {
				break
			}
		}
		if slices.Contains(ends, now.State) && !c.known.Row.Started && c.known.Row.State == "" {
			// Its log gets no end that could be sent. The records that it has were sent above.
			send([]byte("event: end\ndata: {}\n\n"))
			return
		}
		select {
		case <-ctx.Done():
			broken()
		case <-c.quit:
			broken()
		case <-c.Core.Stopped():
			broken()
		case <-changed:
		case <-keep.C:
			if !send([]byte(": keep\n\n")) {
				broken()
			}
		}
		if c.still() != nil {
			broken()
		}
		var err error
		if now, err = c.state(ctx); err != nil {
			broken()
		}
	}
}

// broken closes the connection in the middle of an answer, so that nobody takes the part for the whole.
func broken() { panic(http.ErrAbortHandler) }

// state looks at the run again. A run that was removed since is an error.
func (c *call) state(ctx context.Context) (stateEvent, error) {
	known, there, err := c.Core.Look(ctx, c.run)
	if err != nil {
		return stateEvent{}, err
	}
	if c.there && !there || known.Removed != nil {
		return stateEvent{}, refuse(run.RunRemoved, "The records of this run were removed.", nil)
	}
	c.known, c.there = known, there
	shown, _ := c.shown(ctx)
	return stateOf(known, shown), nil
}

// shown is the run as the place described it, or nothing: from its object, and when that is gone from the core.
func (c *call) shown(ctx context.Context) (out run.Run, ok bool) {
	text := c.known.Shown
	if text == nil {
		runs, err := c.Directory.Runs(ctx)
		if err != nil {
			return out, false
		}
		one, there := runs.Runs[c.run]
		if text = one.Shown; !there {
			return out, false
		}
		out.CreatedAt = run.Time{Time: one.Created.UTC()}
	}
	created := out.CreatedAt
	if json.Unmarshal(text, &out) != nil || out.ID != c.run {
		return run.Run{CreatedAt: created}, false
	}
	return out, true
}

var ends = []run.State{run.Completed, run.Failed, run.Interrupted}

// neverBegan says that the place ended a run before any program ran. Its log has at most what the keeper wrote while it
// prepared, so nothing better will come than what the place says.
func neverBegan(known core.Known, shown run.Run) bool {
	return !known.Row.Started && slices.Contains(ends, shown.State) && shown.StartedAt.IsZero() && shown.End != nil &&
		slices.Contains([]run.EndReason{run.EndNotStarted, run.EndNotSupplied, run.EndStopped}, shown.End.Reason)
}

// stateOf joins what the place said last with the log, which is right where they differ.
func stateOf(known core.Known, shown run.Run) stateEvent {
	at := func(us int64) run.Time { return run.Time{Time: time.UnixMicro(us).UTC().Truncate(time.Millisecond)} }
	switch {
	case known.Row.State != "":
		return stateEvent{run.State(known.Row.State), at(known.Row.EndedAt)}
	case known.Older:
		// Its keeper cannot go on after the restore.
		return stateEvent{run.Interrupted, at(known.Row.StartedAt)}
	case known.Row.Started && slices.Contains(ends, shown.State):
		// The place knows of an end that the log does not have yet.
		return stateEvent{run.Ending, shown.StateSince}
	case known.Row.Started && (shown.State == "" ||
		slices.Contains([]run.State{run.Preparing, run.Waiting, run.Starting}, shown.State)):
		return stateEvent{run.Running, at(known.Row.StartedAt)}
	case neverBegan(known, shown):
		return stateEvent{shown.State, shown.StateSince}
	case shown.State == "" || !known.Row.Started && slices.Contains(ends, shown.State):
		return stateEvent{run.Waiting, shown.CreatedAt}
	}
	return stateEvent{shown.State, shown.StateSince}
}

func (c *call) getRun() error {
	out, ok := c.shown(c.r.Context())
	if !ok {
		return refuse(run.NotOffered, "The place gave no description of this run.", map[string]any{"member": "run", "reason": "The place did not describe the run to the core."})
	}
	now := stateOf(c.known, out)
	if out.State != now.State {
		out.StateSince = now.Since
	}
	if out.State = now.State; out.State != run.Waiting {
		out.WaitingFor = nil
	}
	out.Standby = nil
	if since := c.known.Standby; out.State == run.Running && !since.IsZero() {
		out.Standby = &run.Standby{Reason: run.StandbyLine, Since: run.Time{Time: since}}
	}
	if out.State != run.StateCutOff {
		out.CutOff = nil
	}
	if !slices.Contains(ends, out.State) {
		out.End, out.Failure, out.EndedAt = nil, nil, run.Time{}
	} else {
		if out.EndedAt.IsZero() {
			out.EndedAt = now.Since
		}
		usual := map[run.State]run.EndReason{run.Completed: run.EndExited, run.Failed: run.EndMachineLost, run.Interrupted: run.EndKeeperLost}
		// The log is right where the two differ: it has the last word of the keeper, often before the place has it.
		if said := c.known.End; said != nil && said.Reason != "" {
			if out.End == nil || out.End.Reason != run.EndReason(said.Reason) {
				out.End = &run.End{Reason: run.EndReason(said.Reason)}
			}
		}
		if out.End == nil {
			out.End = &run.End{Reason: usual[out.State]}
		}
		if said := c.known.End; said != nil && (said.Exit != nil || said.Signal != "") {
			out.End.ExitStatus, out.End.Signal = said.Exit, said.Signal
		}
		if out.State != run.Failed {
			out.Failure = nil
		} else if said := c.known.End; said != nil && said.Code != "" {
			if out.Failure == nil || out.Failure.Message != said.Message {
				out.Failure = &run.Failure{Code: run.Code(said.Code), Message: said.Message}
			}
		} else if out.Failure == nil {
			out.Failure = &run.Failure{Code: "machine_lost", Message: "The run failed, and the place did not say why before it was gone."}
		}
	}
	if c.there {
		out.Log = &run.Log{DeviceID: c.known.Sender, Head: run.LogHead{Seq: c.known.Head.Seq, Hash: c.known.Head.Hash.String()}}
	}
	return c.reply(out)
}

type fault struct {
	Kind   string `json:"kind"`
	Detail string `json:"detail,omitempty"`
	Seq    *int64 `json:"seq,omitempty"`
	Count  int    `json:"count"`
}

type verdict struct {
	RunID     string   `json:"run_id"`
	Valid     bool     `json:"valid"`
	Ended     bool     `json:"ended"`
	CheckedAt run.Time `json:"checked_at"`
	Events    int      `json:"events"`
	Lost      int      `json:"lost"`
	Faults    []fault  `json:"faults"`
	KeyIDs    []string `json:"key_ids"`
	// ClosedByCore: the core wrote the end on the word of the cluster, and no keeper.
	ClosedByCore bool `json:"closed_by_core,omitempty"`
	// ResultsRemoved: somebody had the results removed, so that nobody takes them for lost.
	ResultsRemoved *run.ResultsRemoved `json:"results_removed,omitempty"`
}

func (c *call) verifyRun() error {
	out := verdict{RunID: c.run, Valid: true, CheckedAt: run.Time{Time: time.Now().UTC().Truncate(time.Millisecond)}, Faults: []fault{}, KeyIDs: []string{}}
	if !c.there {
		return c.reply(out)
	}
	done, err := c.begin(c.access.By)
	if err != nil {
		return err
	}
	defer done()
	found, err := c.Core.Check(c.r.Context(), c.run)
	if err != nil {
		return err
	}
	if err := c.allowed(); err != nil {
		return err
	}
	// It may have waited long.
	c.patience()
	out.ClosedByCore = found.ClosedByCore
	if gone := c.known.ResultsRemoved; gone != nil {
		out.ResultsRemoved = &run.ResultsRemoved{RemovedAt: run.Time{Time: gone.At}, By: gone.Right}
	}
	out.Valid, out.Events, out.Ended = len(found.Faults) == 0 && !found.Deleted, found.Records, c.known.Row.State != ""
	for _, n := range found.Losses {
		out.Lost += n
	}
	for _, f := range found.Faults {
		if f.Kind == "not-ended" {
			// The run is over, and its log has no end marker.
			out.Ended = false
		}
		out.Faults = append(out.Faults, fault{Kind: string(f.Kind), Detail: f.Detail, Seq: f.Seq, Count: f.Count})
	}
	out.KeyIDs = append(out.KeyIDs, slices.Sorted(maps.Keys(found.SignedBy))...)
	return c.reply(out)
}

func (c *call) exportRun() error {
	force := false
	if values := c.r.URL.Query(); values.Has("force") {
		text := values.Get("force")
		if force = text == "true"; !force && text != "false" {
			return refuse(run.InvalidRequest, "A member of the query is neither true nor false.", map[string]any{"member": "force"})
		}
	}
	if !c.there || c.known.Row.State == "" && !force {
		return refuse(run.WrongState, "The run has not ended.", nil)
	}
	done, err := c.begin(c.access.By)
	if err != nil {
		return err
	}
	defer done()
	file, err := c.Core.Export(c.r.Context(), c.run, force)
	if err != nil {
		return err
	}
	defer func() { _ = file.Close() }()
	if err := c.allowed(); err != nil {
		return err
	}
	return c.download(file, file.Size, "application/x-ndjson")
}

// download sends bytes that a program made: as a file to keep, and never as something that a browser shows.
func (c *call) download(content io.Reader, size int64, form string) error {
	c.w.Header().Set("content-type", form)
	c.w.Header().Set("content-disposition", "attachment")
	c.w.Header().Set("content-length", fmt.Sprint(size))
	piece, looked := make([]byte, 64<<10), time.Now()
	for size > 0 {
		n, err := io.ReadFull(content, piece[:min(size, int64(len(piece)))])
		if err != nil {
			// Damaged, or closed since. The length says that this is not all.
			broken()
		}
		if time.Since(looked) > or(c.Keep, keepEvery) {
			if looked = time.Now(); c.still() != nil {
				broken()
			}
		}
		c.patience()
		if _, err := c.w.Write(piece[:n]); err != nil {
			broken()
		}
		size -= int64(n)
	}
	return nil
}

func (c *call) removeRun() error {
	value, err := c.body()
	if err != nil {
		return err
	}
	reason, ok := value.Get("reason").Text()
	if n := utf8.RuneCountInString(reason); !ok || len(value.Members()) != 1 || n < 1 || n > 500 {
		return refuse(run.InvalidRequest, "The body has a reason of 1 to 500 characters and nothing else.", map[string]any{"member": "reason"})
	}
	if !c.there {
		return record.ErrRunLives
	}
	if err := c.allowed(); err != nil {
		return err
	}
	ctx := context.WithoutCancel(c.r.Context())
	failed := c.Core.Delete(ctx, c.run, core.Deletion{Right: rightDelete, Reason: reason, Actor: c.access.Actor()})
	if failed != nil {
		if e := c.told(failed); e.Code != run.InternalError {
			return e
		}
		if c.Log != nil {
			c.Log.Error("the records of a run were not removed in order", "request", c.name, "run", c.run, "error", failed)
		}
	}
	// The log has the last word, also after an error: that can come behind the tombstone.
	known, there, err := c.Core.Look(ctx, c.run)
	switch {
	case err == nil && known.Removed != nil:
	case failed == nil:
		return errors.Join(err, fmt.Errorf("the run %s is not known as removed after its removal", c.run))
	case err == nil && there:
		return refuse(run.LogUnavailable, "The removal could not be recorded, so nothing was removed.", nil)
	default:
		return refuse(run.Unavailable, "The core cannot tell now whether the records were removed. Ask for the run again.", nil)
	}
	c.patience()
	return c.reply(struct {
		ID     string      `json:"id"`
		At     run.Time    `json:"removed_at"`
		Events int64       `json:"events"`
		Head   run.LogHead `json:"head"`
	}{c.run, run.Time{Time: known.Removed.At.Truncate(time.Millisecond)}, known.Removed.Events,
		run.LogHead{Seq: known.Removed.Head.Seq, Hash: known.Removed.Head.Hash.String()}})
}
