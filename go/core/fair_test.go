package core

import (
	"errors"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
)

// One run sends as much as one request can hold. Another one has one item, and must not wait for all of it.
func TestALargeBatchDoesNotHoldTheOtherRuns(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	greedy, other := p.keeper(c, runA, 1, spool1), p.keeper(c, runB, 1, spool2)
	greedy.send(start())
	other.send(start())
	items := make([]intake.Item, intake.MaxItems)
	for i := range items {
		items[i] = event("one of a thousand")
	}
	var once sync.Once
	taken := make(chan error, 1)
	c.after = func() {
		once.Do(func() {
			go func() { _, err := other.batch(2, event("one")); taken <- err }()
			must(0, waitFor(func() error {
				c.turns.mu.Lock()
				defer c.turns.mu.Unlock()
				if c.turns.runs[runB] == nil {
					return errors.New("the other one has not come")
				}
				return nil
			}))
		})
		time.Sleep(20 * time.Millisecond) // the other one stands before the door now
	}
	if _, err := greedy.batch(2, items...); err != nil {
		t.Fatal(err)
	}
	must(0, <-taken)
	last := func(run string) int64 {
		page := must(c.Read(t.Context(), run, 0, 0, 2000, 1<<30))
		ts, _ := must(record.Parse(page.Records[len(page.Records)-1].Bytes, record.MaxLine)).Get("ts").Whole()
		return ts
	}
	// The clock of the test goes on with each question for the time.
	if last(runB) > last(runA) {
		t.Error("the other run came after all of the large batch")
	}
}

func TestABatchWithManyMarkersIsRefused(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	for name, item := range map[string]intake.Item{"heartbeats": beat(),
		"losses": {Kind: intake.ItemLoss, Loss: &record.Loss{What: "events", Count: 1, Reason: "lost"}}} {
		items := make([]intake.Item, 9)
		for i := range items {
			items[i] = item
		}
		if _, err := k.batch(k.at+1, items...); !intake.IsCode(err, intake.CodeMalformed) {
			t.Errorf("9 %s: %v", name, err)
		}
	}
	if got := summaries(t, c, runA); got != "Run started" {
		t.Error(got)
	}
}

// A heartbeat costs a record, a commit and now and then two seals. They come at the interval or not at all.
func TestHeartbeatsComeAtTheirInterval(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start()) // every 60 seconds
	taken := 0
	for range 20 {
		if _, err := k.batch(k.at+1, beat()); err == nil {
			k.at++
			taken++
		} else if !intake.IsCode(err, intake.CodeBusy) {
			t.Fatal(err)
		}
	}
	if taken < 2 || taken > 4 {
		t.Errorf("%d of 20 heartbeats in one moment were written", taken)
	}
	k.beats(30)
	// A new start of the core does not forget the interval.
	must(0, c.Close())
	c = p.open()
	k.core = c
	k.hello()
	for range 4 {
		_, err := k.batch(k.at+1, beat())
		if err == nil {
			k.at++
			continue
		}
		if !intake.IsCode(err, intake.CodeBusy) {
			t.Fatal(err)
		}
	}
	if _, err := k.batch(k.at+1, beat()); !intake.IsCode(err, intake.CodeBusy) {
		t.Error("the fifth one in a moment was written", err)
	}
	// A batch that is refused for its heartbeat still leaves what stood before it.
	before := k.at
	if _, err := k.batch(k.at+1, event("before it"), beat()); !intake.IsCode(err, intake.CodeBusy) {
		t.Error(err)
	} else {
		var fault *intake.Fault
		if errors.As(err, &fault); fault.Position != before+1 {
			t.Errorf("the position is %d and not %d", fault.Position, before+1)
		}
	}
}

// What stands together in a batch is written together, and a wrong item takes nothing with it but itself.
func TestAWrongItemTakesNothingWithIt(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	steps := 0
	c.after = func() { steps++ }
	k.send(start(), event("a"), event("b"), beat())
	if steps != 2 {
		t.Errorf("%d transactions for a start, and two events with a heartbeat", steps)
	}
	_, err := k.batch(5, event("c"), event("d"), start())
	var fault *intake.Fault
	if !errors.As(err, &fault) || fault.Code != intake.CodeRefused || fault.Position != 6 {
		t.Fatal(err)
	}
	if got := summaries(t, c, runA); !strings.HasSuffix(got, "|c|d") || strings.Count(got, "started") != 1 {
		t.Error(got)
	}
	if !onlyLive(good(t, c, runA)) {
		t.Error("the log has a fault")
	}
}

// A small body costs a block of the disk and a row, and the quota has to say so.
func TestSmallBodiesCostWhatTheyTake(t *testing.T) {
	p := newPlace(t)
	p.options.Quota = 1 << 20
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	before := k.hello().Used
	k.body([]byte("x"))
	if took := k.hello().Used - before; took < 4096 {
		t.Errorf("a body of one byte costs %d bytes", took)
	}
	kept := 0
	for i := range 1000 {
		if err := c.PutBody(t.Context(), k.who, digestOf([]byte{1, byte(i), byte(i >> 8)}), strings.NewReader(string([]byte{1, byte(i), byte(i >> 8)}))); err != nil {
			break
		}
		kept++
	}
	if kept > 256 {
		t.Errorf("%d files on a quota of 1 MiB", kept)
	}
	// What was counted is given back whole.
	p.put(c, runB, intake.FileState, "s", []byte("x"))
	must(0, c.Remove(t.Context(), runB, intake.FileState, "s"))
	if row, _, _ := c.state.run(runB); row.used != 0 {
		t.Errorf("%d bytes are left of nothing", row.used)
	}
}

// Seals and entries lie on the same disk as records.
func TestSealsCount(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	before := k.hello().Used
	k.send(end("completed"))
	// Two seals, each with a signature of 4627 bytes in base64.
	if took := k.hello().Used - before; took < 2*6000 {
		t.Errorf("an end with its seals costs %d bytes", took)
	}
}
