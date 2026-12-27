package core

import (
	"bytes"
	"context"
	"crypto/rand"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
)

func (p *place) put(c *Core, run, kind, name string, content []byte) intake.File {
	p.t.Helper()
	file, err := c.Put(context.Background(), run, kind, name, bytes.NewReader(content))
	if err != nil {
		p.t.Fatal(err)
	}
	return file
}

func read(c *Core, run, kind, name string) ([]byte, error) {
	_, content, err := c.Open(context.Background(), run, kind, name)
	if err != nil {
		return nil, err
	}
	defer func() { _ = content.Close() }()
	return io.ReadAll(content)
}

func random(n int) []byte {
	out := make([]byte, n)
	_, _ = rand.Read(out)
	return out
}

func TestANameIsNeverAPath(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	names := []string{"../../escape", "/etc/passwd", "a/../../b", "..", ".", "a/./b", "C:\\x", strings.Repeat("n", intake.MaxName), "ä ", "plain"}
	for _, name := range names {
		p.put(c, runA, intake.FileUpload, name, []byte("in "+name))
	}
	for _, name := range names {
		if got, err := read(c, runA, intake.FileUpload, name); err != nil || string(got) != "in "+name {
			t.Errorf("%q: %q %v", name, got, err)
		}
	}
	for _, name := range []string{"", strings.Repeat("n", intake.MaxName+1), "\xff", "a\x00b", "ä\n"} {
		if _, err := c.Put(t.Context(), runA, intake.FileUpload, name, strings.NewReader("x")); err == nil {
			t.Errorf("the name %q was taken", name)
		}
	}
	// No name, and no part of one, is in the volume: not as a file and not as a text.
	root := filepath.Dir(p.options.Dir)
	files := 0
	_ = filepath.WalkDir(root, func(path string, d os.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		files++
		inside, _ := filepath.Rel(p.options.Dir, path)
		if parts := strings.Split(inside, "/"); parts[0] == dirObjects && !isID(parts[len(parts)-1]) || parts[0] == ".." {
			t.Errorf("a file is at %s", inside)
		}
		content := must(os.ReadFile(path))
		for _, name := range []string{"escape", "passwd", "plain"} {
			if bytes.Contains(content, []byte(name)) {
				t.Errorf("%s has the name %s in the clear", inside, name)
			}
		}
		return nil
	})
	if files < len(names) {
		t.Error("the walk saw nothing")
	}
	// A run is a path nowhere, and only the one form of it is taken.
	for _, run := range []string{"../" + runA, "", "run_", runA + "/x"} {
		if _, err := c.Put(t.Context(), run, intake.FileUpload, "x", strings.NewReader("x")); err == nil {
			t.Errorf("the run %q was taken", run)
		}
	}
	if err := c.PutBody(t.Context(), p.keeper(c, runA, 1, spool1).who, "../"+strings.Repeat("a", 61), strings.NewReader("")); !intake.IsCode(err, intake.CodeMalformed) {
		t.Error(err)
	}
	if got := c.objectPath("../../../../etc/passwd/aaaaaaaaaa"); !strings.HasPrefix(got, c.path(dirObjects)+"/") {
		t.Error("an id from a changed list leads to", got)
	}
}

