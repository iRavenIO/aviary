package core

import (
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
)

func TestResultsGoAtTheWordOfTheCreator(t *testing.T) {
	p, c, k := expiring(t)
	alice, root := record.Actor{Kind: "person", ID: "alice", VouchedBy: "cluster"}, record.Actor{Kind: "person", ID: "root", VouchedBy: "cluster"}
	if _, _, err := c.RemoveResults(t.Context(), runA, "creator", alice); !errors.Is(err, record.ErrRunLives) {
		t.Fatal("a run that lives:", err)
	}
	k.send(end("completed"))
	gone, files, err := c.RemoveResults(t.Context(), runA, "creator", alice)
	if err != nil || files != 2 || p.kinds(c) != "upload " {
		t.Fatal(files, p.kinds(c), err)
	}
	told := func(c *Core) {
		t.Helper()
		known, _, err := c.Look(t.Context(), runA)
		if r := known.ResultsRemoved; err != nil || !known.Expired || r == nil || r.By != alice || r.Right != "creator" || !r.At.Equal(gone.At) {
			t.Errorf("%+v %v", known, err)
		}
	}
	told(c)
	// A second call changes nothing, whoever makes it.
	again, files, err := c.RemoveResults(t.Context(), runA, "deleterecords", root)
	if err != nil || files != 0 || again != gone {
		t.Error(again, files, err)
	}
	var said []string
	must(0, c.log.View(t.Context(), func(r record.Reader) error {
		for entry, err := range r.Entries(record.EntryQuery{Kind: "results-removed"}) {
			must(0, err)
			said = append(said, string(entry.Body))
			if entry.RunID != nil {
				t.Error("it is an entry of the run")
			}
		}
		return nil
	}))
	if len(said) != 1 || !strings.Contains(said[0], `"authorisedBy":"creator"`) || !strings.Contains(said[0], `"files":2`) || !strings.Contains(said[0], runA) ||
		!strings.Contains(said[0], `"said":"sha384:`) || strings.Contains(said[0], "alice") {
		t.Errorf("the log says %s", said)
	}
	if found, err := c.Check(t.Context(), runA); err != nil || len(found.Faults) != 0 || found.Deleted {
		t.Errorf("%+v %v", found, err)
	}
	// A file that comes late goes with the next count, and the word about the removal stays.
	must(c.PutFile(t.Context(), k.who, intake.FileResult, "late", strings.NewReader("still sent")))
	must(0, c.Expire(t.Context(), time.Minute))
	if p.kinds(c) != "" {
		t.Error(p.kinds(c))
	}
	told(c)
	must(0, c.Close())
	c = p.open()
	told(c)
	// The records can still be deleted.
	must(0, c.Delete(t.Context(), runA, Deletion{Right: "deleterecords", Reason: "asked", Actor: root}))
	if known, _, err := c.Look(t.Context(), runA); err != nil || known.Removed == nil || known.Removed.By != root {
		t.Errorf("%+v %v", known, err)
	}
}

func TestARemovalThatTheLogDoesNotTake(t *testing.T) {
	p, c, k := expiring(t)
	k.send(end("completed"))
	must(0, c.log.Close())
	if _, _, err := c.RemoveResults(t.Context(), runA, "creator", record.Actor{Kind: "person", ID: "alice", VouchedBy: "cluster"}); err == nil {
		t.Fatal("removed without an entry")
	}
	_ = c.Close()
	c = p.open()
	if known, _, err := c.Look(t.Context(), runA); err != nil || known.ResultsRemoved != nil || p.kinds(c) != "upload result state " {
		t.Errorf("%+v %s %v", known, p.kinds(c), err)
	}
	// The days of the place still hold.
	for range 4 {
		must(0, c.Expire(t.Context(), day))
	}
	if known, _, err := c.Look(t.Context(), runA); err != nil || !known.Expired || known.ResultsRemoved != nil {
		t.Errorf("%+v %v", known, err)
	}
}
