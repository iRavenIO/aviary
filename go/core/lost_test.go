package core

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
)

// A second keeper of a run that this core has nothing of: what the first one sent is lost, and the log says so.
func TestARunThatIsNotThereAnyMoreBeginsWithALoss(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 2, spool1)
	k.send(start(), event("one"), end("completed"))
	all := records(t, c, runA)
	if kind, _ := all[0].Get("kind").Text(); kind != "loss" {
		t.Error("the log begins without a word:", summaries(t, c, runA))
	}
	if verdict := good(t, c, runA); !verdict.Passed() {
		t.Error(verdict.Faults)
	}
	// The first keeper of a run loses nothing, also when an upload came before it.
	p.put(c, runB, intake.FileUpload, "in", []byte("x"))
	p.keeper(c, runB, 1, spool2).send(start())
	if got := summaries(t, c, runB); got != "Run started" {
		t.Error(got)
	}
}

// The database of the runs lost its rows, and only the log of an older sender knows them.
func TestARunIsLookedForInOlderLogs(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	p.keeper(c, runA, 1, spool1).send(start(), event("one"))
	gone := p.keeper(c, runB, 1, spool2)
	gone.send(start(), end("completed"))
	must(0, c.Delete(t.Context(), runB, Deletion{Right: "log.delete", Reason: "asked", Actor: person}))
	folder := filepath.Join(t.TempDir(), "backup")
	must(0, c.Backup(t.Context(), folder))
	must(0, c.Close())
	p.options.Dir = filepath.Join(t.TempDir(), "restored")
	must(Restore(t.Context(), folder, p.options.Dir, p.options.StoreKey))
	c = p.open()
	must(0, c.state.exec("DELETE FROM runs"))
	for run, want := range map[string]string{runA: intake.CodeRestored, runB: intake.CodeGone} {
		for _, number := range []int64{1, 2} {
			if _, err := c.Hello(t.Context(), intake.Keeper{Run: run, Number: number}, intake.Hello{Spool: spool1}); !intake.IsCode(err, want) {
				t.Errorf("%s, keeper %d: %v and not %s", run, number, err, want)
			}
		}
		if _, err := c.Put(t.Context(), run, intake.FileUpload, "x", strings.NewReader("x")); !intake.IsCode(err, want) {
			t.Error(run, err)
		}
	}
}

// What a deletion took is not in the files of the databases any more, also when somebody reads meanwhile.
func TestADeletedRunIsNotInTheFiles(t *testing.T) {
	for _, reads := range []bool{false, true} {
		t.Run(fmt.Sprint("a reader ", reads), func(t *testing.T) {
			p := newPlace(t)
			c := p.open()
			k := p.keeper(c, runA, 1, spool1)
			k.send(start(), event("a-very-secret-host.example"), end("completed"))
			row, _, _ := c.state.run(runA)
			key := row.key
			release := func() {}
			if reads {
				reading, end := make(chan struct{}), make(chan struct{})
				release = func() { close(end) }
				go func() {
					_ = c.log.View(t.Context(), func(record.Reader) error { close(reading); <-end; return nil })
				}()
				<-reading
			}
			must(0, c.Delete(t.Context(), runA, Deletion{Right: "log.delete", Reason: "asked", Actor: person}))
			release()
			if err := waitFor(func() error {
				for _, name := range []string{filepath.Join(p.options.Dir, dirSenders, c.sender, fileLog), filepath.Join(p.options.Dir, fileState)} {
					for _, tail := range []string{"", "-wal"} {
						content, err := os.ReadFile(name + tail)
						if err != nil && !os.IsNotExist(err) {
							return err
						}
						if bytes.Contains(content, []byte("a-very-secret-host")) || bytes.Contains(content, key) {
							return fmt.Errorf("%s%s still has what was deleted", filepath.Base(name), tail)
						}
					}
				}
				return nil
			}); err != nil {
				t.Error(err)
			}
		})
	}
}

// A file is in the log before the keeper hears that it is kept.
func TestAFileIsInTheLogBeforeItIsConfirmed(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	if _, err := c.PutFile(t.Context(), k.who, intake.FileResult, "patch", strings.NewReader("too early")); !intake.IsCode(err, intake.CodeRefused) {
		t.Error("a file came before the start marker", err)
	}
	k.send(start())
	file := must(c.PutFile(t.Context(), k.who, intake.FileResult, "patch", strings.NewReader("the patch")))
	must(c.PutFile(t.Context(), k.who, intake.FileResult, "patch", strings.NewReader("the patch"))) // the answer was lost
	k.send(end("completed"))
	must(c.PutFile(t.Context(), k.who, intake.FileState, "home", strings.NewReader("the state")))
	var files []record.Record
	for _, r := range records(t, c, runA) {
		if kind, _ := r.Get("kind").Text(); kind == "file" {
			files = append(files, r)
		}
	}
	if len(files) != 2 {
		t.Fatalf("%d records of files: %s", len(files), summaries(t, c, runA))
	}
	attrs := files[0].Get("attrs")
	path, _ := attrs.Get("path").Text()
	digest, _ := attrs.Get("digest").Text()
	size, _ := attrs.Get("bytes").Whole()
	if path != "patch" || digest != "sha384:"+file.SHA384 || size != file.Size {
		t.Errorf("%s", must(attrs.Canonical()))
	}
	if verdict := good(t, c, runA); !verdict.Passed() {
		t.Error(verdict.Faults)
	}
	// Without the record nothing is confirmed, and nothing is there.
	broken := p.failing(c)
	broken.early = os.ErrDeadlineExceeded
	if _, err := c.PutFile(t.Context(), k.who, intake.FileResult, "second", strings.NewReader("x")); !intake.IsCode(err, intake.CodeUnavailable) && err == nil {
		t.Error("a file was confirmed without its record")
	}
	broken.early = nil
	if files := must(c.List(t.Context(), runA)); len(files) != 2 {
		t.Error(files)
	}
}

// The list of the files has to fit in one answer, whatever their names are.
func TestTheNamesOfFilesHaveALimitTogether(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	p.put(c, runA, intake.FileUpload, "a", []byte("x"))
	c.nameLimit = 2600
	long := func(i int) string { return strings.Repeat(`"`, 500) + fmt.Sprint(i) }
	p.put(c, runA, intake.FileUpload, long(1), []byte("x"))
	if _, err := c.Put(t.Context(), runA, intake.FileUpload, long(2), strings.NewReader("x")); err == nil {
		p.put(c, runA, intake.FileUpload, long(3), []byte("x"))
		t.Error("the names have no limit together")
	}
	p.put(c, runA, intake.FileUpload, long(1), []byte("again")) // its name is counted already
}

func waitFor(is func() error) error {
	var err error
	for deadline := time.Now().Add(20 * time.Second); time.Now().Before(deadline); time.Sleep(20 * time.Millisecond) {
		if err = is(); err == nil {
			return nil
		}
	}
	return err
}
