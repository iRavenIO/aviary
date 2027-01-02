package core

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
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

const (
	runA   = "run_01HZ0000000000000000000000"
	runB   = "run_01HZ0000000000000000000001"
	spool1 = "11111111111111111111111111111111"
	spool2 = "22222222222222222222222222222222"
)

var person = record.Actor{Kind: "person", ID: "alice@example.com", VouchedBy: "cluster"}

func must[T any](value T, err error) T {
	if err != nil {
		panic(err)
	}
	return value
}

// place is an installation: the volume, and what lies outside of it.
type place struct {
	t       testing.TB
	options Options
	now     atomic.Int64
	// room is what is free on the disk.
	room atomic.Int64
}

func newPlace(t testing.TB) *place {
	t.Helper()
	p := &place{t: t}
	out := t.TempDir()
	p.now.Store(time.Date(2027, 1, 2, 3, 4, 5, 0, time.UTC).UnixMicro())
	p.room.Store(1 << 40)
	keys := must(MakeFileKeys(out))
	p.options = Options{Dir: filepath.Join(t.TempDir(), "volume"), Keys: keys, StoreKey: keys, Marks: FileMarks(filepath.Join(out, "mark")),
		Reserve: 1 << 20, Now: func() time.Time { return time.UnixMicro(p.now.Add(1000)) }, free: func() (int64, error) { return p.room.Load(), nil }}
	return p
}

func (p *place) pass(d time.Duration) { p.now.Add(d.Microseconds()) }

func (p *place) open() *Core {
	p.t.Helper()
	c, err := p.try(p.options)
	if err != nil {
		p.t.Fatal(err)
	}
	return c
}

// try opens a core that may be refused. One that starts is closed with the test.
func (p *place) try(options Options) (*Core, error) {
	c, err := Open(context.Background(), options)
	if err == nil {
		p.t.Cleanup(func() { _ = c.Close() })
	}
	return c, err
}

// keeper is a keeper as it has to be: it counts its items and says what was confirmed.
type keeper struct {
	t     testing.TB
	core  *Core
	who   intake.Keeper
	spool string
	at    int64
	now   *atomic.Int64
}

func (p *place) keeper(c *Core, run string, number int64, spool string) *keeper {
	p.t.Helper()
	k := &keeper{t: p.t, core: c, who: intake.Keeper{Run: run, Number: number}, spool: spool, now: &p.now}
	k.hello()
	return k
}

func (k *keeper) hello() intake.Welcome {
	k.t.Helper()
	w, err := k.core.Hello(context.Background(), k.who, intake.Hello{Spool: k.spool, Acknowledged: k.at})
	if err != nil {
		k.t.Fatal(err)
	}
	k.at = w.Position
	return w
}

func (k *keeper) batch(first int64, items ...intake.Item) (intake.Taken, error) {
	return k.core.Take(context.Background(), k.who, intake.Batch{Spool: k.spool, First: first, Items: items})
}

func (k *keeper) send(items ...intake.Item) intake.Taken {
	k.t.Helper()
	taken, err := k.batch(k.at+1, items...)
	if err != nil || taken.Position != k.at+int64(len(items)) {
		k.t.Fatalf("%+v %v", taken, err)
	}
	k.at = taken.Position
	return taken
}

// beats sends heartbeats, each at its time.
func (k *keeper) beats(n int) {
	k.t.Helper()
	for range n {
		k.now.Add(time.Minute.Microseconds())
		k.send(beat())
	}
}

func (k *keeper) body(content []byte) string {
	k.t.Helper()
	name := digestOf(content)
	if err := k.core.PutBody(context.Background(), k.who, name, bytes.NewReader(content)); err != nil {
		k.t.Fatal(err)
	}
	return name
}

func digestOf(content []byte) string {
	sum := sha256.Sum256(content)
	return hex.EncodeToString(sum[:])
}

