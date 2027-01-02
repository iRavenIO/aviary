package core

import (
	"context"
	"database/sql"
	"errors"
	"os"
	"slices"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/go/core/crypt"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/core/runkey"
	"github.com/iRavenIO/aviary/go/record"
	"github.com/iRavenIO/aviary/go/recordsqlite"
)

// The refusals of a core, as the wire has them.
var (
	errGone     = &intake.Fault{Code: intake.CodeGone, Message: "the run was deleted"}
	errOld      = &intake.Fault{Code: intake.CodeOldKeeper, Message: "another keeper has taken the run over"}
	errHello    = &intake.Fault{Code: intake.CodeHello, Message: "this keeper has not said hello"}
	errSpool    = &intake.Fault{Code: intake.CodeOtherSpool, Message: "another spool has spoken under this number"}
	errRestored = &intake.Fault{Code: intake.CodeRestored, Message: "the core lost what it had confirmed; the run cannot go on"}
	errQuota    = &intake.Fault{Code: intake.CodeCut, Message: "the run has reached its quota"}
	errFull     = &intake.Fault{Code: intake.CodeCut, Message: "the disk of the core is full"}
)

// mostEvents is how many events go into one transaction of the log.
const mostEvents = 256

// errApart says that items cannot stand in one transaction. Nobody outside sees it.
var errApart = errors.New("core: these items go one after the other")

// ensure gives the row of a run, and makes the run when nobody spoke of it before. The caller has c.mu, and has
// asked for the origin before.
func (c *Core) ensure(ctx context.Context, run string, from Origin) (runRow, error) {
	row, there, err := c.state.run(run)
	switch {
	case err != nil:
		return row, err
	case there && row.going:
		return row, errGone
	case there && row.sender != c.sender:
		return row, errRestored
	case there:
		return row, nil
	case c.isFull():
		return row, errFull
	}
	if err := c.inOlderLogs(ctx, run); err != nil {
		return row, err
	}
	err = c.writer.NewRun(ctx, run)
	if errors.Is(err, record.ErrRunExists) {
		// A stop between the log and here leaves an empty run. Every other one was deleted, or this volume
		// lost its rows.
		known, seq, err := c.inLog(ctx, run)
		switch {
		case err != nil:
			return row, err
		case known.ID == "":
			return row, errGone
		case seq > 0 || known.State != "":
			return row, errRestored
		}
	} else if err != nil {
		return row, err
	}
	raw := newRunKey()
	defer clear(raw)
	key, err := crypt.OpenKey(raw)
	if err != nil {
		return row, err
	}
	origin, err := from.bytes()
	if err != nil {
		return row, err
	}
	row = runRow{id: run, sender: c.sender, key: c.wrap.Wrap(raw, runKeyText(run)), quota: c.Quota}
	return row, c.state.exec(`INSERT INTO runs (id, sender, key, keeper, spool, quota, used, cut, heard, going, made, origin, shown)
		VALUES (?, ?, ?, 0, '', ?, 0, 0, 0, 0, ?, ?, x'')`,
		row.id, row.sender, row.key, row.quota, c.Now().UnixMicro(), key.Wrap(origin, originText(run)))
}

// inOlderLogs looks for a run in the logs of the senders before this one, when the database has no row of it. A run
// that one of them knows does not begin again without a word.
func (c *Core) inOlderLogs(ctx context.Context, run string) error {
	folders, err := os.ReadDir(c.path(dirSenders))
	if err != nil {
		return err
	}
	for _, folder := range folders {
		if folder.Name() == c.sender || !isSender(folder.Name()) {
			continue
		}
		path := c.path(dirSenders, folder.Name(), fileLog)
		if _, err := os.Stat(path); errors.Is(err, os.ErrNotExist) {
			continue // a start that did not come to its log
		}
		store, err := recordsqlite.Open(path)
		if err != nil {
			return err
		}
		err = store.View(ctx, func(r record.Reader) error {
			if _, there, err := r.Run(run); err != nil || there {
				return errors.Join(err, errRestored)
			}
			for _, err := range r.Entries(record.EntryQuery{Kind: "tombstone", Run: run}) {
				return errors.Join(err, errGone)
			}
			return nil
		})
		if err = errors.Join(err, store.Close()); err != nil {
			return err
		}
	}
	return nil
}

