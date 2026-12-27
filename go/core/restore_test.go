package core

import (
	"bytes"
	"context"
	"database/sql"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
)

// copyVolume copies a volume as a snapshot of the disk would.
func copyVolume(t *testing.T, from string) string {
	t.Helper()
	to := filepath.Join(t.TempDir(), "copy")
	must(0, os.CopyFS(to, os.DirFS(from)))
	return to
}

// linkOf gives the first entry of the installation log, which names the sender before.
func linkOf(t *testing.T, c *Core) (previous string, body record.Value) {
	t.Helper()
	err := c.log.View(t.Context(), func(r record.Reader) error {
		for entry, err := range r.Entries(record.EntryQuery{}) {
			if err == nil && entry.Kind == "restore-accepted" {
				body = must(record.Parse(entry.Body, record.MaxLine))
			}
			return err
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	previous, _ = body.Get("previousSender").Text()
	return previous, body
}

func waitStopped(t *testing.T, c *Core) {
	t.Helper()
	select {
	case <-c.Stopped():
	case <-time.After(30 * time.Second):
		t.Fatal("the old core did not notice")
	}
}

func TestARestoreWhileTheOldSenderStillLives(t *testing.T) {
	p := newPlace(t)
	old := p.open()
	ended, live := p.keeper(old, runA, 1, spool1), p.keeper(old, runB, 1, spool2)
	ended.send(start(), event("one"), end("completed"))
	live.send(start(), event("before the backup"))
	p.put(old, runA, intake.FileResult, "patch", []byte("the result"))
	folder := filepath.Join(t.TempDir(), "backup")
	if err := old.Backup(t.Context(), folder); err != nil {
		t.Fatal(err)
	}
	live.send(event("after the backup"))

	// The restore itself moves nothing: the old one goes on.
	young := p.options
	young.Dir = filepath.Join(t.TempDir(), "restored")
	if found, err := Restore(t.Context(), folder, young.Dir, young.StoreKey); err != nil || found.Sender != old.sender || found.Missing != 0 {
		t.Fatal(found, err)
	}
	live.send(event("the old one lives"))
	c, err := Open(t.Context(), young)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = c.Close() }()
	if c.sender == old.sender {
		t.Fatal("two cores live as one sender")
	}
	previous, link := linkOf(t, c)
	head, _ := link.Get("markHead").Text()
	if _, known := record.ParseHash(head); previous != old.sender || !known {
		t.Errorf("the new log names %q", previous)
	}
	if verdict, err := c.writer.Check(t.Context(), ""); err != nil || len(verdict.Faults) != 0 {
		t.Error(verdict.Faults, err)
	}
	// The old one finds the mark of the new one at its next seal, and confirms nothing any more.
	live.beats(5)
	waitStopped(t, old)
	if _, err := live.batch(live.at+1, event("too late")); err == nil {
		t.Error("the old core still confirms")
	}
	if err := old.Close(); !errors.Is(err, ErrTakenOver) {
		t.Error(err)
	}
	if _, err := Open(t.Context(), p.options); err != nil {
		t.Error("the old volume is a restored one now, and starts as a new sender again:", err)
	}
}

func TestWhatARestoredCoreHasAndHasNot(t *testing.T) {
	p := newPlace(t)
	old := p.open()
	ended, live := p.keeper(old, runA, 1, spool1), p.keeper(old, runB, 1, spool2)
	ended.send(start(), event("one"), end("completed"))
	live.send(start(), event("before"))
	body := ended.body([]byte("a body"))
	p.put(old, runA, intake.FileResult, "patch", []byte("the result"))
	folder := filepath.Join(t.TempDir(), "backup")
	must(0, old.Backup(t.Context(), folder))
	for _, name := range []string{fileState, logPart(old.sender)} {
		if content := must(os.ReadFile(filepath.Join(folder, name))); bytes.Contains(content, []byte("SQLite")) || bytes.Contains(content, []byte(runA)) {
			t.Errorf("%s is in the clear in the backup", name)
		}
	}
	live.send(event("lost"))
	must(0, old.Close())

	p.options.Dir = filepath.Join(t.TempDir(), "restored")
	if _, err := Restore(t.Context(), folder, p.options.Dir, p.options.StoreKey); err != nil {
		t.Fatal(err)
	}
	c := p.open()
	// The live run cannot go on: its keeper has more confirmed than this core has, and it is of the old sender.
	live.core = c
	for _, acknowledged := range []int64{0, 2, 3} {
		if _, err := c.Hello(t.Context(), live.who, intake.Hello{Spool: spool2, Acknowledged: acknowledged}); !intake.IsCode(err, intake.CodeRestored) {
			t.Error(err)
		}
	}
	if _, err := live.batch(4, event("x")); !intake.IsCode(err, intake.CodeRestored) {
		t.Error(err)
	}
	if err := c.PutBody(t.Context(), live.who, digestOf(nil), strings.NewReader("")); !intake.IsCode(err, intake.CodeRestored) {
		t.Error(err)
	}
	// What the backup had is there.
	if got, err := read(c, runA, intake.FileResult, "patch"); err != nil || string(got) != "the result" {
		t.Errorf("%q %v", got, err)
	}
	if got, err := io.ReadAll(must(c.OpenBody(t.Context(), runA, body))); err != nil || string(got) != "a body" {
		t.Errorf("%q %v", got, err)
	}
	log := filepath.Join(p.options.Dir, dirSenders, old.sender, fileLog)
	before := must(os.ReadFile(log))
	file := exported(t, c, runA, false)
	keys := c.Identity().Keys
	export := must(record.ReadExport(file))
	if verdict, ok := export.Trusted(record.PolicyHybrid, runA, keys[0].ID(), keys[1].ID()); !ok {
		t.Error("the run of the old sender does not verify", verdict.Faults)
	}
	if !bytes.Contains(file, []byte(old.sender)) || !bytes.Equal(before, must(os.ReadFile(log))) {
		t.Error("the export changed the old log, or is of another sender")
	}
	if err := c.Delete(t.Context(), runA, Deletion{Right: "r", Reason: "r", Actor: person}); !errors.Is(err, ErrOldSender) {
		t.Error(err)
	}
	// And new runs begin.
	const runC = "run_01HZ0000000000000000000002"
	k := p.keeper(c, runC, 1, spool1)
	k.send(start(), end("completed"))
	if verdict := good(t, c, runC); !verdict.Passed() {
		t.Error(verdict.Faults)
	}
	sender := c.sender
	must(0, c.Close())
	if again := p.open(); again.sender != sender {
		t.Error("each start after a restore makes a new sender")
	}
}

func TestAVolumeThatWasPutBack(t *testing.T) {
	setUp := func(t *testing.T) (*place, *Core, *keeper) {
		p := newPlace(t)
		c := p.open()
		k := p.keeper(c, runA, 1, spool1)
		k.send(start())
		k.beats(5)
		must(0, c.marker.write(t.Context()))
		return p, c, k
	}
	reopened := func(t *testing.T, p *place, k *keeper, sender string, fresh bool) {
		t.Helper()
		c := p.open()
		if (c.sender != sender) != fresh {
			t.Fatalf("a new sender: %v", c.sender != sender)
		}
		if !fresh {
			return
		}
		if previous, _ := linkOf(t, c); previous != sender {
			t.Errorf("the new sender names %q", previous)
		}
		if _, err := c.Hello(t.Context(), k.who, intake.Hello{Spool: k.spool, Acknowledged: k.at}); !intake.IsCode(err, intake.CodeRestored) {
			t.Error("a run went on over a gap", err)
		}
	}
	t.Run("from an earlier start", func(t *testing.T) {
		p, c, k := setUp(t)
		copied := copyVolume(t, p.options.Dir)
		must(0, c.Close())
		must(0, p.open().Close())
		p.options.Dir = copied
		reopened(t, p, k, c.sender, true)
	})
	t.Run("from this start, with a seal since", func(t *testing.T) {
		p, c, k := setUp(t)
		copied := copyVolume(t, p.options.Dir)
		k.beats(5)
		must(0, c.Close())
		p.options.Dir = copied
		reopened(t, p, k, c.sender, true)
	})
	t.Run("from this start, with records since that are not sealed", func(t *testing.T) {
		// The mark cannot tell. The keeper can: it has more confirmed than the core has.
		p, c, k := setUp(t)
		copied := copyVolume(t, p.options.Dir)
		k.send(event("lost"))
		must(0, c.Close())
		p.options.Dir = copied
		again := p.open()
		if _, err := again.Hello(t.Context(), k.who, intake.Hello{Spool: k.spool, Acknowledged: k.at}); !intake.IsCode(err, intake.CodeRestored) {
			t.Error(err)
		}
	})
	t.Run("not at all", func(t *testing.T) {
		p, c, k := setUp(t)
		must(0, c.Close())
		reopened(t, p, k, c.sender, false)
	})
	t.Run("an empty volume", func(t *testing.T) {
		p, c, k := setUp(t)
		must(0, c.Close())
		p.options.Dir = filepath.Join(t.TempDir(), "empty")
		again := p.open()
		if previous, link := linkOf(t, again); previous != c.sender || link.Get("newSeq").Kind() != record.Number {
			t.Errorf("the new sender names %q", previous)
		}
		// The core has never heard of the run, but the keeper has a confirmation.
		if _, err := again.Hello(t.Context(), k.who, intake.Hello{Spool: k.spool, Acknowledged: k.at}); !intake.IsCode(err, intake.CodeRestored) {
			t.Error(err)
		}
	})
	t.Run("the mark is gone", func(t *testing.T) {
		p, c, k := setUp(t)
		must(0, c.Close())
		must(0, os.Remove(string(p.options.Marks.(FileMarks))))
		reopened(t, p, k, c.sender, true)
	})
	t.Run("the mark cannot be read", func(t *testing.T) {
		p, c, _ := setUp(t)
		must(0, c.Close())
		must(0, os.WriteFile(string(p.options.Marks.(FileMarks)), []byte("{}"), 0o600))
		if _, err := Open(t.Context(), p.options); err == nil {
			t.Error("it started with a mark that says nothing")
		}
	})
}

// rewrite changes a record and all that follows it, with every hash and link right, and takes the seals away: what
// somebody can do who writes the disk and has no keys.
func rewrite(t *testing.T, log string) {
	t.Helper()
	db := must(sql.Open("sqlite", "file:"+log+"?_busy_timeout=30000"))
	defer func() { _ = db.Close() }()
	db.SetMaxOpenConns(1)
	for _, text := range []string{"DROP TRIGGER records_stay", "DROP TRIGGER seals_remain", "DELETE FROM seals WHERE run_id != ''"} {
		must(db.Exec(text))
	}
	type row struct {
		seq   int64
		bytes []byte
	}
	var rows []row
	found := must(db.Query("SELECT seq, bytes FROM records ORDER BY seq"))
	for found.Next() {
		var r row
		must(0, found.Scan(&r.seq, &r.bytes))
		rows = append(rows, r)
	}
	must(0, found.Close())
	var prev record.Hash
	for _, r := range rows {
		value := must(record.Parse(r.bytes, record.MaxRecord))
		var members []record.Member
		for _, m := range value.Members() {
			switch {
			case m.Name == "summary" && r.seq == 2:
				m.Value = record.TextValue("nothing happened")
			case m.Name == "prev_hash":
				m.Value = record.TextValue(prev.String())
			}
			members = append(members, m)
		}
		bytes := must(record.ObjectValue(members...).Canonical())
		prev = record.HashOf(bytes)
		must(db.Exec("UPDATE records SET bytes = ?, hash = ? WHERE seq = ?", bytes, prev[:], r.seq))
	}
}

func TestARewrittenLogIsNotSigned(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start(), event("the theft"))
	k.beats(5)
	log := filepath.Join(p.options.Dir, dirSenders, c.sender, fileLog)
	rewrite(t, log)
	// The log goes on. It gets no seal, and says why.
	k.beats(5)
	k.send(event("after"))
	seals := 0
	_ = c.log.View(t.Context(), func(r record.Reader) error {
		for range r.Seals(runA, false) {
			seals++
		}
		return nil
	})
	if seals != 0 {
		t.Error("the core signed what somebody else wrote")
	}
	if got := summaries(t, c, runA); !strings.Contains(got, "nothing happened") || !strings.HasSuffix(got, "after") {
		t.Error(got)
	}
	noted := false
	for _, r := range records(t, c, runA) {
		flag, _ := r.Attr("sealUnavailable").Bool()
		noted = noted || flag
	}
	if !noted {
		t.Error("the log does not say that there is no seal")
	}
	k.send(end("completed"))
	if verdict := good(t, c, runA); verdict.Passed() {
		t.Error("the rewritten run passes")
	}
	// At the next start the mark of the run is gone with its end; the one of the installation log holds.
	must(0, c.Close())
}

func TestARewrittenLogIsFoundAtTheStart(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start(), event("the theft"))
	k.beats(5)
	must(0, c.Close())
	rewrite(t, filepath.Join(p.options.Dir, dirSenders, c.sender, fileLog))
	if again := p.open(); again.sender == c.sender {
		t.Error("the core goes on as the sender whose log was rewritten")
	}
}

