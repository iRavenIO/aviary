package keeper

import (
	"context"
	"errors"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
	"github.com/iRavenIO/aviary/go/run"
)

func markerOf(id string) run.Record {
	return run.Record{ID: id, Kind: "lifecycle", Actor: &asker, Attrs: map[string]any{"marker": id, "state": "completed", "heartbeatSeconds": int64(30)}}
}

var lossOne = record.Loss{What: "event", Count: 1, FromTs: 1, ToTs: 2, Reason: "a test"}

var beat = run.Record{Kind: "lifecycle", Attrs: map[string]any{"marker": "heartbeat"}}

func mustRecord(t *testing.T, s *store, all ...run.Record) {
	t.Helper()
	for _, r := range all {
		if err := s.Record(context.Background(), r); err != nil {
			t.Fatal(err)
		}
	}
}

// A core that comes back gets everything once and in order, in batches that it takes, with one heartbeat however long
// it was away.
func TestACoreThatComesBack(t *testing.T) {
	t.Parallel()
	s, _, c := testStore(t)
	c.set(func() {
		c.batch = func(b intake.Batch) error {
			marks := 0
			for _, i := range b.Items {
				if i.Kind != intake.ItemEvent {
					marks++
				}
			}
			if marks > intake.MaxMarks || len(b.Items) > intake.MaxItems {
				return &intake.Fault{Code: intake.CodeMalformed}
			}
			return nil
		}
	})
	mustRecord(t, s, markerOf("start"))
	flushed(t, s, c)
	c.set(func() { c.fault = &intake.Fault{Code: intake.CodeBusy} })
	for i := range 30 {
		mustRecord(t, s, beat, run.Record{Kind: "system", Outcome: "ok", Summary: fmt.Sprint(i), Time: time.Now()})
		if i%3 == 0 { // a loss is no event
			if err := s.write("", saved{Type: intake.ItemLoss, Loss: &lossOne}, true); err != nil {
				t.Fatal(err)
			}
		}
	}
	mustRecord(t, s, markerOf("end"))
	c.set(func() { c.fault = errors.New("the connection broke") })
	time.Sleep(10 * time.Millisecond)
	c.set(func() { c.fault = nil })
	text := flushed(t, s, c)
	beats, next := 0, 0
	for _, r := range c.records() {
		if r.Type == intake.ItemHeartbeat {
			beats++
		}
		if r.Kind == "system" {
			if r.Summary != fmt.Sprint(next) {
				t.Fatalf("%s stands where %d must be:\n%s", r.Summary, next, text)
			}
			next++
		}
	}
	if beats != 1 || next != 30 {
		t.Errorf("%d heartbeats and %d records", beats, next)
	}
	if err := s.fault(); err != nil {
		t.Error(err)
	}
}

// What the core says for good ends the run, and its own reason is told.
func TestTheLastWordOfTheCore(t *testing.T) {
	t.Parallel()
	for _, code := range []string{intake.CodeRestored, intake.CodeGone, intake.CodeOldKeeper, intake.CodeOtherSpool} {
		t.Run(code, func(t *testing.T) {
			t.Parallel()
			b := newBench(t, request, &guest{onStart: stays}, nil)
			b.until(run.Running)
			b.core.set(func() { b.core.fault = &intake.Fault{Code: code} })
			mustRecord(t, b.k.store, run.Record{Kind: "system", Outcome: "ok", Time: time.Now()})
			b.ends(run.Interrupted, run.EndKeeperLost)
			if !errors.Is(b.err, ErrCore) || !intake.IsCode(b.err, code) || b.k.Refusal() != code {
				t.Errorf("the reason is %v", b.err)
			}
			if passes(b.k.gateway) || b.k.LogFault() == nil {
				t.Error("packets still pass, or the log is called whole")
			}
		})
	}
}

// A run that the core does not know as new does not start.
func TestARunThatTheCoreHas(t *testing.T) {
	t.Parallel()
	for _, state := range []string{intake.RunLive, intake.RunEnded} {
		g := &guest{onStart: stays}
		b := newBench(t, request, g, func(c *Config) { c.Core.(*standCore).state = state })
		b.over()
		if b.run.State != run.Failed || g.start != nil {
			t.Errorf("%s: the run is %s", state, b.run.State)
		}
	}
}

// A core that knows the run from another keeper refuses the first word. No program starts, and the end names the refusal.
func TestARunThatAnotherKeeperHad(t *testing.T) {
	t.Parallel()
	g := &guest{onStart: stays}
	b := newBench(t, request, g, func(c *Config) { c.Core.(*standCore).fault = &intake.Fault{Code: intake.CodeOtherSpool} })
	b.over()
	end := run.ReportOf(b.run, false, b.k.Refusal())
	if g.start != nil || end.State != run.Failed || end.Failure != "start_failed" || end.Refusal != intake.CodeOtherSpool {
		t.Errorf("%+v %v", end, b.err)
	}
}

// The core says to cut the run off, and lets it go on later.
func TestTheCoreCutsARunOff(t *testing.T) {
	t.Parallel()
	b := newBench(t, request, &guest{onStart: stays}, nil)
	b.until(run.Running)
	note := run.Record{Kind: "system", Outcome: "ok", Time: time.Now()}
	b.core.set(func() { b.core.cut = intake.CutQuota })
	mustRecord(t, b.k.store, note)
	b.until(run.StateCutOff)
	if r, _ := b.k.Driver().Run(); r.CutOff.Reason != run.CutBodyQuota || passes(b.k.gateway) {
		t.Errorf("%+v", r.CutOff)
	}
	b.core.set(func() { b.core.cut = "" })
	mustRecord(t, b.k.store, note)
	b.until(run.Running)
}

// A core that was restored lacks a file, or has an older one. It gets it again before the end of the run.
func TestAFileThatTheCoreLost(t *testing.T) {
	t.Parallel()
	for name, hurt := range map[string]func(*standCore){
		"gone":  func(c *standCore) { delete(c.files, "result/result.json") },
		"older": func(c *standCore) { c.files["result/result.json"] = []byte("old") },
	} {
		s, _, c := testStore(t)
		mustRecord(t, s, markerOf("start"))
		if err := s.SaveResult(context.Background(), run.Result{RunID: "x"}); err != nil {
			t.Fatal(err)
		}
		flushed(t, s, c)
		c.set(func() { hurt(c); c.fault = errors.New("the connection broke") })
		mustRecord(t, s, run.Record{Kind: "system", Outcome: "ok", Time: time.Now()})
		time.Sleep(20 * time.Millisecond)
		c.set(func() { c.fault = nil })
		flushed(t, s, c)
		mustRecord(t, s, markerOf("end"))
		flushed(t, s, c)
		want, _ := os.ReadFile(s.dir + "/result.json")
		if got := string(c.files["result/result.json"]); got != string(want) || c.puts != 2 {
			t.Errorf("%s: the core has %q after %d", name, got, c.puts)
		}
		if err := s.fault(); err != nil {
			t.Error(err)
		}
	}
}

// Without a start marker there is no file at the core, and that holds nothing up.
func TestAFileBeforeTheStart(t *testing.T) {
	t.Parallel()
	s, _, c := testStore(t)
	if err := s.SaveResult(context.Background(), run.Result{}); err != nil {
		t.Fatal(err)
	}
	mustRecord(t, s, run.Record{Kind: "system", Outcome: "ok", Time: time.Now()})
	if text := flushed(t, s, c); strings.Count(text, "\n") != 1 || len(c.files) != 0 {
		t.Errorf("%s %v", text, c.files)
	}
}