// inLog gives what the log has of a run: its row, and the seq of the newest record.
func (c *Core) inLog(ctx context.Context, run string) (row record.RunRow, seq int64, err error) {
	err = c.log.View(ctx, func(r record.Reader) (err error) {
		if row, _, err = r.Run(run); err == nil {
			seq, _, err = r.Head(run)
		}
		return err
	})
	return row, seq, err
}

// newest is the time of the newest record of a run.
func (c *Core) newest(ctx context.Context, run string) (ts int64, err error) {
	_, seq, err := c.inLog(ctx, run)
	if err != nil {
		return 0, err
	}
	err = c.log.View(ctx, func(r record.Reader) error {
		for one, err := range r.Records(run, seq) {
			if err != nil {
				return err
			}
			value, err := record.Parse(one.Bytes, record.MaxLine)
			if err != nil {
				return errors.Join(errDamaged, err)
			}
			ts, _ = value.Get("ts").Whole()
		}
		return nil
	})
	return ts, err
}

// endOf reads the reason out of the end marker, which is the newest record of a run that has one.
func (c *Core) endOf(ctx context.Context, run string, newest int64) (reason string, err error) {
	if newest == 0 {
		return "", nil
	}
	err = c.log.View(ctx, func(r record.Reader) error {
		for one, err := range r.Records(run, newest) {
			if err != nil {
				return err
			}
			value, err := record.Parse(one.Bytes, record.MaxLine)
			if err != nil {
				return errors.Join(errDamaged, err)
			}
			if marker, _ := value.Get("attrs").Get("marker").Text(); marker == "end" {
				text, _ := value.Get("attrs").Get("reason").Text()
				reason = strings.ReplaceAll(text, "-", "_")
			}
		}
		return nil
	})
	return reason, err
}

// settle asks the log whether the last step was kept, when nobody knows it: after a stop between the log and the
// answer, or after an error at the commit. Every write to a run comes after it, so the newest record of the run
// can only have moved by that step. The caller has c.mu.
func (c *Core) settle(ctx context.Context, run string) error {
	var before int64
	var closes bool
	open, err := c.state.one("SELECT before, closes FROM steps WHERE run = ? AND done = 0", []any{run}, &before, &closes)
	if err != nil || !open {
		return err
	}
	known, seq, err := c.inLog(ctx, run)
	if err != nil {
		return err
	}
	if seq > before || closes && known.State != "" {
		return c.state.exec("UPDATE steps SET done = 1 WHERE run = ? AND done = 0", run)
	}
	return c.state.exec("DELETE FROM steps WHERE run = ? AND done = 0", run)
}

// position is the newest item that the log has from a keeper. Settle comes before it.
func (c *Core) position(run string, keeper int64) (at int64, err error) {
	_, err = c.state.one("SELECT coalesce(max(first + count - 1), 0) FROM steps WHERE run = ? AND keeper = ? AND done = 1", []any{run, keeper}, &at)
	return at, err
}

// speaks checks that a keeper is the present one of its run. An empty spool is not looked at.
func speaks(row runRow, from intake.Keeper, spool string) error {
	switch {
	case from.Number < row.keeper:
		return errOld
	case from.Number > row.keeper || row.spool == "":
		return errHello
	case spool != "" && spool != row.spool:
		return errSpool
	}
	return nil
}

// admitted gives the row of the run for a keeper that has said hello.
func (c *Core) admitted(from intake.Keeper, spool string) (runRow, error) {
	row, there, err := c.state.run(from.Run)
	switch {
	case err != nil:
		return row, err
	case !there:
		return row, errHello
	case row.going:
		return row, errGone
	case row.sender != c.sender:
		return row, errRestored
	}
	return row, speaks(row, from, spool)
}

// Hello is part of [intake.Backend].
func (c *Core) Hello(ctx context.Context, from intake.Keeper, hello intake.Hello) (intake.Welcome, error) {
	leave, err := c.enter()
	if err != nil {
		return intake.Welcome{}, err
	}
	defer leave()
	origin, err := c.origin(ctx, from.Run)
	if err != nil {
		return intake.Welcome{}, c.told(from, err)
	}
	ctx = context.WithoutCancel(ctx)
	c.mu.Lock()
	defer c.mu.Unlock()
	out, err := c.hello(ctx, from, hello, origin)
	return out, c.told(from, err)
}