// oddMarks fails in the ways that a service far away can.
type oddMarks struct {
	Marks
	// refuse: nothing is stored. silent: it is stored, and the answer gets lost.
	refuse, silent atomic.Bool
}

func (o *oddMarks) Save(ctx context.Context, old, next []byte) error {
	if o.refuse.Load() {
		return errors.New("no answer")
	}
	err := o.Marks.Save(ctx, old, next)
	if err == nil && o.silent.Load() {
		return errors.New("no answer")
	}
	return err
}

func TestAStopInTheMiddleOfAStart(t *testing.T) {
	p := newPlace(t)
	odd := &oddMarks{Marks: p.options.Marks}
	p.options.Marks = odd
	try := func() {
		t.Helper()
		if c, err := Open(t.Context(), p.options); err == nil {
			_ = c.Close()
			t.Fatal("it started without its mark")
		}
	}
	odd.refuse.Store(true)
	try() // the first start of all
	odd.refuse.Store(false)
	odd.silent.Store(true)
	try() // the mark is there, and the volume does not know it
	odd.silent.Store(false)
	c := p.open()
	if previous, _ := linkOf(t, c); previous != "" {
		t.Error("a stop in the first start made a second sender", previous)
	}
	p.keeper(c, runA, 1, spool1).send(start())
	must(0, c.Close())
	odd.refuse.Store(true)
	try()
	odd.refuse.Store(false)
	odd.silent.Store(true)
	try()
	try()
	odd.silent.Store(false)
	if again := p.open(); again.sender != c.sender {
		t.Error("a stop in a start made a new sender")
	}
}

