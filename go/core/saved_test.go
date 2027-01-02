package core

import (
	"context"
	"io"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
)

const runLater = "run_01ARYZ6S41TSV4RRFFQ69G5FAZ"

// Only the creator of a run goes on from it, and everybody else hears the same as of a run that is not there.
func TestTheSavedStateOfARun(t *testing.T) {
	p := newPlace(t)
	later := Origin{Created: time.Unix(1, 0), Creator: "alice", Resumes: runA}
	p.options.Origin = func(_ context.Context, run string) (Origin, error) {
		if run == runA {
			return Origin{Created: time.Unix(1, 0), Creator: "alice"}, nil
		}
		return later, nil
	}
	c := p.open()
	first := p.keeper(c, runA, 1, spool1)
	first.send(start())
	must(c.PutFile(t.Context(), first.who, intake.FileState, intake.StateName, strings.NewReader("the conversation")))

	no := func(name, run string) {
		t.Helper()
		k := p.keeper(c, run, 1, spool2)
		_, _, err := c.OpenFile(t.Context(), k.who, intake.FileState, intake.StateName)
		if !intake.IsCode(err, intake.CodeNotFound) || !strings.Contains(err.Error(), errNoState.Message) {
			t.Errorf("%s: %v", name, err)
		}
	}
	no("a run that lives", "run_01ARYZ6S41TSV4RRFFQ69G5FB0")
	first.send(end("completed"))
	later = Origin{Created: time.Unix(1, 0), Creator: "mallory", Resumes: runA}
	no("another person", "run_01ARYZ6S41TSV4RRFFQ69G5FB1")
	later = Origin{Created: time.Unix(1, 0), Creator: "mallory", Resumes: "run_01ARYZ6S41TSV4RRFFQ69G5FC9"}
	no("a run that is not there", "run_01ARYZ6S41TSV4RRFFQ69G5FB2")
	later = Origin{Created: time.Unix(1, 0), Creator: "", Resumes: runA}
	no("nobody knows who", "run_01ARYZ6S41TSV4RRFFQ69G5FB3")
	later = Origin{Created: time.Unix(1, 0), Creator: "alice"}
	no("a run that does not ask for it", "run_01ARYZ6S41TSV4RRFFQ69G5FB4")

	later = Origin{Created: time.Unix(1, 0), Creator: "alice", Resumes: runA}
	k := p.keeper(c, runLater, 1, spool2)
	must(0, c.Close())
	c = p.open() // the core keeps who goes on from whom
	k.core = c
	k.hello()
	_, content, err := c.OpenFile(t.Context(), k.who, intake.FileState, intake.StateName)
	if err != nil {
		t.Fatal(err)
	}
	if got := string(must(io.ReadAll(content))); got != "the conversation" {
		t.Errorf("%q", got)
	}
	must(0, content.Close())
	k.send(start(), end("completed"))
	must(0, c.Delete(t.Context(), runA, Deletion{Right: "deleterecords", Reason: "asked", Actor: record.Actor{Kind: "person", ID: "root", VouchedBy: "cluster"}}))
	if _, _, err := c.OpenFile(t.Context(), k.who, intake.FileState, intake.StateName); !intake.IsCode(err, intake.CodeNotFound) {
		t.Error("after its deletion:", err)
	}
}

// A state that has no room is refused, and the run is not cut off for it.
func TestAStateWithoutRoom(t *testing.T) {
	p := newPlace(t)
	p.options.Quota = stateReserve + 1000
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	if _, err := c.PutFile(t.Context(), k.who, intake.FileState, intake.StateName, strings.NewReader(strings.Repeat("x", 2000))); !intake.IsCode(err, intake.CodeRefused) {
		t.Error(err)
	}
	if taken := k.send(beat()); taken.Cut != "" {
		t.Errorf("cut off: %q", taken.Cut)
	}
}