func TestWhatWasTouchedInTheStoreDoesNotOpen(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	const size = 200_000
	mine, second, others := random(size), random(size), random(size)
	p.put(c, runA, intake.FileState, "s", mine)
	p.put(c, runA, intake.FileState, "t", second)
	p.put(c, runB, intake.FileState, "s", others)
	ids := func(run string) []string {
		return must(c.state.texts("SELECT id FROM objects WHERE run = ? ORDER BY rowid", run))
	}
	first, other, foreign := c.objectPath(ids(runA)[0]), ids(runA)[1], ids(runB)[0]
	whole := must(os.ReadFile(first))
	if bytes.Contains(whole, mine[:64]) {
		t.Error("the content is there in the clear")
	}
	flipped := bytes.Clone(whole)
	flipped[size/2] ^= 1
	for name, content := range map[string][]byte{
		"cut":                               whole[:len(whole)-1],
		"cut at a chunk":                    whole[:2*(64<<10+16)],
		"empty":                             nil,
		"a changed bit":                     flipped,
		"the blob of another run":           must(os.ReadFile(c.objectPath(foreign))),
		"another blob of the run":           must(os.ReadFile(c.objectPath(other))),
		"longer than it was":                append(bytes.Clone(whole), 1, 2, 3),
		"the first chunk of another behind": append(bytes.Clone(whole[:64<<10+16]), must(os.ReadFile(c.objectPath(other)))[64<<10+16:]...),
	} {
		must(0, os.WriteFile(first, content, 0o600))
		if got, err := read(c, runA, intake.FileState, "s"); err == nil || !bytes.HasPrefix(mine, got) {
			t.Errorf("%s: %d bytes came out, %v", name, len(got), err)
		}
	}
	must(0, os.Remove(first))
	if _, err := read(c, runA, intake.FileState, "s"); !errors.Is(err, errDamaged) {
		t.Error("a blob that is gone:", err)
	}
	must(0, os.WriteFile(first, whole, 0o600))
	if got, err := read(c, runA, intake.FileState, "s"); err != nil || !bytes.Equal(got, mine) {
		t.Fatal("the blob that was put back does not open", err)
	}
	// The same through the list, by somebody who can write the database and has no key.
	was := func() []any {
		var key, about []byte
		_, err := c.state.one("SELECT key, about FROM objects WHERE id = ?", []any{ids(runA)[0]}, &key, &about)
		must(0, err)
		return []any{key, about, ids(runA)[0]}
	}()
	for name, change := range map[string]string{
		"key and name of another object": "UPDATE objects SET (key, about) = (SELECT key, about FROM objects WHERE id = '" + other + "') WHERE id = ?",
		"the key of another object":      "UPDATE objects SET key = (SELECT key FROM objects WHERE id = '" + other + "') WHERE id = ?",
		"key and name of another run":    "UPDATE objects SET (key, about) = (SELECT key, about FROM objects WHERE id = '" + foreign + "') WHERE id = ?",
	} {
		must(0, c.state.exec(change, was[2]))
		if got, err := read(c, runA, intake.FileState, "s"); err == nil {
			t.Errorf("%s: %d bytes came out", name, len(got))
		}
		must(0, c.state.exec("UPDATE objects SET key = ?, about = ? WHERE id = ?", was...))
	}
	// One object whole in the place of another: its file and its key under the other name.
	must(0, c.state.exec("UPDATE objects SET key = (SELECT key FROM objects WHERE id = '"+other+"') WHERE id = ?", was[2]))
	must(0, os.WriteFile(first, must(os.ReadFile(c.objectPath(other))), 0o600))
	if got, err := read(c, runA, intake.FileState, "s"); err == nil {
		t.Errorf("another object of the run stands under the name: %d bytes", len(got))
	}
	must(0, os.WriteFile(first, whole, 0o600))
	must(0, c.state.exec("UPDATE objects SET key = ?, about = ? WHERE id = ?", was...))
	// The name of another object, with the file and the key where they were.
	must(0, c.state.exec("UPDATE objects SET about = (SELECT about FROM objects WHERE id = '"+other+"') WHERE id = ?", was[2]))
	if got, err := read(c, runA, intake.FileState, "t"); err == nil {
		t.Errorf("an object was given another name: %d bytes", len(got))
	}
	must(0, c.state.exec("UPDATE objects SET key = ?, about = ? WHERE id = ?", was...))
	must(0, c.state.exec("UPDATE objects SET run = ? WHERE id = ?", runA, foreign))
	if files, err := c.List(t.Context(), runA); err == nil {
		t.Error("an object of another run is in the list", files)
	}
	must(0, c.state.exec("UPDATE objects SET run = ? WHERE id = ?", runB, foreign))
	must(0, c.state.exec("UPDATE runs SET key = (SELECT key FROM runs WHERE id = ?) WHERE id = ?", runB, runA))
	if _, _, err := c.runKey(runA); err == nil {
		t.Error("the key of another run was taken")
	}
}

func TestABodyIsWhatItsDigestSays(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	content := random(100_000)
	name := k.body(content)
	k.body(content) // again: no second one
	if files := objectFiles(t, p.options.Dir); len(files) != 1 {
		t.Errorf("%d files for one body", len(files))
	}
	if got := must(io.ReadAll(must(c.OpenBody(t.Context(), runA, name)))); !bytes.Equal(got, content) {
		t.Error("the body came back as another")
	}
	if _, err := c.OpenBody(t.Context(), runB, name); err == nil {
		t.Error("another run reads the body")
	}
	if err := c.PutBody(t.Context(), k.who, name, bytes.NewReader(content[1:])); !intake.IsCode(err, intake.CodeMalformed) {
		t.Error("another content was confirmed", err)
	}
	other := random(10)
	if err := c.PutBody(t.Context(), k.who, digestOf(content[1:]), bytes.NewReader(other)); !intake.IsCode(err, intake.CodeMalformed) {
		t.Error(err)
	}
	broken := io.MultiReader(bytes.NewReader(other[:5]), readerFunc(func([]byte) (int, error) { return 0, io.ErrUnexpectedEOF }))
	if err := c.PutBody(t.Context(), k.who, digestOf(other[:5]), broken); !intake.IsCode(err, intake.CodeMalformed) {
		t.Error("half a body was kept", err)
	}
	if files := objectFiles(t, p.options.Dir); len(files) != 1 {
		t.Errorf("%d files are left", len(files))
	}
	// A changed digest in the list: the record would name a body that is another one.
	must(0, c.state.exec("UPDATE objects SET sha256 = ?", digestOf(other)))
	if _, err := c.OpenBody(t.Context(), runA, digestOf(other)); !errors.Is(err, errDamaged) {
		t.Error(err)
	}
}