func TestAnAnswerOfTheMarksThatGotLost(t *testing.T) {
	p := newPlace(t)
	odd := &oddMarks{Marks: p.options.Marks}
	p.options.Marks = odd
	c := p.open()
	// Only this test writes the mark. The core's own loop could find in between that its text did arrive.
	c.cancel()
	c.working.Wait()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	odd.silent.Store(true)
	for range 3 {
		k.beats(5)
		if err := c.marker.write(t.Context()); err == nil || errors.Is(err, ErrMarkMoved) {
			t.Fatal(err)
		}
	}
	if c.Status().Mark == nil {
		t.Error("nobody is told that the mark is not written")
	}
	odd.silent.Store(false)
	k.beats(5)
	if err := c.marker.write(t.Context()); err != nil || c.Status().Mark != nil {
		t.Error("its own mark was taken for the one of another core:", err)
	}
	if outside := must(markOf(must(odd.Load(t.Context())), c.markKey)); outside.Runs[runA].Seq != 21 {
		t.Errorf("%+v", outside)
	}
}

func TestABackupThatIsNotWhole(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start(), end("completed"))
	body := k.body(random(100_000))
	parent := t.TempDir()
	whole := filepath.Join(parent, "whole")
	must(0, c.Backup(t.Context(), whole))
	if err := c.Backup(t.Context(), whole); err == nil {
		t.Error("a backup was written over another")
	}
	if left := must(filepath.Glob(filepath.Join(p.options.Dir, prefixCopy+"*"))); len(left) != 0 {
		t.Error("the copy in the clear is still there", left)
	}
	object := filepath.Base(objectFiles(t, whole)[0])
	n := 0
	try := func(change func(folder string)) (string, Restored, error) {
		n++
		folder := copyVolume(t, whole)
		change(folder)
		to := filepath.Join(t.TempDir(), "volume")
		out, err := Restore(t.Context(), folder, to, p.options.StoreKey)
		return to, out, err
	}
	flip := func(name string) func(string) {
		return func(folder string) {
			path := filepath.Join(folder, name)
			content := must(os.ReadFile(path))
			content[len(content)/2] ^= 1
			must(0, os.WriteFile(path, content, 0o600))
		}
	}
	for name, change := range map[string]func(string){
		"no manifest":       func(f string) { must(0, os.Remove(filepath.Join(f, fileManifest))) },
		"no log":            func(f string) { must(0, os.Remove(filepath.Join(f, logPart(c.sender)))) },
		"a changed log":     flip(logPart(c.sender)),
		"a changed list":    flip(fileState),
		"a cut log":         func(f string) { must(0, os.Truncate(filepath.Join(f, logPart(c.sender)), 64<<10+16)) },
		"the parts changed": func(f string) { must(0, os.Rename(filepath.Join(f, fileState), filepath.Join(f, logPart(c.sender)))) },
	} {
		to, _, err := try(change)
		if err == nil {
			t.Errorf("%s: it was restored", name)
		}
		options := p.options
		options.Dir, options.Marks = to, FileMarks(filepath.Join(t.TempDir(), "mark"))
		if _, half := os.Stat(filepath.Join(to, fileHalf)); half == nil {
			if _, err := Open(t.Context(), options); !errors.Is(err, ErrHalfRestored) {
				t.Errorf("%s: a core started on half a restore: %v", name, err)
			}
		}
	}
	// An object that is gone is told, and one that was changed is found when it is read.
	if _, out, err := try(func(f string) { must(0, os.Remove(filepath.Join(f, dirObjects, object))) }); err != nil || out.Missing != 1 {
		t.Error(out, err)
	}
	to, _, err := try(flip(filepath.Join(dirObjects, object)))
	if err != nil {
		t.Fatal(err)
	}
	options := p.options
	options.Dir, options.Marks = to, FileMarks(filepath.Join(t.TempDir(), "mark"))
	changed := must(Open(t.Context(), options))
	defer func() { _ = changed.Close() }()
	if _, err := io.ReadAll(must(changed.OpenBody(t.Context(), runA, body))); err == nil {
		t.Error("a body that was changed in the backup opens")
	}
	// Another key, and a folder with something in it.
	other := must(MakeFileKeys(t.TempDir()))
	if _, err := Restore(t.Context(), whole, filepath.Join(t.TempDir(), "x"), other); err == nil {
		t.Error("another key opened the backup")
	}
	if _, err := Restore(t.Context(), whole, p.options.Dir, p.options.StoreKey); err == nil {
		t.Error("a volume was written over")
	}
}

