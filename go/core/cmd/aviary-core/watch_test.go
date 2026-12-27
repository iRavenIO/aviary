package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core"
	"github.com/iRavenIO/aviary/go/core/cluster"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
)

// Only a run that is gone for certain, and for a while, is ended.
func TestARunWithoutAnObject(t *testing.T) {
	outside, now := t.TempDir(), time.Now()
	keys := must(core.MakeFileKeys(outside))
	c := must(core.Open(t.Context(), core.Options{Dir: filepath.Join(t.TempDir(), "volume"), Keys: keys, StoreKey: keys,
		Marks: core.FileMarks(filepath.Join(outside, "mark")), Reserve: 1 << 16, Now: func() time.Time { return now }}))
	defer func() { _ = c.Close() }()
	from := intake.Keeper{Run: run1, Number: 1}
	must(c.Hello(t.Context(), from, intake.Hello{Spool: "abababababababababababababababab"}))
	w := newWatcher(c, slog.New(slog.DiscardHandler))
	w.now = func() time.Time { return now }
	ended := func() bool {
		known, _, err := c.Look(t.Context(), run1)
		return must(known, err).Row.State != ""
	}
	there := cluster.Listing{Runs: map[string]cluster.Run{run1: {ID: run1, Shown: []byte(`{"title":"mine"}`)}}}
	none := cluster.Listing{}
	for i, step := range []struct {
		after time.Duration
		place cluster.Listing
		ended bool
	}{
		{0, there, false}, {time.Hour, there, false},
		{0, none, false}, {4 * time.Minute, none, false},
		{0, there, false}, // it was away for a moment
		{2 * time.Minute, none, false}, {4 * time.Minute, none, false},
		{2 * time.Minute, cluster.Listing{Unread: []string{"run-u1"}}, false},
		{time.Hour, cluster.Listing{Twice: []string{run1}}, false},
		{time.Hour, none, false}, {4 * time.Minute, none, false},
		{2 * time.Minute, cluster.Listing{Doubtful: true}, false}, {time.Hour, cluster.Listing{Doubtful: true}, false},
		{0, none, false}, {4 * time.Minute, none, false},
		{2 * time.Minute, none, true}, {time.Hour, none, true},
	} {
		now = now.Add(step.after)
		if w.look(t.Context(), step.place); ended() != step.ended {
			t.Fatal("step", i, "ended:", !step.ended)
		}
	}
	// Another one started. Its object is there, and the operator says that it is over.
	run2 := run1[:len(run1)-1] + "1"
	from.Run = run2
	must(c.Hello(t.Context(), from, intake.Hello{Spool: "abababababababababababababababab"}))
	must(c.Take(t.Context(), from, intake.Batch{Spool: "abababababababababababababababab", First: 1, Items: []intake.Item{start()}}))
	says := func(id, state string) cluster.Listing {
		return cluster.Listing{Runs: map[string]cluster.Run{run2: {ID: run2, Shown: fmt.Appendf(nil, `{"id":%q,"state":%q}`, id, state)}}}
	}
	for i, step := range []struct {
		after time.Duration
		place cluster.Listing
		ended bool
	}{
		{0, says(run2, "running"), false}, {time.Hour, says(run2, "running"), false}, {time.Hour, says(run2, "ending"), false},
		{time.Hour, says(run1, "interrupted"), false}, {time.Hour, says(run1, "interrupted"), false},
		{0, says(run2, "interrupted"), false}, {4 * time.Minute, says(run2, "interrupted"), false},
		{2 * time.Minute, says(run2, "interrupted"), true},
	} {
		now = now.Add(step.after)
		w.look(t.Context(), step.place)
		if known, _, err := c.Look(t.Context(), run2); must(known, err).Row.State != "" != step.ended {
			t.Fatal("step", i, "ended:", !step.ended)
		}
	}
	page := must(c.Read(t.Context(), run2, 0, 0, 100, 1<<20))
	if last := string(page.Records[len(page.Records)-1].Bytes); !strings.Contains(last, "keeper_lost") || !page.Ended || page.SealedTo != page.Head {
		t.Errorf("the log does not say why it is closed, or no seal covers it: %s", last)
	}
	if known, _, err := c.Look(t.Context(), run1); err != nil || string(known.Shown) != `{"title":"mine"}` {
		t.Errorf("%s %v", known.Shown, err)
	}
	w.look(t.Context(), none)
	if len(w.missed)+len(w.shown) != 0 {
		t.Error("the watcher remembers a run that is over", w.missed, w.shown)
	}
}