func TestAFileTakesThePlaceOfTheOneWithItsName(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	p.put(c, runA, intake.FileResult, "r", random(100_000))
	p.put(c, runA, intake.FileState, "r", []byte("a state with the name of the result"))
	p.put(c, runA, intake.FileResult, "r", []byte("second"))
	if got, err := read(c, runA, intake.FileResult, "r"); err != nil || string(got) != "second" {
		t.Errorf("%q %v", got, err)
	}
	if files := objectFiles(t, p.options.Dir); len(files) != 2 {
		t.Errorf("%d files", len(files))
	}
	row, _, _ := c.state.run(runA)
	if r := c.space.runs[runA]; r.used != row.used || r.used != 2*(4096+1024) || r.coming != 0 {
		t.Errorf("used %d, on the disk %d, coming %d", r.used, row.used, r.coming)
	}
	if err := c.Remove(t.Context(), runA, intake.FileResult, "r"); err != nil {
		t.Error(err)
	}
	if err := c.Remove(t.Context(), runA, intake.FileResult, "r"); !intake.IsCode(err, intake.CodeNotFound) {
		t.Error(err)
	}
	if files := must(c.List(t.Context(), runA)); len(files) != 1 || files[0].Kind != intake.FileState {
		t.Error(files)
	}
	// What a stop left behind goes at the next start.
	_ = c.Close()
	left := filepath.Join(p.options.Dir, dirObjects, "ab", strings.Repeat("ab", 16))
	must(0, os.MkdirAll(filepath.Dir(left), 0o700))
	must(0, os.WriteFile(left, []byte("x"), 0o600))
	must(0, os.Mkdir(filepath.Join(p.options.Dir, prefixCopy+"x"), 0o700))
	c = p.open()
	if files := objectFiles(t, p.options.Dir); len(files) != 1 {
		t.Error(files)
	}
	if got, err := read(c, runA, intake.FileState, "r"); err != nil || len(got) == 0 {
		t.Error("the sweep took too much", err)
	}
	if copies := must(filepath.Glob(filepath.Join(p.options.Dir, prefixCopy+"*"))); len(copies) != 0 {
		t.Error(copies)
	}
}

func TestTheQuotaCutsARunOff(t *testing.T) {
	p := newPlace(t)
	p.options.Quota = 300_000
	c := p.open()
	k, neighbour := p.keeper(c, runA, 1, spool1), p.keeper(c, runB, 1, spool2)
	k.send(start())
	k.body(random(200_000))
	large := random(200_000)
	if err := c.PutBody(t.Context(), k.who, digestOf(large), bytes.NewReader(large)); !intake.IsCode(err, intake.CodeCut) {
		t.Fatal(err)
	}
	if files := objectFiles(t, p.options.Dir); len(files) != 1 {
		t.Errorf("the refused body left something: %d files", len(files))
	}
	// Small ones are refused too: a run that was cut off stays so.
	if err := c.PutBody(t.Context(), k.who, digestOf([]byte("x")), strings.NewReader("x")); !intake.IsCode(err, intake.CodeCut) {
		t.Error(err)
	}
	// What has happened is still taken, and the answer says that the run is cut off.
	if taken := k.send(event("on its way")); taken.Cut != intake.CutQuota {
		t.Errorf("%+v", taken)
	}
	if taken := neighbour.send(start()); taken.Cut != "" {
		t.Error("the neighbour is cut off", taken)
	}
	neighbour.body([]byte("x"))
	_ = c.Close()
	c = p.open()
	k.core = c
	if w := k.hello(); w.Cut != intake.CutQuota {
		t.Errorf("a new start forgot it: %+v", w)
	}
	if err := c.RaiseQuota(t.Context(), runA, 1_000_000, record.Actor{Kind: "person", VouchedBy: "cluster"}); err == nil {
		t.Error("somebody without a name raised the quota")
	}
	if w := k.hello(); w.Cut == "" {
		t.Error("the refused change took effect")
	}
	if err := c.RaiseQuota(t.Context(), runA, 1_000_000, person); err != nil {
		t.Fatal(err)
	}
	if w := k.hello(); w.Cut != "" || w.Quota != 1_000_000 {
		t.Errorf("%+v", w)
	}
	k.body(large)
	k.send(end("completed"))
	got := summaries(t, c, runA)
	if strings.Count(got, "is cut off") != 1 || strings.Count(got, "was changed") != 1 {
		t.Error(got)
	}
	for _, r := range records(t, c, runA) {
		if text, _ := r.Get("summary").Text(); strings.Contains(text, "was changed") {
			if actor, state := r.Actor(); state != record.ActorKnown || actor != person {
				t.Error("the record does not say who raised the quota", actor)
			}
		}
	}
	if verdict := good(t, c, runA); !verdict.Passed() {
		t.Error(verdict.Faults)
	}
}

