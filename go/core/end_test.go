package core

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
)

// A keeper that comes after the end hears how the run ended, in the words of the run API, and the log has the reason.
func TestHowARunEndedIsTold(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	for i, one := range []struct {
		end    record.End
		reason string
		inLog  string
	}{
		{record.End{State: "interrupted", Reason: "keeper_lost"}, "keeper_lost", "keeper-lost"},
		{record.End{State: "interrupted", TimeLimit: true}, "time_limit", "time-limit"},
		{record.End{State: "failed", Reason: "not_supplied"}, "not_supplied", "not-supplied"},
		{record.End{State: "completed", Reason: "paused"}, "paused", "paused"},
	} {
		run := []string{runA, runB, "run_01HZ0000000000000000000002", "run_01HZ0000000000000000000003"}[i]
		k := p.keeper(c, run, 1, spool1)
		k.hello()
		k.send(start(), intake.Item{Kind: intake.ItemEnd, End: one.end})
		if w := p.keeper(c, run, 2, spool2).hello(); w.State != intake.RunEnded || w.EndState != one.end.State || w.EndReason != one.reason {
			t.Errorf("%+v", w)
		}
		all := records(t, c, run)
		if text, _ := all[len(all)-1].Get("attrs").Get("reason").Text(); text != one.inLog {
			t.Error("the log says", text)
		}
	}
}

func TestAnEndForAReasonThatNobodyKnows(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.hello()
	k.send(start())
	if _, err := k.batch(2, intake.Item{Kind: intake.ItemEnd, End: record.End{State: "failed", Reason: "I felt like it"}}); err == nil {
		t.Error("it was taken")
	}
	if w := k.hello(); w.State != intake.RunLive {
		t.Errorf("%+v", w)
	}
}

// What stands beside the tombstone counts only when it is what the tombstone has the digest of.
func TestWhoRemovedARunCannotBeChanged(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	for _, run := range []string{runA, runB} {
		p.keeper(c, run, 1, spool1).send(start(), end("completed"))
		must(0, c.Delete(t.Context(), run, Deletion{Right: "r", Reason: "the same", Actor: person}))
	}
	digest := func(run string) (out string) {
		must(0, c.log.View(t.Context(), func(r record.Reader) error {
			for entry, err := range r.Entries(record.EntryQuery{Kind: "tombstone", Run: run}) {
				out, _ = must(record.Parse(entry.Body, record.MaxLine)).Get("said").Text()
				must(0, err)
			}
			return nil
		}))
		return out
	}
	if a, b := digest(runA), digest(runB); a == "" || a == b {
		t.Error("two removals by one person for one reason look the same", a, b)
	}
	other := []byte(`{"actor":{"id":"mallory","kind":"person","vouched_by":"cluster"},"reason":"x","salt":""}`)
	must(0, c.state.exec("UPDATE removed SET said = ? WHERE run = ?", c.wrap.Wrap(other, saidText(runA)), runA))
	if known, _, err := c.Look(t.Context(), runA); err == nil {
		t.Errorf("%+v", known.Removed)
	}
}

// The files of a run that never started go before it gets its end: with an end nobody looks at it again.
func TestAnAbandonedRunIsFinishedLater(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	p.keeper(c, runA, 1, spool1).hello()
	must(c.Put(t.Context(), runA, intake.FileUpload, "in", strings.NewReader("a secret")))
	must(0, c.state.exec("CREATE TRIGGER broken BEFORE DELETE ON objects BEGIN SELECT RAISE(ABORT, 'broken'); END"))
	if err := c.Abandon(t.Context(), runA, "not_started"); err == nil {
		t.Fatal("the files could not be removed, and nobody said so")
	}
	if open := must(c.Unfinished(t.Context())); len(open) != 1 {
		t.Fatal("it is forgotten, and its files are there")
	}
	must(0, c.state.exec("DROP TRIGGER broken"))
	must(0, c.Abandon(t.Context(), runA, "not_started"))
	if files := must(c.List(t.Context(), runA)); len(files) != 0 || len(must(c.Unfinished(t.Context()))) != 0 {
		t.Error(files)
	}
}

// Several read at one time, so one that reads slowly holds nobody up.
func TestReadersDoNotWaitForEachOther(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	p.keeper(c, runA, 1, spool1).send(start())
	must(0, c.view(t.Context(), c.sender, func(record.Reader) error {
		ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
		defer cancel()
		_, err := c.Read(ctx, runA, 0, 0, 10, 1<<20)
		return err
	}))
}

// The keepers are shut out before anything of the run is removed or written. A core that stops there writes the end when
// it is back, and in between no keeper gets a word in, so no start can come.
func TestAStopBetweenTheKeepersAndTheEnd(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	stop := errors.New("the core stops here")
	c.between = func() error {
		if _, err := c.Take(t.Context(), k.who, intake.Batch{Spool: spool1, First: 1, Items: []intake.Item{start()}}); err == nil {
			t.Error("a start came in between")
		}
		return stop
	}
	ended := record.End{State: "failed", Reason: "not_started"}
	if err := c.NeverBegan(t.Context(), runA, ended); !errors.Is(err, stop) {
		t.Fatal(err)
	}
	must(0, c.Close())
	c = p.open()
	if _, err := c.Hello(t.Context(), k.who, intake.Hello{Spool: spool1}); err == nil {
		t.Error("the keeper is heard after the stop")
	}
	must(0, c.NeverBegan(t.Context(), runA, ended))
	if v := must(c.Check(t.Context(), runA)); len(v.Faults) != 0 || !v.ClosedByCore {
		t.Errorf("%+v", v.Faults)
	}
}

// Since when a run stands still is read out of its log, and only while it goes on.
func TestARunThatStandsStill(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.hello()
	said := func(step, since string) intake.Item {
		attrs := []record.Member{record.Field("note", record.TextValue("standby")), record.Field("step", record.TextValue(step))}
		if since != "" {
			attrs = append(attrs, record.Field("since", record.TextValue(since)))
		}
		return intake.Item{Kind: intake.ItemEvent, Event: record.Event{Kind: "system", Origin: "host.vm", Trust: "host", Outcome: "ok",
			Summary: "The program " + step, Ts: 1_798_859_045_000_000, Attrs: record.ObjectValue(attrs...)}}
	}
	is := func(want string) {
		t.Helper()
		known, there, err := c.Look(context.Background(), runA)
		if err != nil || !there {
			t.Fatal(there, err)
		}
		if got := known.Standby; want == "" && !got.IsZero() || want != "" && got.Format(time.RFC3339) != want {
			t.Errorf("%v and not %q", got, want)
		}
	}
	const since = "2027-01-02T10:00:00Z"
	k.send(start(), beat())
	is("")
	k.send(said("begun", since), beat(), beat())
	is(since)
	k.send(said("over", ""))
	is("")
	k.send(said("begun", since), end("interrupted"))
	is("")
}
