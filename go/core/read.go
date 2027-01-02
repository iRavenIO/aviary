package core

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"strings"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/record"
	"github.com/iRavenIO/aviary/go/recordsqlite"
)

// This file is for whoever shows the runs to people. It has checked who asks: the core knows no rights.

// reading keeps connections to the log free for the keepers. An export or a check holds one for long, and there are
// mostMade of them at one time. A page holds one for a moment, and there is one at a time.
type reading struct {
	pages  chan struct{}
	checks turns
}

// news tells whoever follows a run that it has changed.
type news struct {
	mu       sync.Mutex
	watchers map[string]map[chan struct{}]bool
}

func (n *news) tell(runs []string) {
	n.mu.Lock()
	defer n.mu.Unlock()
	for _, run := range runs {
		for w := range n.watchers[run] {
			select {
			case w <- struct{}{}:
			default:
			}
		}
	}
}

// Watch gives a channel that hears of new records of a run, and of its removal. Several changes can be one word.
func (c *Core) Watch(run string) (changed <-chan struct{}, stop func()) {
	n, w := &c.news, make(chan struct{}, 1)
	n.mu.Lock()
	defer n.mu.Unlock()
	if n.watchers == nil {
		n.watchers = map[string]map[chan struct{}]bool{}
	}
	if n.watchers[run] == nil {
		n.watchers[run] = map[chan struct{}]bool{}
	}
	n.watchers[run][w] = true
	return w, func() {
		n.mu.Lock()
		defer n.mu.Unlock()
		if delete(n.watchers[run], w); len(n.watchers[run]) == 0 {
			delete(n.watchers, run)
		}
	}
}

// mostPages is how many read the log at one time. With those that make an export or check a run it leaves connections to
// the keepers.
const mostPages = 4

// Removal is what stays of a run whose records were removed.
type Removal struct {
	At time.Time
	// Events and Head are how long the log was, and its newest record.
	Events int64
	Head   Head
	// By and Reason are what the one who removed it said.
	By     record.Actor
	Reason string
}

// Known is what the core knows about a run.
type Known struct {
	// Creator is who created it, by the name that the place gave. Empty: nobody knows it.
	Creator string
	// Resumes is the run whose saved state it goes on from. Empty: none.
	Resumes string
	// Removed is not nil when the records are gone. Then the rest is empty.
	Removed *Removal
	// Sender is whose log has the run, and Older says that it is one from before a restore.
	Sender string
	Older  bool
	Row    record.RunRow
	Head   Head
	// End is how the log says that the run ended. Nil: it has no end.
	End *LogEnd
	// Expired: the files of the run were taken away, after their time or by ResultsRemoved.
	Expired bool
	// ResultsRemoved is not nil when somebody had them removed.
	ResultsRemoved *ResultsRemoval
	// Cut: the run is over its quota.
	Cut bool
	// Standby is since when the program stands still, for its Mac is away. Zero: it does not.
	Standby time.Time
	// Shown is the run as the place showed it last, by [Core.Show]. Nil: it never did.
	Shown []byte
}

// LogEnd is what the last records of a keeper say about the end: the reason of the end marker, in the words of the run
// API, and the exit status or the signal of the program.
type LogEnd struct {
	Reason string
	Exit   *int
	Signal string
	// Code and Message say why a run failed. Empty when it did not, and when an older keeper wrote the end.
	Code, Message string
}

// endRecords is how far back from the head the two records are looked for: a keeper writes them last.
const endRecords = 1000

// standbyRecords is how far back from the head the record of a standby is looked for. Meanwhile hardly more than one record a
// minute is written, and no run is longer than a day.
const standbyRecords = 2000