// Two runs vanish at one moment with all the rest: that can be the place and not the runs. And a run whose keeper wrote a
// moment ago lives, whatever the place says.
func TestAnEmptyPlaceAndAKeeperThatWrites(t *testing.T) {
	outside, now := t.TempDir(), time.Now()
	keys := must(core.MakeFileKeys(outside))
	c := must(core.Open(t.Context(), core.Options{Dir: filepath.Join(t.TempDir(), "volume"), Keys: keys, StoreKey: keys,
		Marks: core.FileMarks(filepath.Join(outside, "mark")), Reserve: 1 << 16, Now: func() time.Time { return now }}))
	defer func() { _ = c.Close() }()
	run2, spool := run1[:len(run1)-1]+"1", "abababababababababababababababab"
	for _, id := range []string{run1, run2} {
		must(c.Hello(t.Context(), intake.Keeper{Run: id, Number: 1}, intake.Hello{Spool: spool}))
		must(c.Take(t.Context(), intake.Keeper{Run: id, Number: 1}, intake.Batch{Spool: spool, First: 1, Items: []intake.Item{start()}}))
	}
	w := newWatcher(c, slog.New(slog.DiscardHandler))
	w.now = func() time.Time { return now }
	open := func() int { return len(must(c.Unfinished(t.Context()))) }
	look := func(after time.Duration, l cluster.Listing, want int) {
		t.Helper()
		now = now.Add(after)
		if w.look(t.Context(), l); open() != want {
			t.Fatal(open(), "runs have no end, and not", want)
		}
	}
	look(0, cluster.Listing{}, 2)
	look(50*time.Minute, cluster.Listing{}, 2)
	// The place comes back with one run. The others may follow, and each gets its time anew.
	other := cluster.Listing{Runs: map[string]cluster.Run{"run_01HZ0000000000000000000009": {}}}
	look(5*time.Second, other, 2)
	look(4*time.Minute, other, 2)
	// The keeper of the second one writes on.
	must(c.Take(t.Context(), intake.Keeper{Run: run2, Number: 1}, intake.Batch{Spool: spool, First: 2, Items: []intake.Item{{Kind: intake.ItemHeartbeat}}}))
	look(time.Minute, other, 1)
	if known, _, err := c.Look(t.Context(), run2); must(known, err).Row.State != "" {
		t.Error("a run whose keeper writes was ended")
	}
	look(5*time.Minute, other, 0)
}

// A keeper that could not start has said nothing, so the core has no row of its run. On the place's word the run gets one,
// and after the time its end. A run that the place shows as running, or as one that began, gets neither.
func TestARunThatNeverBegan(t *testing.T) {
	outside, now := t.TempDir(), time.Now()
	keys := must(core.MakeFileKeys(outside))
	c := must(core.Open(t.Context(), core.Options{Dir: filepath.Join(t.TempDir(), "volume"), Keys: keys, StoreKey: keys,
		Marks: core.FileMarks(filepath.Join(outside, "mark")), Reserve: 1 << 16, Now: func() time.Time { return now }}))
	defer func() { _ = c.Close() }()
	w := newWatcher(c, slog.New(slog.DiscardHandler))
	w.now = func() time.Time { return now }
	const why = "The program of the run could not be started."
	listing := func(rest string) cluster.Listing {
		return cluster.Listing{Runs: map[string]cluster.Run{run1: {ID: run1, KeeperWholeEnd: true, Shown: fmt.Appendf(nil, `{"id":%q,%s}`, run1, rest)}}}
	}
	for _, alive := range []string{
		`"state":"running"`, `"state":"preparing"`,
		`"state":"failed","end":{"reason":"machine_lost"}`, `"state":"running","end":{"reason":"not_started"}`,
	} {
		for range 2 {
			w.look(t.Context(), listing(alive))
			now = now.Add(time.Hour)
		}
		if _, there, err := c.Look(t.Context(), run1); err != nil || there {
			t.Fatalf("%s: the core has the run: %v", alive, err)
		}
	}
	// A machine that runs as root is shown as started as soon as its keeper has the files. The keeper's word counts.
	failed := listing(`"state":"failed","started_at":"2026-12-26T10:00:00.000Z","end":{"reason":"not_started"},"failure":{"code":"start_failed","message":"` + why + `"}`)
	unsaid := listing(`"state":"failed","end":{"reason":"not_started"}`)
	one := unsaid.Runs[run1]
	one.KeeperWholeEnd = false
	unsaid.Runs[run1] = one
	for range 2 {
		w.look(t.Context(), unsaid)
		now = now.Add(time.Hour)
	}
	if _, there, err := c.Look(t.Context(), run1); err != nil || there {
		t.Fatalf("an end that is not the keeper's word: the core has the run: %v", err)
	}
	w.look(t.Context(), failed)
	if known, there, err := c.Look(t.Context(), run1); err != nil || !there || known.Row.State != "" {
		t.Fatalf("%v %+v", err, known.Row)
	}
	now = now.Add(6 * time.Minute)
	w.look(t.Context(), failed)
	w.look(t.Context(), failed)
	page := must(c.Read(t.Context(), run1, 0, 0, 100, 1<<20))
	last := string(page.Records[len(page.Records)-1].Bytes)
	if !page.Ended || page.SealedTo != page.Head || !strings.Contains(last, "not-started") || !strings.Contains(last, why) {
		t.Errorf("the log does not say why: %s", last)
	}
	// The keeper that comes late has no say.
	from := intake.Keeper{Run: run1, Number: 1}
	if _, err := c.Hello(t.Context(), from, intake.Hello{Spool: "abababababababababababababababab"}); err == nil {
		t.Error("a late keeper is heard")
	}
	if _, err := c.Take(t.Context(), from, intake.Batch{Spool: "abababababababababababababababab", First: 1, Items: []intake.Item{start()}}); err == nil {
		t.Error("a late keeper adds to the log")
	}
}

