package core

import (
	"bytes"
	"context"
	"crypto/sha512"
	"encoding/hex"
	"io"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
)

func TestReadingInPages(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	k.beats(5)
	k.send(event("one"), event("two"), end("completed"))
	var got strings.Builder
	var seals int
	at, sealed := int64(0), int64(0)
	for range 100 {
		page := must(c.Read(t.Context(), runA, at, sealed, 2, 1<<20))
		if len(page.Records) > 2 {
			t.Error("a page has", len(page.Records), "records")
		}
		for _, one := range page.Records {
			if one.Seq != at+1 {
				t.Error("a hole before", one.Seq)
			}
			at = one.Seq
			got.Write(one.Bytes)
		}
		for _, seal := range page.Seals {
			seq, _ := must(record.Parse(seal, record.MaxLine)).Get("seq").Whole()
			if seq <= sealed || seq > at {
				t.Errorf("a seal at %d comes between %d and %d", seq, sealed, at)
			}
			sealed = seq
			seals++
		}
		if sealed != page.SealedTo {
			t.Error("sealed", sealed, page.SealedTo)
		}
		if page.Ended {
			break
		}
	}
	if at != 9 || seals != 2 {
		t.Error("records", at, "seals", seals)
	}
	// One record comes also when it alone has more bytes than asked for.
	if page := must(c.Read(t.Context(), runA, 0, 0, 10, 1)); len(page.Records) != 1 || page.Ended {
		t.Errorf("%d records", len(page.Records))
	}
	if _, err := c.Read(t.Context(), runB, 0, 0, 10, 1000); !intake.IsCode(err, intake.CodeGone) {
		t.Error("a run that is not there:", err)
	}
}

func TestWhatIsKnownOfARun(t *testing.T) {
	p := newPlace(t)
	p.options.Origin = func(context.Context, string) (Origin, error) {
		return Origin{Creator: "alice", Created: time.Unix(1, 0)}, nil
	}
	c := p.open()
	look := func() Known { return must2(c.Look(t.Context(), runA)) }
	if _, there, err := c.Look(t.Context(), runA); there || err != nil {
		t.Error(there, err)
	}
	if kept, err := c.Show(runA, []byte("early")); kept || err != nil {
		t.Error("a run that nobody knows was described", err)
	}
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	k.body([]byte("a body"))
	if kept, err := c.Show(runA, []byte("secret title")); !kept || err != nil {
		t.Error(kept, err)
	}
	if got := look(); got.Creator != "alice" || string(got.Shown) != "secret title" || got.Row.State != "" || !got.Row.Started || got.Head.Seq != 1 {
		t.Errorf("%+v", got)
	}
	// The volume has it encrypted only.
	must(0, c.Close())
	for _, name := range []string{fileState, fileState + "-wal"} {
		if text, _ := os.ReadFile(c.path(name)); bytes.Contains(text, []byte("secret title")) || bytes.Contains(text, []byte("alice")) {
			t.Error(name, "has the description or the creator in the clear")
		}
	}
	// A restore makes a new sender. The old log is there to read.
	must(0, os.Remove(string(p.options.Marks.(FileMarks))))
	before := c.sender
	c = p.open()
	got := look()
	if !got.Older || got.Sender != before || got.Creator != "alice" || got.Head.Seq != 1 || string(got.Shown) != "secret title" {
		t.Errorf("%+v", got)
	}
	if page := must(c.Read(t.Context(), runA, 0, 0, 10, 1000)); len(page.Records) != 1 {
		t.Errorf("%+v", page)
	}
	if v := must(c.Check(t.Context(), runA)); v.Records != 1 {
		t.Errorf("%+v", v)
	}
	sum := sha512.Sum384([]byte("a body"))
	_, content, err := c.OpenBlob(t.Context(), runA, hex.EncodeToString(sum[:]))
	if err != nil {
		t.Fatal(err)
	}
	if text := must(io.ReadAll(content)); string(text) != "a body" {
		t.Errorf("%s", text)
	}
	_ = content.Close()
}

func must2[T any](value T, there bool, err error) T {
	if err != nil || !there {
		panic(err)
	}
	return value
}

func TestWhatStaysOfARemovedRun(t *testing.T) {
	p := newPlace(t)
	p.options.Origin = func(context.Context, string) (Origin, error) {
		return Origin{Creator: "alice", Created: time.Unix(1, 0)}, nil
	}
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start(), event("one"), end("completed"))
	head := must2(c.Look(t.Context(), runA)).Head
	changed, stop := c.Watch(runA)
	defer stop()
	must(0, c.Delete(t.Context(), runA, Deletion{Right: "deleterecords", Reason: strings.Repeat("é", 500), Actor: person}))
	select {
	case <-changed:
	default:
		t.Error("whoever follows the run does not hear that it is gone")
	}
	for range 2 {
		got := must2(c.Look(t.Context(), runA))
		if got.Creator != "alice" || got.Removed == nil || got.Removed.Head != head || got.Removed.Events != 3 || got.Row.ID != "" {
			t.Errorf("%+v", got)
		}
		if _, err := c.Read(t.Context(), runA, 0, 0, 10, 1000); err == nil {
			t.Error("its records are there")
		}
		must(0, c.Close())
		c = p.open()
	}
}

func TestARunThatNobodyEnds(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	p.keeper(c, runA, 1, spool1)
	p.put(c, runA, intake.FileUpload, "files", []byte("sent"))
	started := p.keeper(c, runB, 1, spool2)
	started.send(start())
	must(c.PutFile(t.Context(), started.who, intake.FileResult, "patch", strings.NewReader("made")))
	if open := must(c.Unfinished(t.Context())); len(open) != 2 || open[0].Heard.IsZero() {
		t.Errorf("%+v", open)
	}
	for _, run := range []string{runA, runB, "run_01HZ0000000000000000000002"} {
		if err := c.Abandon(t.Context(), run, "nobody ends it"); err != nil {
			t.Error(run, err)
		}
	}
	if open := must(c.Unfinished(t.Context())); len(open) != 0 {
		t.Errorf("%+v", open)
	}
	if files := must(c.List(t.Context(), runA)); len(files) != 0 {
		t.Error("the files of a run that never started are there", files)
	}
	if files := must(c.List(t.Context(), runB)); len(files) != 1 {
		t.Error("what a run made is gone", files)
	}
	for _, run := range []string{runA, runB} {
		if got := must2(c.Look(t.Context(), run)); got.Row.State != "interrupted" {
			t.Errorf("%+v", got)
		}
		if v := must(c.Check(t.Context(), run)); len(v.Faults) != 1 || v.Faults[0].Kind != "not-ended" {
			t.Errorf("%s: %+v", run, v.Faults)
		}
	}
	if _, err := started.batch(2, event("late")); err == nil {
		t.Error("a keeper goes on after the end")
	}
}