func TestABackupWhileKeepersWrite(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	stop, done := make(chan struct{}), make(chan struct{})
	go func() {
		defer close(done)
		for {
			select {
			case <-stop:
				return
			default:
			}
			content := random(1000)
			item := event("with a body")
			item.Event.Blobs = []record.Blob{{Part: "b", Name: k.body(content)}}
			k.send(item)
		}
	}()
	folder := filepath.Join(t.TempDir(), "backup")
	for range 3 {
		time.Sleep(20 * time.Millisecond)
		must(0, os.RemoveAll(folder))
		if err := c.Backup(t.Context(), folder); err != nil {
			t.Error(err)
		}
	}
	close(stop)
	<-done
	must(0, c.Close())
	p.options.Dir = filepath.Join(t.TempDir(), "restored")
	if found, err := Restore(t.Context(), folder, p.options.Dir, p.options.StoreKey); err != nil || found.Missing != 0 {
		t.Fatal(found, err)
	}
	again := p.open()
	// Every body that a record of the copy names is in the copy.
	file := exported(t, again, runA, true)
	named := 0
	for _, part := range strings.Split(string(file), `"sha256":"`)[1:] {
		content, err := again.OpenBody(t.Context(), runA, part[:64])
		if err != nil {
			t.Fatal(err)
		}
		if _, err := io.Copy(io.Discard, content); err != nil {
			t.Error(err)
		}
		_ = content.Close()
		named++
	}
	if named < 2 {
		t.Error("the copy names no bodies")
	}
}