// A keeper said hello and its start never came. The place says that the run was stopped, and not that the keeper's log is
// whole: nobody knows whether the program ran, so the log gets its loss and no end marker.
func TestAKeeperThatSaidHelloIsNotTakenForNeverBegun(t *testing.T) {
	now := time.Now()
	c := opened(t, core.Options{Now: func() time.Time { return now }})
	from := intake.Keeper{Run: run1, Number: 1}
	must(c.Hello(t.Context(), from, intake.Hello{Spool: spool}))
	w := newWatcher(c, slog.New(slog.DiscardHandler))
	w.now = func() time.Time { return now }
	stopped := cluster.Listing{Runs: map[string]cluster.Run{run1: {ID: run1, Shown: fmt.Appendf(nil, `{"id":%q,"state":"interrupted","end":{"reason":"stopped"}}`, run1)}}}
	for range 3 {
		now = now.Add(6 * time.Minute)
		w.look(t.Context(), stopped)
	}
	known, _, err := c.Look(t.Context(), run1)
	verdict := must(c.Check(t.Context(), run1))
	if err != nil || known.Row.State != "interrupted" || verdict.ClosedByCore || len(verdict.Faults) != 1 || verdict.Faults[0].Kind != record.FaultNotEnded {
		t.Errorf("%v %+v %+v", err, known.Row, verdict.Faults)
	}
}

// A run ran and was stopped, and the core was restored from a backup older than it. The keeper says `stopped` with a whole
// log. The start time says that the program ran, so the core writes no end of its own: a run that it does not know stays
// unknown, and one whose start it lost gets its loss and `not-ended`.
func TestARestoredCoreDoesNotSignThatAStoppedRunNeverBegan(t *testing.T) {
	now := time.Now()
	c := opened(t, core.Options{Now: func() time.Time { return now }})
	other := run1[:len(run1)-1] + "1"
	must(c.Hello(t.Context(), intake.Keeper{Run: other, Number: 1}, intake.Hello{Spool: spool}))
	w := newWatcher(c, slog.New(slog.DiscardHandler))
	w.now = func() time.Time { return now }
	place := cluster.Listing{Runs: map[string]cluster.Run{}}
	for _, id := range []string{run1, other} {
		place.Runs[id] = cluster.Run{ID: id, KeeperWholeEnd: true, Shown: fmt.Appendf(nil,
			`{"id":%q,"state":"interrupted","started_at":"2026-12-26T10:00:00.000Z","end":{"reason":"stopped"}}`, id)}
	}
	for range 3 {
		w.look(t.Context(), place)
		now = now.Add(6 * time.Minute)
	}
	if _, there, err := c.Look(t.Context(), run1); err != nil || there {
		t.Errorf("a run that the core does not know was made: %v", err)
	}
	verdict := must(c.Check(t.Context(), other))
	if verdict.ClosedByCore || len(verdict.Faults) != 1 || verdict.Faults[0].Kind != record.FaultNotEnded {
		t.Errorf("%+v", verdict.Faults)
	}
}