func (c *Core) hello(ctx context.Context, from intake.Keeper, hello intake.Hello, origin Origin) (out intake.Welcome, err error) {
	row, err := c.ensure(ctx, from.Run, origin)
	if err != nil {
		return out, err
	}
	if err := c.settle(ctx, row.id); err != nil {
		return out, err
	}
	if late, err := c.late(row.id); err != nil {
		return out, err
	} else if late {
		return out, errStartExpired
	}
	switch err := speaks(row, from, hello.Spool); {
	case errors.Is(err, errHello):
		if hello.Acknowledged > 0 {
			// This core never confirmed anything to this number.
			return out, errRestored
		}
		if row.spool == "" && from.Number == 1 {
			err = c.mayBegin(row, hello.Spool)
		} else {
			err = c.takeOver(ctx, row, from.Number, hello.Spool)
		}
		if err != nil {
			return out, err
		}
	case err != nil:
		return out, err
	}
	if out.Position, err = c.position(row.id, from.Number); err != nil {
		return out, err
	}
	if hello.Acknowledged > out.Position {
		return out, errRestored
	}
	known, newest, err := c.inLog(ctx, row.id)
	if err != nil {
		return out, err
	}
	switch out.State = intake.RunNew; {
	case known.State != "":
		out.State, out.EndState = intake.RunEnded, known.State
		if out.EndReason, err = c.endOf(ctx, row.id, newest); err != nil {
			return out, err
		}
	case known.Started:
		out.State = intake.RunLive
	}
	out.Sender = c.sender
	if out.Cut, err = c.cutOf(row.id); err != nil {
		return out, err
	}
	c.space.mu.Lock()
	defer c.space.mu.Unlock()
	r, err := c.room(row.id)
	if err == nil {
		out.Quota, out.Used = r.quota, r.used
	}
	return out, err
}

// takeOver gives the run to a keeper with a higher number. What was only in the spool of the one before is lost,
// and the log says so first: a stop in between writes it twice, and never not at all.
func (c *Core) takeOver(ctx context.Context, row runRow, number int64, spool string) error {
	if row.spool != "" || number > 1 {
		known, _, err := c.inLog(ctx, row.id)
		if err != nil {
			return err
		}
		if known.State == "" {
			lost := record.Loss{What: "batch", Count: 1, FromTs: row.heard, Reason: "a keeper was lost; nobody knows what was only in its spool"}
			if row.spool == "" {
				// A number above 1 says that there was a keeper before, and this core never heard of it, or lost it.
				lost.Reason = "this core has nothing of the keepers before this one"
			}
			if err := c.note(ctx, row.id, func(ctx context.Context, w *record.Writer) error { return w.Lose(ctx, row.id, lost) }); err != nil {
				return err
			}
		}
	}
	return c.state.exec("UPDATE runs SET keeper = ?, spool = ?, heard = ? WHERE id = ?", number, spool, c.Now().UnixMicro(), row.id)
}

// note writes something of the core's own to a run. Settle came before it.
func (c *Core) note(ctx context.Context, run string, acts ...act) error {
	var written int64
	ctx = with(ctx, about{run: run, written: &written})
	var err error
	if len(acts) == 1 {
		err = c.signed(func(w *record.Writer) error { return acts[0](ctx, w) })
	} else {
		err = c.together(ctx, acts)
	}
	if err != nil {
		// It is not tried again here: only the log can say whether it was kept.
		c.failed(err)
		return err
	}
	return c.charge(run, written)
}

// Take is part of [intake.Backend].
func (c *Core) Take(ctx context.Context, from intake.Keeper, batch intake.Batch) (intake.Taken, error) {
	leave, err := c.enter()
	if err != nil {
		return intake.Taken{}, err
	}
	defer leave()
	if err := orderly(batch.Items); err != nil {
		return intake.Taken{}, err
	}
	// One request with items of a run at one time.
	done, err := c.turns.wait(ctx, from.Run)
	if err != nil {
		return intake.Taken{}, err
	}
	defer done()
	// Once begun it goes to its end: a keeper that went away finds out later how far it came.
	ctx = context.WithoutCancel(ctx)
	at, err := c.takeItems(ctx, from, batch)
	if err == nil {
		out := intake.Taken{Position: at}
		out.Cut, err = c.cutOf(from.Run)
		return out, err
	}
	var fault *intake.Fault
	if err = c.told(from, err); !errors.As(err, &fault) {
		fault = &intake.Fault{Code: intake.CodeUnavailable, Message: "the core cannot write now"}
	}
	return intake.Taken{}, &intake.Fault{Code: fault.Code, Message: fault.Message, Position: at}
}

