package core

import (
	"bytes"
	"fmt"
	"strconv"
	"sync"
	"testing"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
)

func TestManyKeepersAtOnceAndAnEndInTheMiddle(t *testing.T) {
	p := newPlace(t)
	p.options.Now = nil
	c := p.open()
	const runs, rounds = 8, 6
	names := make([]string, runs)
	confirmed := make([]int64, runs)
	var working sync.WaitGroup
	for i := range runs {
		names[i] = "run_01HZ000000000000000000001" + strconv.Itoa(i)
		working.Go(func() {
			who, spool := intake.Keeper{Run: names[i], Number: 1}, fmt.Sprintf("%032x", i)
			if _, err := c.Hello(t.Context(), who, intake.Hello{Spool: spool}); err != nil {
				t.Error(err)
				return
			}
			items := []intake.Item{start(), event("a"), beat()}
			for at := int64(1); ; at += int64(len(items)) {
				content := []byte(fmt.Sprint(i, at))
				if err := c.PutBody(t.Context(), who, digestOf(content), bytes.NewReader(content)); err != nil {
					return
				}
				taken, err := c.Take(t.Context(), who, intake.Batch{Spool: spool, First: at, Items: items})
				if err != nil {
					if intake.IsCode(err, intake.CodeBusy) {
						t.Error(err)
					}
					return
				}
				confirmed[i] = taken.Position
				items = []intake.Item{event("b"), event("c"), event("d")}
				if at == 1 {
					items[2] = beat() // more than a few in one moment are refused
				}
				if i == 0 && at > 3*rounds {
					// One of them sees enough, and the core ends under the others.
					go func() { _ = c.Close() }()
				}
			}
		})
	}
	working.Wait()
	_ = c.Close()
	again := p.open()
	for i, run := range names {
		row, seq, err := again.inLog(t.Context(), run)
		if err != nil || row.ID == "" || seq < confirmed[i] {
			t.Errorf("%s: %d records and %d confirmed, %v", run, seq, confirmed[i], err)
		}
		if verdict, err := again.writer.Check(t.Context(), run); err != nil || !onlyLive(verdict) {
			t.Error(run, verdict.Faults, err)
		}
	}
}

// onlyLive is true for a run whose only fault is that it goes on.
func onlyLive(v record.Verdict) bool {
	return len(v.Faults) == 0 || len(v.Faults) == 1 && v.Faults[0].Kind == "not-ended"
}

func BenchmarkTake(b *testing.B) {
	p := newPlace(b)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	items := make([]intake.Item, 100)
	for i := range items {
		items[i] = event("one of a hundred")
	}
	for b.Loop() {
		k.send(items...)
	}
}