func TestAQuietCoreFindsThatItWasTakenOver(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	must(0, c.marker.write(t.Context()))
	marks := p.options.Marks
	must(0, marks.Save(t.Context(), must(marks.Load(t.Context())), []byte("of another core")))
	// Nothing was sealed since, and it looks all the same.
	if err := c.marker.write(t.Context()); !errors.Is(err, ErrMarkMoved) {
		t.Error(err)
	}
}

func TestAMarkIsSavedOverTheOneThatWasRead(t *testing.T) {
	f, ctx := FileMarks(filepath.Join(t.TempDir(), "mark")), t.Context()
	if got, err := f.Load(ctx); got != nil || err != nil {
		t.Error(got, err)
	}
	must(0, f.Save(ctx, nil, []byte("one")))
	for _, old := range [][]byte{nil, {}, []byte("two")} {
		if err := f.Save(ctx, old, []byte("three")); !errors.Is(err, ErrMarkMoved) {
			t.Errorf("over %q: %v", old, err)
		}
	}
	must(0, f.Save(ctx, []byte("one"), []byte("two")))
	if got := must(f.Load(ctx)); string(got) != "two" {
		t.Errorf("%q", got)
	}
}

func TestMoreLiveRunsThanMarks(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	for i := range maxMarks {
		c.marker.mark.Runs["run_"+strings.Repeat("0", 23)+string([]byte{byte('A' + i/100), byte('0' + i/10%10), byte('0' + i%10)})] = Head{Seq: 1}
	}
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	k.beats(5)
	if got := summaries(t, c, runA); !strings.Contains(strings.ToLower(got), "seal") {
		t.Error("the log does not say that the run is not sealed", got)
	}
	// Its end needs no mark, so it is sealed. The verdict still names the seal that was missing before.
	k.send(end("completed"))
	if verdict := good(t, c, runA); len(verdict.Faults) != 1 || verdict.Faults[0].Kind != "seal-unavailable" {
		t.Error(verdict.Faults)
	}
}