// orderly refuses a batch that would cost far more than its size. Every item but an event ends a transaction.
func orderly(items []intake.Item) error {
	marks, beats := 0, 0
	for _, item := range items {
		if item.Kind != intake.ItemEvent {
			marks++
		}
		if item.Kind == intake.ItemHeartbeat {
			beats++
		}
	}
	if marks > intake.MaxMarks || beats > intake.MaxBeats {
		return &intake.Fault{Code: intake.CodeMalformed, Message: "the batch has too many items that are no events, or too many heartbeats"}
	}
	return nil
}

// told turns the answers of the log into the ones of the wire, and tells the person who runs the core about
// everything that is not the keeper's fault.
func (c *Core) told(from intake.Keeper, err error) error {
	var fault *intake.Fault
	switch {
	case err == nil:
		return nil
	case errors.As(err, &fault):
		if fault.Code == intake.CodeRestored {
			c.Log.Error("a keeper has more confirmed than the core has", "run", from.Run, "keeper", from.Number)
		}
		return fault
	case errors.Is(err, record.ErrRefused), errors.Is(err, record.ErrRunStarted), errors.Is(err, record.ErrNotStarted),
		errors.Is(err, record.ErrRunEnded):
		return &intake.Fault{Code: intake.CodeRefused, Message: err.Error()}
	}
	c.Log.Error("a write failed", "run", from.Run, "keeper", from.Number, "error", err)
	return err
}

func (c *Core) takeItems(ctx context.Context, from intake.Keeper, batch intake.Batch) (int64, error) {
	at, err := c.standing(ctx, from, batch.Spool)
	if err != nil {
		return 0, err
	}
	if batch.First > at+1 {
		return at, &intake.Fault{Code: intake.CodeGap, Message: "items are missing before this batch"}
	}
	// What the log has already is confirmed again and not written again.
	rest := batch.Items[min(at+1-batch.First, int64(len(batch.Items))):]
	for len(rest) > 0 {
		n := together(rest)
		err := c.oneStep(ctx, from, batch.Spool, at, rest[:n])
		if err != nil && n > 1 && (errors.Is(err, errApart) || refusal(c.told(from, err))) {
			// Nothing of it was kept. The item that ends it may be the wrong one, and the others go without it.
			n--
			err = c.oneStep(ctx, from, batch.Spool, at, rest[:n])
		}
		if err != nil {
			return at, err
		}
		at, rest = at+int64(n), rest[n:]
	}
	return at, nil
}

// refusal is true for an answer that is about the items and not about the core.
func refusal(err error) bool {
	return intake.IsCode(err, intake.CodeRefused) || intake.IsCode(err, intake.CodeBusy)
}

// together says how many items go into the next transaction: some events, and one item of another kind behind them.
// It is the last one, because it can bring a second record of the core's own with it, and the place of each event
// is counted from the first. An interrupt stands alone.
func together(rest []intake.Item) int {
	for i, item := range rest {
		switch {
		case item.Kind == intake.ItemInterrupt:
			return max(i, 1)
		case item.Kind != intake.ItemEvent:
			return i + 1
		case i+1 == mostEvents:
			return i + 1
		}
	}
	return len(rest)
}

// standing gives how far the log came, for the present keeper.
func (c *Core) standing(ctx context.Context, from intake.Keeper, spool string) (int64, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.stands(ctx, from, spool)
}

func (c *Core) stands(ctx context.Context, from intake.Keeper, spool string) (int64, error) {
	if err := c.alive(); err != nil {
		return 0, err
	}
	row, err := c.admitted(from, spool)
	if err != nil {
		return 0, err
	}
	if err := c.settle(ctx, row.id); err != nil {
		return 0, err
	}
	return c.position(row.id, from.Number)
}

// oneStep writes the items behind a position. Between two steps the others get their turn, so everything is looked at
// again.
func (c *Core) oneStep(ctx context.Context, from intake.Keeper, spool string, at int64, items []intake.Item) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	now, err := c.stands(ctx, from, spool)
	if err != nil {
		return err
	}
	if now != at {
		return errors.New("core: the position of a keeper moved under its request")
	}
	if last := items[len(items)-1]; last.Kind == intake.ItemHeartbeat {
		if err := c.beats.next(from.Run, c.interval(from.Run), c.Now()); err != nil {
			return err
		}
	}
	return c.step(ctx, from, at+1, items)
}

