package record

import (
	"cmp"
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"slices"
	"strings"
	"sync"
	"time"
)

// The answers of a [Writer] about a run. Nothing was written.
var (
	ErrNoRun      = errors.New("record: there is no such run")
	ErrRunExists  = errors.New("record: the run is or was there")
	ErrRunStarted = errors.New("record: the run has its start marker")
	ErrNotStarted = errors.New("record: the run has no start marker")
	ErrRunEnded   = errors.New("record: the run has ended")
	ErrRunLives   = errors.New("record: the run has not ended")
	// ErrNotSealed: a seal was asked for and could not be made. The error says why.
	ErrNotSealed = errors.New("record: not sealed")
)

// sealInterval is how many heartbeats of a cluster's run have one seal (section 8.1 of the contract).
const sealInterval = 5

// WriterOptions say where a [Writer] writes and what it gets from outside.
type WriterOptions struct {
	Store Store
	// Keys gives the keys that sign now, ML-DSA-87 first, or the reason why there are none. It is asked
	// before each transaction and answers at once: it does not go and look for a key. Nil: no keys.
	// Without keys the log goes on, and it says that a seal could not be made and why.
	Keys func() ([]Signer, error)
	// Clock gives the time in microseconds since 1970. It may step back: the log then does too. Nil: the
	// clock of the machine.
	Clock func() int64
	// Blobs keeps the parts that do not fit into a record. Nil: there is no store for them, and the
	// record says that its attributes were left out.
	Blobs Blobs
	// Policy is hybrid, or pq. Empty: hybrid.
	Policy SealPolicy
	// SealEvery is how many heartbeats have one seal: 5 on a cluster (0 here), 1 on a Mac.
	SealEvery int64
	// DeviceID names the sender when the log is made, or has to be the one of the log. Empty: the one of
	// the log, or a new one.
	DeviceID string
	// EventID makes the id of an event that has none. Nil: a new UUIDv7 of that time.
	EventID func(ts int64) string
	// Unsealed is told, after the transaction, that a seal was due and not made. Run is empty for the
	// installation log. It must not call the Writer. Nil: only the log says it.
	Unsealed func(run, why string)
}

// Blobs keeps content by its digests.
type Blobs interface {
	// Keep makes the content durable before it returns. The record that names it is written after. A
	// content can stay behind without a record, when the transaction fails.
	Keep(Digest, []byte) error
}

// Writer writes one log: the records of its runs, the installation log and the seals, by the record
// contract. Every method is one transaction. When it returns without an error, what it wrote is
// durable; with an error nothing was written, but for the one case that [Store] names. Several
// goroutines may use one Writer, and several Writers one log.
//
// The Writer has no timer. Its owner calls [Writer.Heartbeat] at the interval that the start marker
// names.
type Writer struct {
	WriterOptions
	device string

	mu sync.Mutex
	// waiting has what this Writer wrote to ended runs while it had no keys.
	waiting map[string]waiting
}

// NewWriter opens a log to write, and gives a new one its sender.
func NewWriter(ctx context.Context, options WriterOptions) (*Writer, error) {
	w := &Writer{WriterOptions: options, device: options.DeviceID, waiting: map[string]waiting{}}
	w.Policy = cmp.Or(w.Policy, PolicyHybrid)
	w.SealEvery = cmp.Or(w.SealEvery, sealInterval)
	if w.Clock == nil {
		w.Clock = func() int64 { return time.Now().UnixMicro() }
	}
	if w.EventID == nil {
		w.EventID = newEventID
	}
	switch {
	case w.Store == nil:
		return nil, errors.New("record: a writer needs a store")
	case !w.Policy.Known() || w.SealEvery < 1:
		return nil, errors.New("record: the policy or the interval of the seals is not known")
	case w.device != "" && !uuid(w.device):
		return nil, errors.New("record: a sender is a lower-case UUID")
	}
	err := w.Store.Update(ctx, func(tx Tx) error {
		have, err := tx.Sender()
		switch {
		case err != nil:
			return err
		case have == "":
			w.device = cmp.Or(w.device, newDeviceID())
			return tx.SetSender(w.device)
		case w.device != "" && w.device != have:
			return fmt.Errorf("record: the log is of the sender %s", Quote(have))
		}
		w.device = have
		return nil
	})
	if err != nil {
		return nil, err
	}
	return w, nil
}