// standby reads since when the program stands still.
func standby(r record.Reader, run string, head int64) (since time.Time, err error) {
	for one, err := range r.Records(run, max(1, head-standbyRecords)) {
		if err != nil {
			return since, err
		}
		if !bytes.Contains(one.Bytes, []byte(`"note":"standby"`)) {
			continue
		}
		var said struct {
			Kind  string
			Attrs struct{ Note, Step, Since string }
		}
		if json.Unmarshal(one.Bytes, &said) != nil || said.Kind != "system" || said.Attrs.Note != "standby" {
			continue
		}
		since = time.Time{}
		if said.Attrs.Step == "begun" {
			since, _ = time.Parse(time.RFC3339, said.Attrs.Since)
		}
	}
	return since, nil
}

func logEnd(r record.Reader, run string, head int64) (*LogEnd, error) {
	out := &LogEnd{}
	for one, err := range r.Records(run, max(1, head-endRecords)) {
		if err != nil {
			return nil, err
		}
		var said struct {
			Kind  string
			Attrs struct {
				Marker, Reason, ID, Act, Step, Signal string
				Failure, FailureText                  string
				Exit                                  *int
			}
		}
		if json.Unmarshal(one.Bytes, &said) != nil {
			continue
		}
		switch a := said.Attrs; {
		case said.Kind == "lifecycle" && a.Marker == "end":
			out.Reason = strings.ReplaceAll(a.Reason, "-", "_")
			out.Code, out.Message = a.Failure, a.FailureText
		case said.Kind == "process" && a.ID == "main" && a.Act == "exec" && a.Step == "closed":
			out.Exit, out.Signal = a.Exit, a.Signal
		}
	}
	return out, nil
}

// Look says what the core knows about a run. False: it never heard of it.
func (c *Core) Look(ctx context.Context, run string) (out Known, there bool, err error) {
	leave, err := c.enter()
	if err != nil {
		return out, false, err
	}
	defer leave()
	row, there, err := c.state.run(run)
	if err != nil {
		return out, false, err
	}
	if !there || row.going {
		return c.lookRemoved(ctx, run)
	}
	origin, err := c.originText(run)
	if err != nil {
		return out, false, err
	}
	from, err := originOf(origin)
	if err != nil {
		return out, false, err
	}
	if out.Shown, err = c.opened(run, "shown", shownText); err != nil {
		return out, false, err
	}
	out.Creator, out.Resumes = from.Creator, from.Resumes
	out.Sender, out.Older, out.Cut = row.sender, row.sender != c.sender, row.cut
	if _, err := c.state.one("SELECT expired FROM runs WHERE id = ?", []any{run}, &out.Expired); err != nil {
		return out, false, err
	}
	if out.ResultsRemoved, err = c.resultsRemoved(run); err != nil {
		return out, false, err
	}
	err = c.view(ctx, row.sender, func(r record.Reader) (err error) {
		if out.Row, _, err = r.Run(run); err == nil {
			out.Head.Seq, out.Head.Hash, err = r.Head(run)
		}
		if err == nil && out.Row.State != "" {
			out.End, err = logEnd(r, run, out.Head.Seq)
		} else if err == nil && out.Row.Started {
			out.Standby, err = standby(r, run, out.Head.Seq)
		}
		return err
	})
	return out, err == nil, err
}

func (c *Core) lookRemoved(ctx context.Context, run string) (out Known, there bool, err error) {
	var wrapped, wrappedSaid []byte
	if there, err = c.state.one("SELECT origin, said FROM removed WHERE run = ?", []any{run}, &wrapped, &wrappedSaid); err != nil || !there {
		// A run that is just going is not there yet, and will be in a moment.
		return out, false, err
	}
	raw, err := c.wrap.Unwrap(wrapped, removedText(run))
	if err != nil {
		return out, false, errors.Join(errDamaged, err)
	}
	from, err := originOf(raw)
	if err != nil {
		return out, false, err
	}
	said, err := c.wrap.Unwrap(wrappedSaid, saidText(run))
	if err != nil {
		return out, false, errors.Join(errDamaged, err)
	}
	senders, err := c.state.texts("SELECT id FROM senders")
	if err != nil {
		return out, false, err
	}
	for _, sender := range senders {
		err := c.view(ctx, sender, func(r record.Reader) error {
			for entry, err := range r.Entries(record.EntryQuery{Kind: "tombstone", Run: run}) {
				if err != nil {
					return err
				}
				body, err := record.Parse(entry.Body, record.MaxLine)
				if err != nil {
					return err
				}
				gone := Removal{At: time.UnixMicro(entry.Ts).UTC()}
				gone.Events, _ = body.Get("eventCount").Whole()
				gone.Head.Seq, _ = body.Get("headSeq").Whole()
				text, _ := body.Get("chainHead").Text()
				gone.Head.Hash, _ = record.ParseHash(text)
				if digest, _ := body.Get("said").Text(); digest != digestOfSaid(said) {
					return errDamaged
				}
				if gone.By, gone.Reason, err = readSaid(said); err != nil {
					return errors.Join(errDamaged, err)
				}
				out.Removed = &gone
			}
			return nil
		})
		if err != nil {
			return out, false, err
		}
	}
	if out.Removed == nil {
		return out, false, errDamaged
	}
	out.Creator = from.Creator
	return out, true, nil
}