// step writes items that go into one transaction, as [together] has chosen them.
func (c *Core) step(ctx context.Context, from intake.Keeper, first int64, items []intake.Item) error {
	c.space.mu.Lock()
	r, err := c.room(from.Run)
	var used int64
	over := false
	if err == nil {
		used, over = r.used, r.used > r.quota+overQuota
	}
	c.space.mu.Unlock()
	if err != nil {
		return err
	}
	if over {
		return errQuota
	}
	known, before, err := c.inLog(ctx, from.Run)
	if err != nil {
		return err
	}
	last := items[len(items)-1]
	closes := last.Kind == intake.ItemInterrupt
	if known.State != "" && last.Kind != intake.ItemEvent && last.Kind != intake.ItemLoss {
		return record.ErrRunEnded
	}
	acts, err := c.writing(from, first, before, items)
	if err != nil {
		return err
	}
	if known.State != "" && len(acts) > 1 {
		// Events and a loss of an ended run: the events alone, and the loss with the next step.
		return errApart
	}
	err = c.state.change(func(tx *sql.Tx) error {
		if _, err := tx.Exec("INSERT INTO steps (run, keeper, first, count, before, closes, done) VALUES (?, ?, ?, ?, ?, ?, 0)",
			from.Run, from.Number, first, len(items), before, closes); err != nil {
			return err
		}
		if _, err := tx.Exec("UPDATE runs SET heard = ?, used = ? WHERE id = ?", c.Now().UnixMicro(), used, from.Run); err != nil {
			return err
		}
		if last.Kind == intake.ItemStart && last.Start.HeartbeatSeconds > 0 {
			_, err := tx.Exec("UPDATE runs SET beat = ? WHERE id = ?", last.Start.HeartbeatSeconds, from.Run)
			return err
		}
		return nil
	})
	if err != nil {
		c.failed(err)
		return err
	}
	if err := c.note(ctx, from.Run, acts...); err != nil {
		// Whether it was kept is asked at once, before anybody else writes to the run.
		if unknown := c.settle(ctx, from.Run); unknown != nil {
			c.trouble("nobody knows whether a write was kept", unknown)
		}
		return err
	}
	if closes || last.Kind == intake.ItemEnd {
		c.beats.forget(from.Run)
	}
	if c.after != nil {
		c.after()
	}
	return c.watchQuota(ctx, from.Run)
}

// writing gives what a step does with the Writer.
func (c *Core) writing(from intake.Keeper, first, before int64, items []intake.Item) ([]act, error) {
	run := from.Run
	var acts []act
	var events []record.Event
	for i, item := range items {
		if item.Kind != intake.ItemEvent {
			break
		}
		event, err := c.completed(from, first, before, first+int64(i), item)
		if err != nil {
			return nil, err
		}
		events = append(events, event)
	}
	if len(events) > 0 {
		acts = append(acts, func(ctx context.Context, w *record.Writer) error {
			_, err := w.Observe(ctx, run, events...)
			return err
		})
	}
	item := items[len(items)-1]
	var last act
	switch item.Kind {
	case intake.ItemEvent:
		return acts, nil
	case intake.ItemStart:
		last = func(ctx context.Context, w *record.Writer) error {
			_, err := w.Start(ctx, run, item.Start, item.Actor)
			return err
		}
	case intake.ItemHeartbeat:
		last = func(ctx context.Context, w *record.Writer) error {
			_, err := w.Heartbeat(ctx, run)
			return err
		}
	case intake.ItemEnd:
		last = func(ctx context.Context, w *record.Writer) error {
			_, err := w.End(ctx, run, item.End)
			return err
		}
	case intake.ItemLoss:
		lost := *item.Loss
		last = func(ctx context.Context, w *record.Writer) error {
			if lost.FromTs == 0 { // a keeper that comes later does not know when the one before it was last heard
				since, err := c.newest(ctx, run)
				if err != nil {
					return err
				}
				lost.FromTs = since
			}
			return w.Lose(ctx, run, lost)
		}
	case intake.ItemInterrupt:
		last = func(ctx context.Context, w *record.Writer) error { return w.Interrupt(ctx, run, item.Loss) }
	default:
		return nil, &intake.Fault{Code: intake.CodeMalformed, Message: "no such type of an item"}
	}
	return append(acts, last), nil
}