// Sender is the device id that every record and every seal of the log names.
func (w *Writer) Sender() string { return w.device }

func newDeviceID() string { return newUUID(4, nil) }

// newEventID gives a UUIDv7: 48 bits of the time in milliseconds and then chance.
func newEventID(ts int64) string {
	ms := uint64(max(0, ts) / 1000)
	return newUUID(7, []byte{byte(ms >> 40), byte(ms >> 32), byte(ms >> 24), byte(ms >> 16), byte(ms >> 8), byte(ms)})
}

func newUUID(version byte, front []byte) string {
	var id [16]byte
	_, _ = rand.Read(id[:]) // it gives no error: without chance the program ends
	copy(id[:], front)
	id[6], id[8] = version<<4|id[6]&0x0F, 0x80|id[8]&0x3F
	digits := hex.EncodeToString(id[:])
	return strings.Join([]string{digits[:8], digits[8:12], digits[12:16], digits[16:20], digits[20:]}, "-")
}

// Written is a record that is in the log.
type Written struct {
	Seq  int64
	Hash Hash
}

// batch is one transaction on its way.
type batch struct {
	*Writer
	tx  Tx
	now int64
	// signers sign, keys check. Without signers why has the reason.
	signers []Signer
	keys    Keys
	why     string
	// committed is what happens once the transaction is durable.
	committed []func()
}

// update runs f in one transaction. The keys are asked for before it, because their owner can be slow,
// and the clock in it, because the wait for another writer can be long.
func (w *Writer) update(ctx context.Context, f func(*batch) error) error {
	b := &batch{Writer: w, why: "no seal keys are set up"}
	if w.Keys != nil {
		signers, err := w.Keys()
		if b.signers, b.why = signers, ""; err != nil {
			b.signers, b.why = nil, clean(err.Error())
		} else if len(signers) == 0 {
			b.why = "there are no seal keys"
		}
	}
	b.keys = Keys{}
	for _, signer := range b.signers {
		key := signer.Public()
		b.keys[key.ID()] = key
	}
	// What the transaction leaves in memory has to stay in its order as well.
	w.mu.Lock()
	defer w.mu.Unlock()
	err := w.Store.Update(ctx, func(tx Tx) error {
		b.tx, b.now = tx, w.Clock()
		return f(b)
	})
	if err != nil {
		return err
	}
	for _, f := range b.committed {
		f()
	}
	return nil
}

// unsealed tells the owner about a seal that is missing.
func (b *batch) unsealed(run, why string) {
	if b.Unsealed != nil {
		b.committed = append(b.committed, func() { b.Unsealed(run, why) })
	}
}

// clean makes a reason that stays in its record: valid UTF-8, short and not empty.
func clean(reason string) string {
	const most = 300
	return cmp.Or(firstRunes(strings.ToValidUTF8(reason, "\uFFFD"), most), "no reason was given")
}

func hostEvent(kind string, summary string) Event {
	return Event{Kind: kind, Origin: originHostVM, Trust: trustHost, Outcome: "ok",
		Summary: firstRunes(strings.ToValidUTF8(summary, "\uFFFD"), maxSummary)}
}

// add writes the next record of a run. The newest hash is read here, inside the transaction, so the link
// is right whoever wrote before.
func (b *batch) add(run string, e Event) (Written, error) {
	seq, prev, err := b.tx.Head(run)
	if err != nil {
		return Written{}, err
	}
	e.DeviceID, e.RunID, e.Seq, e.Prev = b.device, run, seq+1, prev
	if e.Ts == 0 && e.Kind != kindLoss {
		// The time of a loss is the one of its attributes, also when that is 0.
		e.Ts = b.now
	}
	if e.EventID == "" {
		e.EventID = b.EventID(e.Ts)
	}
	made, err := e.Make(b.Blobs != nil)
	if err != nil {
		return Written{}, err
	}
	for _, moved := range made.Moved {
		if err := b.Blobs.Keep(moved.Digest, moved.Content); err != nil {
			return Written{}, refuse("a part of it was not kept: %w", err)
		}
	}
	return Written{Seq: e.Seq, Hash: made.Hash}, b.tx.AddRecord(run, e.Seq, made.Bytes, made.Hash)
}