// A run that the core refuses for good is asked about once.
func TestARefusedRunIsNotAskedForAgain(t *testing.T) {
	asked := 0
	c := opened(t, core.Options{Origin: func(context.Context, string) (core.Origin, error) {
		asked++
		return core.Origin{}, &intake.Fault{Code: intake.CodeRefused, Message: "made before the place was trusted"}
	}})
	w := newWatcher(c, slog.New(slog.DiscardHandler))
	old := cluster.Listing{Runs: map[string]cluster.Run{run1: {ID: run1, KeeperWholeEnd: true, Shown: fmt.Appendf(nil, `{"id":%q,"state":"failed","end":{"reason":"not_started"}}`, run1)}}}
	for range 3 {
		w.look(t.Context(), old)
	}
	if asked != 1 {
		t.Errorf("asked %d times", asked)
	}
}

// A run whose log has the start cannot be closed as one that never began, and a closed one gets no second end.
func TestOnlyARunThatNeverBeganIsClosedSo(t *testing.T) {
	c := opened(t, core.Options{})
	end := record.End{State: "failed", Reason: "not_started"}
	from := intake.Keeper{Run: run1, Number: 1}
	must(c.Hello(t.Context(), from, intake.Hello{Spool: spool}))
	must(c.Take(t.Context(), from, intake.Batch{Spool: spool, First: 1, Items: []intake.Item{start()}}))
	if err := c.NeverBegan(t.Context(), run1, end); !errors.Is(err, record.ErrRunLives) {
		t.Fatal(err)
	}
	other := run1[:len(run1)-1] + "1"
	if err := c.Hear(t.Context(), other); err != nil {
		t.Fatal(err)
	}
	if err := c.NeverBegan(t.Context(), other, end); err != nil {
		t.Fatal(err)
	}
	if err := c.NeverBegan(t.Context(), other, end); !errors.Is(err, record.ErrRunEnded) {
		t.Error(err)
	}
}

// From the run.json that the operator writes (its test holds the file to it) to a log that verifies.
func TestFromTheOperatorsWordToAVerifiedLog(t *testing.T) {
	text := must(os.ReadFile("testdata/never-began-run.json"))
	var about struct {
		ID        string    `json:"id"`
		UID       string    `json:"uid"`
		CreatedAt time.Time `json:"created_at"`
	}
	if err := json.Unmarshal(text, &about); err != nil {
		t.Fatal(err)
	}
	now := about.CreatedAt.Add(time.Minute)
	clock := func() time.Time { return now }
	place := fixedPlace{Marks: core.FileMarks(filepath.Join(t.TempDir(), "place")), raw: cluster.Raw{Maps: map[string]map[string]string{
		"place":            {"trusted_since": about.CreatedAt.Add(-time.Hour).Format(time.RFC3339)},
		"run-" + about.UID: {"run.json": string(text)},
	}}}
	d := cluster.NewDirectory(place, clock, nil)
	c := opened(t, core.Options{Now: clock, Origin: d.Origin})
	w := newWatcher(c, slog.New(slog.DiscardHandler))
	w.now = clock
	for range 3 {
		w.look(t.Context(), must(d.Runs(t.Context())))
		now = now.Add(6 * time.Minute)
	}
	known, _, err := c.Look(t.Context(), about.ID)
	if err != nil || known.Row.State != "failed" {
		t.Fatalf("%v %+v", err, known.Row)
	}
	if v := must(c.Check(t.Context(), about.ID)); len(v.Faults) != 0 || !v.ClosedByCore {
		t.Errorf("%+v", v.Faults)
	}
}

type fixedPlace struct {
	core.Marks
	raw cluster.Raw
}

func (fixedPlace) Publish(context.Context, []record.PublicKey) error { return nil }
func (p fixedPlace) Read(context.Context) (cluster.Raw, error)       { return p.raw, nil }

const spool = "abababababababababababababababab"

// opened gives a core of the test on a volume of its own.
func opened(t *testing.T, options core.Options) *core.Core {
	t.Helper()
	outside := t.TempDir()
	keys := must(core.MakeFileKeys(outside))
	options.Dir, options.Keys, options.StoreKey = filepath.Join(t.TempDir(), "volume"), keys, keys
	options.Marks, options.Reserve = core.FileMarks(filepath.Join(outside, "mark")), 1<<16
	c := must(core.Open(t.Context(), options))
	t.Cleanup(func() { _ = c.Close() })
	return c
}