// completed gives an event what only the core knows: the second digest of its bodies, and the seq of its parent.
func (c *Core) completed(from intake.Keeper, first, before, own int64, item intake.Item) (record.Event, error) {
	event := item.Event
	event.Blobs = slices.Clone(event.Blobs)
	for i, blob := range event.Blobs {
		if !isSHA256(blob.Name) {
			continue // the record says that it is no digest
		}
		long, there, err := c.bodyDigest(from.Run, blob.Name)
		switch {
		case err != nil:
			return event, err
		case there:
			event.Blobs[i].SHA384, event.Blobs[i].Fault = long, ""
		default:
			event.Blobs[i].SHA384, event.Blobs[i].Fault = "", "missing"
		}
	}
	parent := item.Parent
	switch {
	case parent <= 0 || parent >= own:
	case parent >= first:
		seq := before + parent - first + 1
		event.ParentSeq = &seq
	default:
		var start, count, below int64
		there, err := c.state.one("SELECT first, count, before FROM steps WHERE run = ? AND keeper = ? AND first <= ? ORDER BY first DESC LIMIT 1",
			[]any{from.Run, from.Number, parent}, &start, &count, &below)
		if err != nil {
			return event, err
		}
		if there && parent < start+count {
			seq := below + parent - start + 1
			event.ParentSeq = &seq
		}
	}
	return event, nil
}

// watchQuota cuts a run off that has reached its quota, and writes that into its log, once. The caller has c.mu, and
// no step of the run is open.
func (c *Core) watchQuota(ctx context.Context, run string) error {
	c.space.mu.Lock()
	r, err := c.room(run)
	reached := err == nil && !r.cut && r.used > r.quota
	c.space.mu.Unlock()
	if err != nil || !reached {
		return err
	}
	return c.cutOff(ctx, run)
}

// cutOff is what follows when a run asked for more than its quota.
func (c *Core) cutOff(ctx context.Context, run string) error {
	c.space.mu.Lock()
	r, err := c.room(run)
	if err != nil || r.cut {
		c.space.mu.Unlock()
		return err
	}
	// From here on every answer says it, whatever becomes of the record.
	r.cut = true
	quota := r.quota
	c.space.mu.Unlock()
	if err := c.settle(ctx, run); err != nil {
		return err
	}
	if err := c.state.exec("UPDATE runs SET cut = 1 WHERE id = ?", run); err != nil {
		c.failed(err)
		return err
	}
	return c.note(ctx, run, func(ctx context.Context, w *record.Writer) error {
		_, err := w.Observe(ctx, run, quotaEvent("The run reached its quota of stored bytes and is cut off", "blocked", quota, nil))
		return err
	})
}

func quotaEvent(summary, outcome string, quota int64, actor *record.Actor) record.Event {
	return record.Event{Kind: "system", Origin: "host.vm", Trust: "host", Outcome: outcome, Summary: summary, Actor: actor,
		Attrs: record.ObjectValue(record.Field("note", record.TextValue("quota")), record.Field("quotaBytes", record.WholeValue(quota)))}
}

// SignKeys is part of [intake.Backend].
func (c *Core) SignKeys(_ context.Context, from intake.Keeper, request intake.KeyRequest) ([]byte, error) {
	leave, err := c.enter()
	if err != nil {
		return nil, err
	}
	defer leave()
	// A keeper that is taken over in this moment must not get a statement after the new one.
	c.mu.Lock()
	defer c.mu.Unlock()
	if _, err := c.admitted(from, ""); err != nil {
		return nil, c.told(from, err)
	}
	if request.Seconds < 1 || request.Seconds > int64(runkey.MaxLife/time.Second) {
		return nil, &intake.Fault{Code: intake.CodeMalformed, Message: "a statement holds for 1 second to a day"}
	}
	text, err := c.originText(from.Run)
	if err != nil {
		return nil, c.told(from, err)
	}
	origin, err := originOf(text)
	if err != nil {
		return nil, c.told(from, err)
	}
	if origin.Request == "" || origin.Creator == "" {
		// Nobody can check one without the other.
		origin = Origin{}
	}
	made := c.Now().Truncate(time.Microsecond)
	statement := runkey.Statement{Sender: c.sender, Run: from.Run, Request: origin.Request, Creator: origin.Creator, Keeper: from.Number, Made: made,
		Expires: made.Add(time.Duration(request.Seconds) * time.Second), Keys: request.Keys}
	if err := statement.Check(); err != nil {
		return nil, &intake.Fault{Code: intake.CodeMalformed, Message: err.Error()}
	}
	signed, err := runkey.Sign(statement, c.signers...)
	return signed, c.told(from, err)
}

// SignSession says with the seal keys that a key of TLS is this core's. It is for the package session.
func (c *Core) SignSession(s runkey.CoreStatement) ([]byte, error) {
	leave, err := c.enter()
	if err != nil {
		return nil, err
	}
	defer leave()
	return runkey.SignCore(s, c.signers...)
}