// write runs f over a run that is there. When the run had ended, what f wrote gets its late seal in the
// same transaction.
func (w *Writer) write(ctx context.Context, run string, f func(*batch, *RunRow) error) error {
	return w.update(ctx, func(b *batch) error {
		row, there, err := b.tx.Run(run)
		if err != nil || !there {
			return cmp.Or(err, ErrNoRun)
		}
		before := row
		below, _, err := b.tx.Head(run)
		if err != nil {
			return err
		}
		if err := f(b, &row); err != nil {
			return err
		}
		if row != before {
			if err := b.tx.PutRun(row); err != nil {
				return err
			}
		}
		if before.ended() {
			return b.late(run, below+1)
		}
		return nil
	})
}

// one is write for the methods that write one record.
func (w *Writer) one(ctx context.Context, run string, f func(*batch, *RunRow) (Written, error)) (Written, error) {
	var out Written
	err := w.write(ctx, run, func(b *batch, row *RunRow) (err error) {
		out, err = f(b, row)
		return err
	})
	if err != nil {
		return Written{}, err
	}
	return out, nil
}

// NewRun makes room for a run. A run that was deleted or has ended does not come back under its id.
func (w *Writer) NewRun(ctx context.Context, run string) error {
	if !IsRunID(run) {
		return refuse("run_id is not run_ and a ULID")
	}
	return w.update(ctx, func(b *batch) error {
		_, there, err := b.tx.Run(run)
		if err != nil {
			return err
		}
		for _, kind := range []string{entryRunHead, entryTombstone} {
			known, err := some(b.tx.Entries(EntryQuery{Kind: kind, Run: run}))
			if err != nil {
				return err
			}
			there = there || known
		}
		if there {
			return ErrRunExists
		}
		return b.tx.PutRun(RunRow{ID: run})
	})
}

// Append writes events to a run, all or none, in their order. The Writer gives each one its sender, its
// run, its seq, its link and, when they are not there, its time and its id. With an [ErrRefused] error
// one of them cannot be recorded: the act that it stands for must not happen. For something that has
// happened already there is [Writer.Observe].
//
// Markers have methods of their own and are refused here.
func (w *Writer) Append(ctx context.Context, run string, events ...Event) ([]Written, error) {
	return w.append(ctx, run, events, false)
}

// Observe writes events that have happened. In the place of one that cannot be recorded it writes a loss
// that says so.
func (w *Writer) Observe(ctx context.Context, run string, events ...Event) ([]Written, error) {
	return w.append(ctx, run, events, true)
}