// view reads the log of a sender. It waits for its turn, so that no crowd of readers holds the keepers.
func (c *Core) view(ctx context.Context, sender string, f func(record.Reader) error) error {
	select {
	case c.reading.pages <- struct{}{}:
		defer func() { <-c.reading.pages }()
	case <-ctx.Done():
		return ctx.Err()
	}
	if sender == c.sender {
		return c.log.View(ctx, f)
	}
	if !isSender(sender) {
		return errors.New("core: the sender in the database is no sender")
	}
	store, err := recordsqlite.Open(c.path(dirSenders, sender, fileLog))
	if err != nil {
		return err
	}
	return errors.Join(store.View(ctx, f), store.Close())
}

// Page are records in their order, with the seals over them.
type Page struct {
	Records []record.StoredRecord
	// Seals are canonical bytes, the oldest first. SealedTo is the seq of the newest one, or what was asked with.
	Seals    [][]byte
	SealedTo int64
	Head     int64
	// Ended: the log has the end of the run, and this page has the newest record.
	Ended bool
}

// Read gives records with a higher seq than after, at most so many and so many bytes, but one at least. The seals
// are those with a higher seq than sealed, up to the last record of the page.
func (c *Core) Read(ctx context.Context, run string, after, sealed int64, most int, bytes int) (out Page, err error) {
	leave, err := c.enter()
	if err != nil {
		return out, err
	}
	defer leave()
	row, there, err := c.state.run(run)
	if err != nil {
		return out, err
	}
	if !there || row.going {
		return out, errGone
	}
	out.SealedTo = sealed
	return out, c.view(ctx, row.sender, func(r record.Reader) error {
		known, _, err := r.Run(run)
		if err != nil {
			return err
		}
		if out.Head, _, err = r.Head(run); err != nil {
			return err
		}
		last := after
		for one, err := range r.Records(run, after+1) {
			if err != nil {
				return err
			}
			if len(out.Records) == most || len(out.Records) > 0 && len(one.Bytes) > bytes {
				break
			}
			bytes -= len(one.Bytes)
			out.Records = append(out.Records, one)
			last = one.Seq
		}
		out.Ended = known.State != "" && last >= out.Head
		for seal, err := range r.SealsBetween(run, sealed, last) {
			if err != nil {
				return err
			}
			value, err := record.Parse(seal, record.MaxLine)
			if err != nil {
				return errors.Join(errDamaged, err)
			}
			seq, _ := value.Get("seq").Whole()
			if seq <= sealed || seq > last {
				return errDamaged // what stands beside a seal is not what it claims
			}
			out.Seals = append(out.Seals, seal)
			out.SealedTo = max(out.SealedTo, seq)
		}
		return nil
	})
}