func TestRecordsCountAndHaveAnEnd(t *testing.T) {
	p := newPlace(t)
	p.options.Quota = 2000
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	var taken intake.Taken
	for range 5 {
		taken = k.send(event(strings.Repeat("x", 200)))
	}
	if taken.Cut != intake.CutQuota {
		t.Errorf("%+v", taken)
	}
	// A keeper that goes on all the same is stopped.
	c.space.runs[runA].used += overQuota
	if _, err := k.batch(k.at+1, event("on and on")); !intake.IsCode(err, intake.CodeCut) {
		t.Error(err)
	}
	// An upload that has no room is refused, and cuts nothing off.
	if _, err := c.Put(t.Context(), runB, intake.FileUpload, "in", bytes.NewReader(random(5000))); !intake.IsCode(err, intake.CodeCut) {
		t.Error(err)
	}
	if w := p.keeper(c, runB, 1, spool2).hello(); w.Cut != "" || w.Used != 0 {
		t.Errorf("%+v", w)
	}
}

func TestAFullDisk(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	reserve := filepath.Join(p.options.Dir, fileReserve)
	if info, err := os.Stat(reserve); err != nil || info.Size() != 1<<20 {
		t.Fatal(info, err)
	}
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	p.room.Store(1<<20 - 1)
	if err := c.PutBody(t.Context(), k.who, digestOf([]byte("x")), strings.NewReader("x")); !intake.IsCode(err, intake.CodeCut) {
		t.Error(err)
	}
	if _, err := c.Hello(t.Context(), intake.Keeper{Run: runB, Number: 1}, intake.Hello{Spool: spool2}); !intake.IsCode(err, intake.CodeCut) {
		t.Error("a new run began on a full disk", err)
	}
	if taken := k.send(event("one")); taken.Cut != intake.CutFull || !c.Status().Full {
		t.Errorf("%+v", taken)
	}
	// Now not even a record fits. The reserve is given free, and nothing was confirmed that is not there.
	broken := p.failing(c)
	broken.early = syscall.ENOSPC
	if _, err := k.batch(k.at+1, event("two")); !intake.IsCode(err, intake.CodeUnavailable) {
		t.Error(err)
	}
	if _, err := os.Stat(reserve); !errors.Is(err, os.ErrNotExist) {
		t.Error("the reserve is still held", err)
	}
	broken.early = nil
	k.send(event("two"), end("interrupted"))
	// Room for one reserve is not enough; for two it is, and the reserve is held again.
	p.room.Store(2<<20 - 1)
	if !c.Status().Full {
		t.Error("the disk has room too soon")
	}
	p.room.Store(2 << 20)
	if c.Status().Full {
		t.Error("the disk is full for ever")
	}
	if info, err := os.Stat(reserve); err != nil || info.Size() != 1<<20 {
		t.Error(info, err)
	}
	if got := summaries(t, c, runA); got != "Run started|one|two|Run interrupted" {
		t.Error(got)
	}
	k.body([]byte("x"))
}

func TestAPartOfARecordThatIsNotKeptStopsTheRecord(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	large := event("large")
	large.Event.Attrs = record.ObjectValue(record.Field("text", record.TextValue(strings.Repeat("x", 40_000))))
	// Nothing can be made in the folder of the objects.
	objects := filepath.Join(p.options.Dir, dirObjects)
	must(0, os.Chmod(objects, 0o500))
	_, err := k.batch(2, large)
	must(0, os.Chmod(objects, 0o700))
	if !intake.IsCode(err, intake.CodeUnavailable) {
		t.Errorf("a disk that fails made a loss of the event: %v", err)
	}
	k.send(large)
	all := records(t, c, runA)
	name, _ := all[1].Get("attrs_blob").Get("sha256").Text()
	if got, err := io.ReadAll(must(c.OpenBody(t.Context(), runA, name))); err != nil || len(got) < 40_000 {
		t.Error(len(got), err)
	}
}