func (w *Writer) append(ctx context.Context, run string, events []Event, happened bool) ([]Written, error) {
	var out []Written
	err := w.write(ctx, run, func(b *batch, _ *RunRow) error {
		for i, e := range events {
			written, err := b.fromOutside(run, e)
			if happened && errors.Is(err, ErrRefused) {
				at := e.Ts
				if at < 0 || at > maxWhole || at == 0 {
					at = b.now
				}
				written, err = b.lose(run, Loss{What: "event", Count: 1, FromTs: at, ToTs: at, Reason: err.Error()})
			}
			if err != nil {
				return fmt.Errorf("event %d: %w", i+1, err)
			}
			out = append(out, written)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

func (b *batch) fromOutside(run string, e Event) (Written, error) {
	marker := e.Attrs.Get("marker").kind
	note, _ := e.Attrs.Get("sealUnavailable").Bool()
	switch {
	case e.DeviceID != "" || e.RunID != "" || e.Seq != 0 || !e.Prev.IsZero():
		return Written{}, refuse("the writer gives an event its sender, run, seq and link")
	case e.Trust == trustHost && (e.Kind == kindLifecycle && marker != Absent && marker != Null || e.Kind == kindSystem && note):
		return Written{}, refuse("the writer makes the markers and the notes about seals")
	}
	return b.add(run, e)
}

// lose writes a loss. The times are two readings of a clock that may have stepped back between them.
func (b *batch) lose(run string, l Loss) (Written, error) {
	e := hostEvent(kindLoss, fmt.Sprintf("Records lost: %d %s", l.Count, l.What))
	b.ordered(l).Apply(&e)
	return b.add(run, e)
}

func (b *batch) ordered(l Loss) Loss {
	if l.ToTs == 0 {
		l.ToTs = b.now
	}
	l.FromTs, l.ToTs = max(0, min(l.FromTs, l.ToTs)), max(0, l.FromTs, l.ToTs)
	l.Reason = clean(l.Reason)
	return l
}

// Lose records a loss: in its run, or in the installation log when run is empty or the run is not there
// any more. A loss with no ToTs reaches to now. When the clock stepped back between the two times, the
// loss covers both.
func (w *Writer) Lose(ctx context.Context, run string, l Loss) error {
	err := w.write(ctx, run, func(b *batch, _ *RunRow) error {
		_, err := b.lose(run, l)
		return err
	})
	if !errors.Is(err, ErrNoRun) {
		return err
	}
	return w.update(ctx, func(b *batch) error {
		var e Event
		b.ordered(l).Apply(&e)
		if !e.wholeLoss() {
			return refuse("a loss has its five attributes")
		}
		return b.entry("loss", run, b.now, e.Attrs.Members()...)
	})
}

func markerEvent(attrs Value, summary string, actor *Actor) Event {
	e := hostEvent(kindLifecycle, summary)
	e.Attrs, e.Actor = attrs, actor
	return e
}

// Start writes the start marker. The actor is who asked for the run; the contract wants one always.
func (w *Writer) Start(ctx context.Context, run string, start Start, actor Actor) (Written, error) {
	return w.one(ctx, run, func(b *batch, row *RunRow) (Written, error) {
		switch {
		case row.ended():
			return Written{}, ErrRunEnded
		case row.Started:
			return Written{}, ErrRunStarted
		}
		row.Started, row.StartedAt = true, b.now
		return b.add(run, markerEvent(StartAttrs(start), "Run started", &actor))
	})
}

// Heartbeat says that the run is still there. Every fifth one, or every SealEvery, is sealed with
// everything before it, and so is the installation log.
func (w *Writer) Heartbeat(ctx context.Context, run string) (Written, error) {
	return w.one(ctx, run, func(b *batch, row *RunRow) (Written, error) {
		out, err := b.marker(row, HeartbeatAttrs(), "Run heartbeat")
		if err != nil {
			return out, err
		}
		if row.Beats++; row.Beats < b.SealEvery {
			return out, nil
		}
		if b.why == "" {
			// Without keys the next heartbeat asks again.
			row.Beats = 0
		}
		return out, b.seal(row)
	})
}

// Sleep and Wake say that the machine sleeps and that it woke. The time between them is no gap. A
// cluster has neither.
func (w *Writer) Sleep(ctx context.Context, run string) (Written, error) {
	return w.nap(ctx, run, "sleep")
}

// Wake is the other half of Sleep.
func (w *Writer) Wake(ctx context.Context, run string) (Written, error) {
	return w.nap(ctx, run, "wake")
}

func (w *Writer) nap(ctx context.Context, run, marker string) (Written, error) {
	return w.one(ctx, run, func(b *batch, row *RunRow) (Written, error) {
		return b.marker(row, ObjectValue(Field("marker", TextValue(marker))), "Mac "+marker)
	})
}

// marker writes a marker of a run that goes.
func (b *batch) marker(row *RunRow, attrs Value, summary string) (Written, error) {
	switch {
	case row.ended():
		return Written{}, ErrRunEnded
	case !row.Started:
		return Written{}, ErrNotStarted
	}
	return b.add(row.ID, markerEvent(attrs, summary, nil))
}

// End says how a run ended.
type End struct {
	// State is completed, failed or interrupted.
	State string
	// Reason is one of the run API ([IsEndReason]), or empty.
	Reason string
	// TimeLimit is the same as the Reason time_limit.
	TimeLimit bool
	// Actor is who ended it, or nil when the program ended or failed by itself.
	Actor *Actor
	// Summary for a person. Empty: a text for the state.
	Summary string
	// Failure is the code of the run API for why it failed, and FailureText a sentence for a person. Both, or none.
	Failure, FailureText string
}

// End writes the end marker and the entry run-head, and seals the run and the installation log, all in
// one transaction. A run that failed before it started has an end and no start.
func (w *Writer) End(ctx context.Context, run string, end End) (Written, error) {
	return w.end(ctx, run, end, nil)
}

func (w *Writer) end(ctx context.Context, run string, end End, more []Member) (Written, error) {
	if end.TimeLimit {
		end.Reason = cmp.Or(end.Reason, "time_limit")
	}
	if end.Reason != "" && !IsEndReason(end.Reason) {
		return Written{}, errors.New("record: a run cannot end for this reason")
	}
	return w.one(ctx, run, func(b *batch, row *RunRow) (Written, error) {
		if row.ended() {
			return Written{}, ErrRunEnded
		}
		attrs := endAttrs(end.State, end.Reason)
		if end.Failure != "" {
			attrs = ObjectValue(append(slices.Clone(attrs.Members()),
				Field("failure", TextValue(end.Failure)), Field("failureText", TextValue(end.FailureText)))...)
		}
		if more != nil {
			attrs = ObjectValue(append(slices.Clone(attrs.Members()), more...)...)
		}
		e := markerEvent(attrs, cmp.Or(end.Summary, "Run "+end.State), end.Actor)
		if end.State == "failed" {
			e.Outcome = outcomeError
		}
		out, err := b.add(run, e)
		if err != nil {
			return out, err
		}
		return out, b.end(row, end.State, true)
	})
}

// PlaceEnd writes the end of a run that nobody saw run, on the word of the place, as End does. The marker says so, so that
// nobody takes it for the word of a keeper. A stop is somebody's act, and the place does not say whose.
func (w *Writer) PlaceEnd(ctx context.Context, run string, end End) (Written, error) {
	if end.Actor != nil {
		return Written{}, errors.New("record: the place names no actor")
	}
	said := []Member{Field(closedBy, TextValue(byCore)), Field("basis", TextValue("place"))}
	if end.Reason == "stopped" {
		said = append(said, Field("stoppedBy", TextValue("not known")))
	}
	return w.end(ctx, run, end, said)
}

// Interrupt closes a run whose end nobody saw: it gets no end marker, and a verifier says not-ended. A
// loss says what may be missing, or is nil.
func (w *Writer) Interrupt(ctx context.Context, run string, lost *Loss) error {
	return w.write(ctx, run, func(b *batch, row *RunRow) error {
		if row.ended() {
			return ErrRunEnded
		}
		if lost != nil {
			if _, err := b.lose(run, *lost); err != nil {
				return err
			}
		}
		return b.end(row, "interrupted", false)
	})
}

// end is what an end has beside its marker.
func (b *batch) end(row *RunRow, state string, marked bool) error {
	row.State, row.EndedAt = state, b.now
	members := []Member{Field("runId", TextValue(row.ID)), Field("state", TextValue(state)),
		Field("ended", BoolValue(marked)), Field("endedAt", WholeValue(b.now))}
	if row.Started {
		members = append(members, Field("startedAt", WholeValue(row.StartedAt)))
	}
	claim, err := b.claim(row.ID)
	if err != nil {
		return err
	}
	if err := b.entry(entryRunHead, row.ID, b.now, slices.Concat(members, claim)...); err != nil {
		return err
	}
	return b.seal(row)
}

// claim gives the count of the records and the head claim of a run. The records have no gap, so the
// newest seq is their number; when somebody took one away, a count of the rows would hide it.
func (b *batch) claim(run string) ([]Member, error) {
	seq, head, err := b.tx.Head(run)
	members := []Member{Field("eventCount", WholeValue(seq))}
	if seq > 0 {
		members = append(members, Field("chainHead", TextValue(head.String())), Field("headSeq", WholeValue(seq)))
	}
	return members, err
}