func start() intake.Item {
	return intake.Item{Kind: intake.ItemStart, Actor: person, Start: record.Start{HeartbeatSeconds: 60, NoPolicy: true}}
}
func beat() intake.Item { return intake.Item{Kind: intake.ItemHeartbeat} }
func end(state string) intake.Item {
	return intake.Item{Kind: intake.ItemEnd, End: record.End{State: state}}
}

func event(summary string) intake.Item {
	return intake.Item{Kind: intake.ItemEvent, Event: record.Event{Kind: "net", Origin: "host.gateway", Trust: "host", Outcome: "ok",
		Summary: summary, Ts: 1_798_859_045_000_000}}
}

// records gives the records of a run as they are in the log.
func records(t testing.TB, c *Core, run string) []record.Record {
	t.Helper()
	var out []record.Record
	err := c.log.View(context.Background(), func(r record.Reader) error {
		for stored, err := range r.Records(run, 1) {
			if err != nil {
				return err
			}
			out = append(out, must(record.Read(stored.Bytes)))
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return out
}

func summaries(t testing.TB, c *Core, run string) string {
	t.Helper()
	var out []string
	for _, r := range records(t, c, run) {
		text, _ := r.Get("summary").Text()
		out = append(out, text)
	}
	return strings.Join(out, "|")
}

// exported gives the whole file of a run.
func exported(t testing.TB, c *Core, run string, force bool) []byte {
	t.Helper()
	out, err := c.Export(context.Background(), run, force)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = out.Close() }()
	file, err := io.ReadAll(out)
	if err != nil || int64(len(file)) != out.Size {
		t.Fatal(len(file), out.Exported, err)
	}
	return file
}

// good asks the verifier about the exported file, with the keys that the caller knows from elsewhere.
func good(t testing.TB, c *Core, run string) record.Verdict {
	t.Helper()
	return must(record.ReadExport(exported(t, c, run, true))).Verify(record.PolicyHybrid)
}

func TestARunFromItsStartToItsEnd(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	if w := k.hello(); w.State != intake.RunNew || w.Sender != c.sender || w.Quota != defaultQuota || w.Cut != "" {
		t.Errorf("%+v", w)
	}
	body := k.body([]byte("POST /"))
	with := event("with a body")
	with.Event.Blobs = []record.Blob{{Part: "requestBody", Name: body}, {Part: "gone", Name: digestOf(nil)}, {Part: "odd", Name: "x"}}
	hostile := event("hostile")
	hostile.Event.Attrs = must(record.ParsePlain([]byte(`{"ü":1}`), 100))
	child, grandchild := event("child"), event("grandchild")
	child.Parent, grandchild.Parent = 2, 5
	k.send(start(), with, hostile)
	k.send(beat(), child, grandchild)
	unwritable := event("bad kind")
	unwritable.Event.Kind = "nonsense"
	k.send(unwritable, end("completed"))
	if w := k.hello(); w.State != intake.RunEnded || w.Position != 8 || w.EndState != "completed" || w.EndReason != "" {
		t.Errorf("%+v", w)
	}
	all := records(t, c, runA)
	if len(all) != 8 {
		t.Fatal(summaries(t, c, runA))
	}
	blobs := all[1].Get("blobs")
	if long, _ := blobs.Get("requestBody").Get("sha384").Text(); long != record.DigestOf([]byte("POST /")).SHA384 {
		t.Error("the record does not have the second digest", long)
	}
	if fault, _ := blobs.Get("gone").Get("fault").Text(); fault != "missing" {
		t.Error("a body that is not there is named as if it were", fault)
	}
	moved, _ := all[2].Get("attrs_blob").Get("sha256").Text()
	if content := must(io.ReadAll(must(c.OpenBody(t.Context(), runA, moved)))); string(content) != `{"ü":1}` {
		t.Errorf("the part that moved is %q", content)
	}
	for i, want := range map[int]int64{4: 2, 5: 5} {
		if parent, _ := all[i].Get("parent_seq").Whole(); parent != want {
			t.Errorf("record %d has the parent %d and not %d", i+1, parent, want)
		}
	}
	if kind, _ := all[6].Get("kind").Text(); kind != "loss" {
		t.Error("what cannot be recorded left no loss")
	}
	file := exported(t, c, runA, false)
	keys := c.Identity().Keys
	if verdict, ok := must(record.ReadExport(file)).Trusted(record.PolicyHybrid, runA, keys[0].ID(), keys[1].ID()); !ok {
		t.Error(verdict.Faults)
	}
}

func TestAnItemSentTwiceIsWrittenOnce(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start(), event("one"), event("two"))
	for _, first := range []int64{1, 2, 3} {
		items := []intake.Item{start(), event("one"), event("two"), event("three")}[first-1 : 3]
		if taken, err := k.batch(first, items...); err != nil || taken.Position != 3 {
			t.Errorf("%+v %v", taken, err)
		}
	}
	// The first two are known, the third is new.
	if taken, err := k.batch(2, event("one"), event("two"), event("three")); err != nil || taken.Position != 4 {
		t.Errorf("%+v %v", taken, err)
	}
	if got := summaries(t, c, runA); got != "Run started|one|two|three" {
		t.Error(got)
	}
	_, err := k.batch(6, event("too early"))
	var fault *intake.Fault
	if !errors.As(err, &fault) || fault.Code != intake.CodeGap || fault.Position != 4 {
		t.Error(err)
	}
	// A refusal in the middle says how far it came, and the rest is not lost.
	_, err = k.batch(5, event("four"), start(), event("five"))
	if !errors.As(err, &fault) || fault.Code != intake.CodeRefused || fault.Position != 5 {
		t.Error(err)
	}
	if got := summaries(t, c, runA); got != "Run started|one|two|three|four" {
		t.Error(got)
	}
}

func TestTwoKeepersOfOneRun(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	old := p.keeper(c, runA, 1, spool1)
	old.send(start(), event("one"))
	p.pass(time.Minute)
	young := p.keeper(c, runA, 2, spool2)
	if w := young.hello(); w.State != intake.RunLive || w.Position != 0 {
		t.Errorf("%+v", w)
	}
	refused := func(name, code string, err error) {
		t.Helper()
		if !intake.IsCode(err, code) {
			t.Errorf("%s: %v", name, err)
		}
	}
	_, err := old.batch(3, event("late"))
	refused("items of the old", intake.CodeOldKeeper, err)
	_, err = c.Hello(t.Context(), old.who, intake.Hello{Spool: spool1, Acknowledged: 2})
	refused("the hello of the old", intake.CodeOldKeeper, err)
	refused("a body of the old", intake.CodeOldKeeper, c.PutBody(t.Context(), old.who, digestOf([]byte("x")), strings.NewReader("x")))
	_, err = c.PutFile(t.Context(), old.who, intake.FileState, "s", strings.NewReader("x"))
	refused("a file of the old", intake.CodeOldKeeper, err)
	_, _, err = c.OpenFile(t.Context(), old.who, intake.FileState, "s")
	refused("a file for the old", intake.CodeOldKeeper, err)
	_, err = c.Files(t.Context(), old.who)
	refused("the list for the old", intake.CodeOldKeeper, err)
	_, err = c.SignKeys(t.Context(), old.who, intake.KeyRequest{Seconds: 1})
	refused("keys of the old", intake.CodeOldKeeper, err)
	_, err = c.Take(t.Context(), intake.Keeper{Run: runA, Number: 3}, intake.Batch{Spool: spool1, First: 1, Items: []intake.Item{event("x")}})
	refused("a new one that said nothing", intake.CodeHello, err)
	_, err = c.Hello(t.Context(), young.who, intake.Hello{Spool: spool1})
	refused("another spool under one number", intake.CodeOtherSpool, err)
	_, err = c.Take(t.Context(), young.who, intake.Batch{Spool: spool1, First: 1, Items: []intake.Item{event("x")}})
	refused("items of another spool", intake.CodeOtherSpool, err)
	young.send(intake.Item{Kind: intake.ItemInterrupt})
	all := records(t, c, runA)
	if len(all) != 3 {
		t.Fatal(summaries(t, c, runA))
	}
	what, _ := all[2].Attr("what").Text()
	from, _ := all[2].Attr("fromTs").Whole()
	to, _ := all[2].Attr("toTs").Whole()
	if what != "batch" || to-from < time.Minute.Microseconds() {
		t.Errorf("the loss between two keepers is %q from %d to %d", what, from, to)
	}
	if verdict := good(t, c, runA); fmt.Sprint(verdict.Faults) == "[]" || len(verdict.Faults) != 1 || verdict.Faults[0].Kind != "not-ended" {
		t.Error(verdict.Faults)
	}
	// Sent again, an interrupt that left no record is known as well.
	if taken, err := young.batch(1, intake.Item{Kind: intake.ItemInterrupt}); err != nil || taken.Position != 1 {
		t.Error(taken, err)
	}
}

func TestAKeeperOfTheMiddleOfAWriting(t *testing.T) {
	// The old keeper begins to send a body, and the new one takes over before its end.
	p := newPlace(t)
	c := p.open()
	old := p.keeper(c, runA, 1, spool1)
	content := []byte("a body of the old one")
	slow := io.MultiReader(bytes.NewReader(content[:5]), readerFunc(func([]byte) (int, error) {
		p.keeper(c, runA, 2, spool2)
		return 0, io.EOF
	}), bytes.NewReader(content[5:]))
	if err := c.PutBody(t.Context(), old.who, digestOf(content), slow); !intake.IsCode(err, intake.CodeOldKeeper) {
		t.Error(err)
	}
	if left := objectFiles(t, p.options.Dir); len(left) != 0 {
		t.Error("it left a file", left)
	}
}

type readerFunc func([]byte) (int, error)

func (f readerFunc) Read(p []byte) (int, error) { return f(p) }

func objectFiles(t testing.TB, dir string) []string {
	t.Helper()
	var out []string
	_ = filepath.WalkDir(filepath.Join(dir, dirObjects), func(path string, d os.DirEntry, err error) error {
		if err == nil && !d.IsDir() {
			out = append(out, path)
		}
		return err
	})
	return out
}

func TestLiveRunsAreSealed(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	seals := func(run string) (n int) {
		_ = c.log.View(t.Context(), func(r record.Reader) error {
			for range r.Seals(run, false) {
				n++
			}
			return nil
		})
		return n
	}
	k.send(start())
	k.beats(4)
	if n := seals(runA); n != 0 {
		t.Errorf("%d seals after four heartbeats", n)
	}
	k.beats(1)
	if n := seals(runA); n != 1 {
		t.Errorf("%d seals after five heartbeats", n)
	}
	if head, has := c.marker.head(runA); !has || head.Seq != 6 {
		t.Errorf("the mark of the live run is %+v", head)
	}
	if err := c.marker.write(t.Context()); err != nil {
		t.Fatal(err)
	}
	outside := must(markOf(must(p.options.Marks.Load(t.Context())), c.markKey))
	if outside.Sender != c.sender || outside.Runs[runA].Seq != 6 || outside.Install.Seq == 0 {
		t.Errorf("%+v", outside)
	}
	k.send(end("completed"))
	if _, has := c.marker.head(runA); has {
		t.Error("an ended run has a mark")
	}
	if verdict := good(t, c, runA); !verdict.Passed() {
		t.Error(verdict.Faults)
	}
}

func TestWithoutAKeyNothingStarts(t *testing.T) {
	for _, name := range []string{fileMLDSA, fileECDSA, fileStore} {
		p := newPlace(t)
		path := filepath.Join(string(p.options.Keys.(FileKeys)), name)
		key := must(os.ReadFile(path))
		for what, change := range map[string]func() error{
			"gone":    func() error { return os.Remove(path) },
			"too few": func() error { return os.WriteFile(path, key[1:], 0o600) },
		} {
			if err := change(); err != nil {
				t.Fatal(err)
			}
			if c, err := Open(t.Context(), p.options); err == nil {
				t.Errorf("it started with %s %s", name, what)
				_ = c.Close()
			}
			_ = os.WriteFile(path, key, 0o600)
		}
	}
	// Another key of the store: nothing would open, so nothing begins.
	p := newPlace(t)
	_ = p.open().Close()
	path := filepath.Join(string(p.options.Keys.(FileKeys)), fileStore)
	other := make([]byte, 32)
	_, _ = rand.Read(other)
	_ = os.WriteFile(path, other, 0o600)
	if _, err := p.try(p.options); err == nil {
		t.Error("it started with another key of the store")
	}
	if _, err := MakeFileKeys(string(p.options.Keys.(FileKeys))); err == nil {
		t.Error("new keys were written over the old")
	}
}

func TestTwoCoresNeverHaveOneVolume(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	if _, err := p.try(p.options); !errors.Is(err, ErrInUse) {
		t.Error(err)
	}
	if err := c.Close(); err != nil {
		t.Fatal(err)
	}
	again := p.open()
	if again.sender != c.sender {
		t.Error("a new start is a new sender")
	}
	if _, err := c.Take(t.Context(), intake.Keeper{Run: runA, Number: 1}, intake.Batch{}); err == nil {
		t.Error("a closed core took items")
	}
	if err := again.Close(); err != nil || again.Close() != nil {
		t.Error(err)
	}
}

func TestTheWireOverTheCore(t *testing.T) {
	p := newPlace(t)
	p.now.Store(time.Now().UnixMicro()) // the other side of the wire has the clock of the machine
	p.options.Origin = func(_ context.Context, run string) (Origin, error) {
		if run == runA {
			return Origin{Creator: "alice", Created: time.Unix(1, 0)}, nil
		}
		return Origin{Creator: "alice", Created: time.Unix(1, 0), Resumes: runA}, nil
	}
	c := p.open()
	client := dial(t, c, intake.Keeper{Run: runA, Number: 1})
	ctx := t.Context()
	if _, err := client.Hello(ctx, intake.Hello{Spool: spool1}); err != nil {
		t.Fatal(err)
	}
	if err := client.PutBody(ctx, digestOf([]byte("b")), strings.NewReader("b")); err != nil {
		t.Error(err)
	}
	if err := client.PutBody(ctx, digestOf([]byte("b")), strings.NewReader("c")); !intake.IsCode(err, intake.CodeMalformed) {
		t.Error("another content was confirmed under a digest that is there", err)
	}
	if err := client.PutBody(ctx, digestOf([]byte("d")), strings.NewReader("c")); !intake.IsCode(err, intake.CodeMalformed) {
		t.Error("another content was kept", err)
	}
	if taken, err := client.Send(ctx, intake.Batch{Spool: spool1, First: 1, Items: []intake.Item{start(), beat(), end("completed")}}); err != nil || taken.Position != 3 {
		t.Error(taken, err)
	}
	if _, err := client.PutFile(ctx, intake.FileState, intake.StateName, strings.NewReader("state")); err != nil {
		t.Error(err)
	}
	later := dial(t, c, intake.Keeper{Run: runB, Number: 1})
	if _, err := later.Hello(ctx, intake.Hello{Spool: spool2}); err != nil {
		t.Fatal(err)
	}
	if got := must(io.ReadAll(must(later.OpenFile(ctx, intake.FileState, intake.StateName)))); string(got) != "state" {
		t.Errorf("%q", got)
	}
	if verdict := good(t, c, runA); !verdict.Passed() {
		t.Error(verdict.Faults)
	}
}