func TestADeletedRunLeavesItsTombstoneOnly(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	k.body([]byte("body"))
	p.put(c, runB, intake.FileState, "s", []byte("of another run"))
	d := Deletion{Right: "log.delete", Reason: "asked by the person", Actor: person}
	if err := c.Delete(t.Context(), runA, d); !errors.Is(err, record.ErrRunLives) {
		t.Error("a live run was deleted", err)
	}
	k.send(end("completed"))
	for _, wrong := range []Deletion{{Right: "r", Actor: person}, {Reason: "r", Actor: person}, {Right: "r", Reason: "r"}} {
		if err := c.Delete(t.Context(), runA, wrong); err == nil {
			t.Errorf("%+v was enough", wrong)
		}
	}
	if err := c.Delete(t.Context(), runA, d); err != nil {
		t.Fatal(err)
	}
	if files := objectFiles(t, p.options.Dir); len(files) != 1 {
		t.Errorf("%d files are left", len(files))
	}
	entry, _, _ := c.lastEntry(t.Context())
	body := must(record.Parse(entry.Body, record.MaxLine))
	right, _ := body.Get("authorisedBy").Text()
	if entry.Kind != "tombstone" || right != d.Right || body.Get("chainHead").Kind() != record.Text {
		t.Errorf("%s", entry.Body)
	}
	if digest, _ := body.Get("said").Text(); len(digest) != 103 || bytes.Contains(entry.Body, []byte(person.ID)) || bytes.Contains(entry.Body, []byte(d.Reason)) {
		t.Errorf("the tombstone says who it was: %s", entry.Body)
	}
	known, _, err := c.Look(t.Context(), runA)
	if err != nil || known.Removed == nil || known.Removed.By != person || known.Removed.Reason != d.Reason {
		t.Errorf("%+v %v", known.Removed, err)
	}
	if verdict, err := c.writer.Check(t.Context(), runA); err != nil || !verdict.Deleted || len(verdict.Faults) != 0 {
		t.Error(verdict, err)
	}
	if _, err := c.Hello(t.Context(), k.who, intake.Hello{Spool: spool1, Acknowledged: 2}); !intake.IsCode(err, intake.CodeGone) {
		t.Error("a deleted run came back", err)
	}
	if _, err := c.Put(t.Context(), runA, intake.FileUpload, "x", strings.NewReader("x")); !intake.IsCode(err, intake.CodeGone) {
		t.Error(err)
	}
	if verdict := good(t, c, runB); len(verdict.Faults) > 1 {
		t.Error(verdict.Faults)
	}
}

func TestADeletionThatWasInterrupted(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	for _, run := range []string{runA, runB} {
		k := p.keeper(c, run, 1, spool1)
		k.send(start(), end("completed"))
		k.body([]byte("body"))
	}
	// Both were marked; only for the first the log has the tombstone.
	must(0, c.state.exec("UPDATE runs SET going = 1"))
	must(0, c.writer.Delete(t.Context(), runA, "log.delete"))
	_ = c.Close()
	c = p.open()
	if _, there, _ := c.state.run(runA); there {
		t.Error("the deletion was not finished")
	}
	if row, there, _ := c.state.run(runB); !there || row.going {
		t.Error("a run that the log has is gone")
	}
	if files := objectFiles(t, p.options.Dir); len(files) != 1 {
		t.Errorf("%d files", len(files))
	}
}

func TestARunWithoutAKeeperIsClosed(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	if err := c.Interrupt(t.Context(), runA, "the keeper did not come back"); err != nil {
		t.Fatal(err)
	}
	if _, err := k.batch(2, event("back again")); !intake.IsCode(err, intake.CodeOldKeeper) {
		t.Error(err)
	}
	if err := c.Interrupt(t.Context(), runA, "again"); !errors.Is(err, record.ErrRunEnded) {
		t.Error(err)
	}
	// The next keeper may still collect the result.
	next := p.keeper(c, runA, 2, spool2)
	if w := next.hello(); w.State != intake.RunEnded || w.EndState != "interrupted" || w.EndReason != "" {
		t.Errorf("%+v", w)
	}
	if _, err := c.PutFile(t.Context(), next.who, intake.FileResult, "r", strings.NewReader("x")); err != nil {
		t.Error(err)
	}
}