// Check gives the verdict on a run. One check of a run at a time: a second one waits.
func (c *Core) Check(ctx context.Context, run string) (out record.Verdict, err error) {
	leave, err := c.enter()
	if err != nil {
		return out, err
	}
	defer leave()
	row, there, err := c.state.run(run)
	if err != nil {
		return out, err
	}
	if !there || row.going {
		return out, errGone
	}
	done, err := c.reading.checks.wait(ctx, run)
	if err != nil {
		return out, err
	}
	defer done()
	select {
	case c.exports.making <- struct{}{}:
		defer func() { <-c.exports.making }()
	case <-ctx.Done():
		return out, ctx.Err()
	}
	if row.sender == c.sender {
		return c.writer.Check(ctx, run)
	}
	err = c.onCopy(ctx, row, func(w *record.Writer) (err error) {
		out, err = w.Check(ctx, run)
		return err
	})
	return out, err
}

// maxShown is more than a description in the form of the run API has.
const maxShown = 1 << 20

// Show keeps the run as the place shows it, for the time when the place has forgotten it. A run that the core never
// heard of yet is false.
func (c *Core) Show(run string, text []byte) (kept bool, err error) {
	if len(text) > maxShown {
		return false, errors.New("core: the description of the run is too long")
	}
	leave, err := c.enter()
	if err != nil {
		return false, err
	}
	defer leave()
	row, there, err := c.state.run(run)
	if err != nil || !there || row.going {
		return false, err
	}
	key, err := c.keyOf(row)
	if err != nil {
		return false, err
	}
	before, err := c.opened(run, "shown", shownText)
	if err != nil || string(before) == string(text) {
		return err == nil, err
	}
	err = c.state.exec("UPDATE runs SET shown = ? WHERE id = ?", key.Wrap(text, shownText(run)), run)
	c.news.tell([]string{run})
	return err == nil, err
}

// Unfinished is a run of this sender that has no end yet.
type Unfinished struct {
	Run string
	// Heard is when a keeper wrote last, or when the core first heard of the run.
	Heard time.Time
	// Started: the log has the start marker.
	Started bool
}

// Unfinished lists the runs without an end.
func (c *Core) Unfinished(ctx context.Context) ([]Unfinished, error) {
	leave, err := c.enter()
	if err != nil {
		return nil, err
	}
	defer leave()
	var out []Unfinished
	err = c.view(ctx, c.sender, func(r record.Reader) error {
		for row, err := range r.Runs() {
			if err != nil {
				return err
			}
			if row.State == "" {
				out = append(out, Unfinished{Run: row.ID, Started: row.Started})
			}
		}
		return nil
	})
	for i := range out {
		var heard int64
		if _, err := c.state.one("SELECT max(heard, made) FROM runs WHERE id = ?", []any{out[i].Run}, &heard); err != nil {
			return nil, err
		}
		out[i].Heard = time.UnixMicro(heard)
	}
	return out, err
}

// Abandon ends a run that nobody will end: the log says why. One that never started also loses its files, since
// nobody can take them any more.
func (c *Core) Abandon(ctx context.Context, run, why string) error {
	known, there, err := c.Look(ctx, run)
	if err != nil || !there || known.Removed != nil {
		return err
	}
	interrupt := func() error {
		if err := c.Interrupt(ctx, run, why); err != nil && !errors.Is(err, record.ErrRunEnded) {
			return err
		}
		return nil
	}
	if known.Row.Started {
		return interrupt()
	}
	// The keeper is shut out first, so that none of its files can belong to a run that began after all.
	switch err := c.shutOut(context.WithoutCancel(ctx), run); {
	case errors.Is(err, record.ErrRunLives):
		return interrupt()
	case errors.Is(err, record.ErrRunEnded):
		return nil
	case err != nil:
		return err
	}
	if err := c.betweenShutAndEnd(); err != nil {
		return err
	}
	// The files go before the end: a run with an end is looked at by nobody any more, so after a stop between the two they
	// would stay.
	if err := c.removeFiles(ctx, run); err != nil {
		return err
	}
	return interrupt()
}

// originText gives the origin of a run as it is kept.
func (c *Core) originText(run string) ([]byte, error) { return c.opened(run, "origin", originText) }

func removedText(run string) string { return "aviary-store/v1 removed " + run }
