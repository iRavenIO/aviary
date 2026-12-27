package record

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"
	"testing"
)

const (
	testStart = int64(1766000000000000)
	minute    = int64(60_000_000)
)

// bench is a Writer over a store in memory, with a clock and keys that a test sets.
type bench struct {
	*Writer
	t     *testing.T
	store *memStore
	now   int64
	keys  func() ([]Signer, error)
	kept  map[string][]byte
	told  []string
}

func (b *bench) Keep(d Digest, content []byte) error {
	if b.kept == nil {
		return errors.New("the store is full")
	}
	b.kept[d.SHA256] = content
	return nil
}

func newBench(t *testing.T) *bench {
	t.Helper()
	signers := readKeys(t)[0].signers
	b := &bench{t: t, store: newMemStore(), now: testStart, kept: map[string][]byte{},
		keys: func() ([]Signer, error) { return signers, nil }}
	b.Writer = b.another()
	b.must(b.NewRun(t.Context(), testRun))
	return b
}

// another is a second writer on the same log, as another process has it.
func (b *bench) another() *Writer {
	b.t.Helper()
	w, err := NewWriter(b.t.Context(), WriterOptions{Store: b.store, Blobs: b, SealEvery: 2,
		Keys: func() ([]Signer, error) { return b.keys() }, Clock: func() int64 { return b.now },
		Unsealed: func(run, why string) { b.told = append(b.told, run+": "+why) }})
	b.must(err)
	return w
}

func (b *bench) must(err error) {
	b.t.Helper()
	if err != nil {
		b.t.Fatal(err)
	}
}

func (b *bench) ok(_ any, err error) {
	b.t.Helper()
	b.must(err)
}

func (b *bench) start() {
	b.t.Helper()
	b.ok(b.Start(b.t.Context(), testRun, Start{HeartbeatSeconds: 60, NoPolicy: true}, Actor{Kind: "system", VouchedBy: "cluster"}))
}

func (b *bench) beat() {
	b.t.Helper()
	b.now += minute
	b.ok(b.Heartbeat(b.t.Context(), testRun))
}

func (b *bench) end() {
	b.t.Helper()
	b.now += minute
	b.ok(b.End(b.t.Context(), testRun, End{State: "completed"}))
}

func (b *bench) net() {
	b.t.Helper()
	b.ok(b.Append(b.t.Context(), testRun, netEvent()))
}

func netEvent() Event {
	return Event{Kind: "net", Origin: "host.gateway", Trust: "host", Outcome: "ok", Summary: "GET example.com"}
}

// verdict checks the faults and the warnings of a run.
func (b *bench) verdict(faults, warnings string) Verdict {
	b.t.Helper()
	got, err := b.Check(b.t.Context(), testRun)
	b.must(err)
	if kindsOf(got.Faults) != faults || kindsOf(got.Warnings) != warnings {
		b.t.Errorf("got %s and %s, want %q and %q", show(got.Faults), show(got.Warnings), faults, warnings)
	}
	return got
}

func (b *bench) entries(kind string) (out []InstallEntry) {
	for _, e := range b.store.state.install {
		if e.Kind == kind {
			out = append(out, e)
		}
	}
	return out
}

func noKeys() ([]Signer, error) { return nil, errors.New("the Secret is not mounted") }

func TestAWholeRun(t *testing.T) {
	b := newBench(t)
	b.start()
	b.net()
	b.verdict("", "unsealed-tail")
	b.beat()
	if len(b.store.state.seals[testRun]) != 0 {
		t.Error("the first heartbeat was sealed")
	}
	b.beat()
	if got := b.verdict("", ""); *got.SealedThrough != 4 {
		t.Errorf("sealed through %d", *got.SealedThrough)
	}
	b.net()
	b.ok(b.Sleep(t.Context(), testRun))
	b.now += 600 * minute
	b.ok(b.Wake(t.Context(), testRun))
	b.end()
	got := b.verdict("", "")
	if got.Records != 8 || *got.SealedThrough != 8 || len(got.SignedBy) != 2 {
		t.Errorf("got %+v", got)
	}
	var file bytes.Buffer
	exported, err := b.Export(t.Context(), testRun, &file, false)
	b.must(err)
	read, err := ReadExport(file.Bytes())
	b.must(err)
	if _, ok := read.Trusted(PolicyHybrid, testRun, readKeys(t)[0].public[0].ID(), readKeys(t)[0].public[1].ID()); !ok {
		t.Error("the file is not trusted")
	}
	if e := b.entries("export"); len(e) != 1 || !bytes.Contains(e[0].Body, []byte(exported.Digest)) ||
		exported.Digest != hashName+DigestOf(file.Bytes()).SHA384 {
		t.Error("the digest of the file is not in the installation log")
	}
	b.must(b.NotePolicy(t.Context(), &Policy{ID: "team", Version: "1", Source: "cluster", SHA384: strings.Repeat("b", 96)}))
	b.must(b.NotePolicy(t.Context(), nil))
	b.verdict("", "")
}

func TestTheOrderOfARun(t *testing.T) {
	b, ctx := newBench(t), t.Context()
	is := func(want, got error) {
		t.Helper()
		if !errors.Is(got, want) {
			t.Errorf("got %v, want %v", got, want)
		}
	}
	other := "run_01HZ0000000000000000000001"
	_, err := b.Append(ctx, other, netEvent())
	is(ErrNoRun, err)
	is(ErrRefused, b.NewRun(ctx, "run_1"))
	is(ErrRunExists, b.NewRun(ctx, testRun))
	_, err = b.Heartbeat(ctx, testRun)
	is(ErrNotStarted, err)
	_, err = b.Start(ctx, testRun, Start{HeartbeatSeconds: 60}, Actor{})
	is(ErrRefused, err)
	_, err = b.End(ctx, testRun, End{State: "gone"})
	is(ErrRefused, err)
	b.start()
	_, err = b.Start(ctx, testRun, Start{HeartbeatSeconds: 60}, Actor{Kind: "system", VouchedBy: "cluster"})
	is(ErrRunStarted, err)
	is(ErrRunLives, b.Delete(ctx, testRun, "admin"))
	_, err = b.Export(ctx, testRun, &bytes.Buffer{}, false)
	if err == nil {
		t.Error("a live run was exported without force")
	}
	for _, e := range []Event{markerEvent(HeartbeatAttrs(), "", nil), {DeviceID: testDevice}, {Seq: 3}, {RunID: testRun}, {Prev: Hash{1}},
		{Kind: kindSystem, Trust: trustHost, Attrs: SealUnavailableAttrs("x")}} {
		_, err = b.Append(ctx, testRun, netEvent(), e)
		is(ErrRefused, err)
	}
	if n := len(b.store.state.records[testRun]); n != 1 {
		t.Errorf("a refused batch left %d records", n-1)
	}
	b.end()
	_, err = b.Heartbeat(ctx, testRun)
	is(ErrRunEnded, err)
	_, err = b.End(ctx, testRun, End{State: "failed"})
	is(ErrRunEnded, err)
	is(ErrRunEnded, b.Interrupt(ctx, testRun, nil))
	b.must(b.Delete(ctx, testRun, "admin"))
	is(ErrRunExists, b.NewRun(ctx, testRun))
	is(ErrNoRun, b.Delete(ctx, testRun, "admin"))
	_, err = NewWriter(ctx, WriterOptions{Store: b.store, DeviceID: testDevice})
	if err == nil {
		t.Error("a log took another sender")
	}
}

func TestWhatCannotBeRecordedIsALoss(t *testing.T) {
	b := newBench(t)
	b.start()
	bad := netEvent()
	bad.Kind = "x\xff" + strings.Repeat("y", 40000)
	b.ok(b.Observe(t.Context(), testRun, netEvent(), bad, netEvent()))
	b.kept = nil
	large := netEvent()
	large.Attrs = ObjectValue(Field("text", TextValue(strings.Repeat("x", 40000))))
	b.ok(b.Observe(t.Context(), testRun, large))
	if got := b.verdict("", "unsealed-tail"); got.Records != 5 || got.Losses["event"] != 2 {
		t.Errorf("got %+v", got)
	}
	// Without any store the record says that its attributes were left out.
	b.Blobs = nil
	b.ok(b.Append(t.Context(), testRun, large))
	last := b.store.state.records[testRun][5]
	if !bytes.Contains(last.Bytes, []byte(`"attrs_omitted":true`)) {
		t.Errorf("got %s", last.Bytes)
	}
}

func TestAClockThatStepsBack(t *testing.T) {
	b := newBench(t)
	b.start()
	b.beat()
	from := b.now
	b.now -= 3600 * 1_000_000
	// The loss began before the step and is written after it.
	b.must(b.Lose(t.Context(), testRun, Loss{What: "row", Count: 2, FromTs: from, Reason: "full"}))
	b.must(b.Lose(t.Context(), "", Loss{What: "unbound", Count: 1, FromTs: from, Reason: "full"}))
	b.beat() // sealed: the interval counts heartbeats and not the time
	if got := b.verdict("", ""); got.Losses["row"] != 1 || *got.SealedThrough != 4 {
		t.Errorf("got %+v", got)
	}
	b.now = -5
	b.must(b.Lose(t.Context(), testRun, Loss{What: "row", Count: 1, Reason: "\xff"}))
	b.end()
	b.verdict("", "")
	if e := b.entries("loss"); len(e) != 1 || !bytes.Contains(e[0].Body, []byte(fmt.Sprintf(`"toTs":%d`, from))) {
		t.Errorf("the entry of a loss: %v", e)
	}
	// A step forward is a gap, as the contract says.
	c := newBench(t)
	c.start()
	c.now += 600 * minute
	c.beat()
	c.verdict("heartbeat-gap", "unsealed-tail")
}

func TestLateRecords(t *testing.T) {
	b := newBench(t)
	b.start()
	b.end()
	b.now += minute
	b.ok(b.Append(t.Context(), testRun, netEvent(), netEvent()))
	b.must(b.Lose(t.Context(), testRun, Loss{What: "row", Count: 1, FromTs: b.now, Reason: "full"}))
	if n := len(b.store.state.seals[testRun]); n != 3 {
		t.Errorf("%d seals, one for the end and one for each write", n)
	}
	b.verdict("", "")

	// Somebody else put a record behind the end. What this writer adds must not sign it.
	b.foreign()
	b.ok(b.Append(t.Context(), testRun, netEvent()))
	if n := len(b.store.state.seals[testRun]); n != 3 {
		t.Error("a late seal signed a record of somebody else")
	}
	if got := b.verdict("unsealed-tail", ""); *got.Faults[0].Seq != 6 {
		t.Errorf("got %s", show(got.Faults))
	}
	if err := b.Seal(t.Context(), testRun); !errors.Is(err, ErrNotSealed) {
		t.Errorf("a program sealed it: %v", err)
	}
	b.must(b.Reseal(t.Context(), testRun))
	b.verdict("", "")
}

// foreign adds a record with a right link past the Writer, as somebody with the disk can.
func (b *bench) foreign() {
	b.t.Helper()
	b.must(b.store.Update(b.t.Context(), func(tx Tx) error {
		_, err := (&batch{Writer: b.Writer, tx: tx, now: b.now}).add(testRun, netEvent())
		return err
	}))
}

func TestNoKeys(t *testing.T) {
	b := newBench(t)
	good := b.keys
	b.keys = noKeys
	b.start()
	b.beat()
	b.beat()
	b.beat()
	b.verdict("seal-unavailable", "")
	if n := len(b.store.state.records[testRun]); n != 5 {
		t.Errorf("%d records: the note is written once", n)
	}
	if e := b.entries(entrySealUnavailable); len(e) != 1 || !bytes.Contains(e[0].Body, []byte("the Secret is not mounted")) {
		t.Errorf("entries: %v", e)
	}
	if len(b.told) != 2 {
		t.Errorf("told %q", b.told)
	}
	b.end()
	b.ok(b.Append(t.Context(), testRun, netEvent()))
	if err := b.SealWaiting(t.Context()); !errors.Is(err, ErrNotSealed) {
		t.Errorf("got %v", err)
	}
	b.keys = good
	b.must(b.SealWaiting(t.Context()))
	if got := b.verdict("seal-unavailable", ""); got.SealedThrough == nil || *got.SealedThrough != 7 {
		t.Errorf("not all is sealed: %+v", got)
	}

	// Late records while the keys are away wait for them, and a later write joins them.
	c := newBench(t)
	c.start()
	c.end()
	c.keys = noKeys
	c.net()
	c.net()
	c.keys = good
	c.net()
	if got := c.verdict("", ""); *got.SealedThrough != 5 {
		t.Errorf("got %+v", got)
	}

	// Somebody else wrote while they waited: nobody signs that.
	c.keys = noKeys
	c.net()
	c.foreign()
	c.keys = good
	c.must(c.SealWaiting(t.Context()))
	if got := c.verdict("seal-unavailable", ""); *got.SealedThrough != 5 {
		t.Errorf("got %+v", got)
	}

	// After a new start of the program nobody knows what was its own.
	d := newBench(t)
	d.start()
	d.end()
	d.keys = noKeys
	d.net()
	d.keys = good
	d.Writer = d.another()
	d.must(d.SealWaiting(t.Context()))
	d.net()
	if got := d.verdict("seal-unavailable", ""); *got.SealedThrough != 2 {
		t.Errorf("got %+v", got)
	}
}

func TestKeysThatMakeNoSeal(t *testing.T) {
	b := newBench(t)
	good, _ := b.keys()
	for _, signers := range [][]Signer{{good[0]}, {good[1]}, {brokenSigner{good[0]}, good[1]}, {}} {
		c := newBench(t)
		c.keys = func() ([]Signer, error) { return signers, nil }
		c.start()
		c.end()
		c.verdict("seal-unavailable", "")
		if len(c.store.state.seals[testRun]) != 0 {
			t.Error("a seal that no verifier takes was stored")
		}
	}
	// New keys: the check begins at the first record, and both pairs are named.
	b.start()
	b.beat()
	b.beat()
	b.keys = func() ([]Signer, error) { return readKeys(t)[1].signers, nil }
	b.beat()
	b.beat()
	b.end()
	if got := b.verdict("", ""); len(got.SignedBy) != 4 || len(b.entries(entryKeyMade)) != 4 {
		t.Errorf("signed by %v", got.SignedBy)
	}
}

// Whoever changes the store gets no seal over what he did, as far as the seal below still stands.
func TestAChangedHistoryIsNotSealed(t *testing.T) {
	other := func(e StoredRecord) []byte {
		return bytes.Replace(e.Bytes, []byte("example.com"), []byte("example.org"), 1)
	}
	for name, change := range map[string]func(*memState){
		"bytes": func(s *memState) { r := s.records[testRun]; r[4].Bytes = other(r[4]) },
		"bytes and hash": func(s *memState) {
			r := s.records[testRun]
			r[4].Bytes = other(r[4])
			r[4].Hash = HashOf(r[4].Bytes).String()
		},
		"the sealed record": func(s *memState) {
			r := s.records[testRun]
			r[3].Bytes = bytes.Replace(r[3].Bytes, []byte("Run"), []byte("Ran"), 1)
		},
		"removed":    func(s *memState) { r := s.records[testRun]; s.records[testRun] = slices.Delete(slices.Clone(r), 4, 5) },
		"seq column": func(s *memState) { s.records[testRun][5].Seq = 7 },
		"damaged seal": func(s *memState) {
			s.seals[testRun] = append(s.seals[testRun], bytes.Replace(s.seals[testRun][0], []byte(`"seq":4`), []byte(`"seq":5`), 1))
		},
		"seal of another run": func(s *memState) { s.seals[testRun] = append(s.seals[testRun], s.seals[""][0]) },
		"ended run opened again": func(s *memState) {
			e, err := MakeInstallEntry(int64(len(s.install))+1, 1, entryRunHead, new(testRun), mustHash(s.install[len(s.install)-1].Hash))
			if err != nil {
				panic(err)
			}
			s.install = append(s.install, e)
		},
	} {
		t.Run(name, func(t *testing.T) {
			b := newBench(t)
			b.start()
			b.net()
			b.beat()
			b.beat()
			b.net()
			b.net()
			change(&b.store.state)
			seals := len(b.store.state.seals[testRun])
			b.beat()
			b.beat()
			if n := len(b.store.state.seals[testRun]); n != seals {
				t.Error("the changed history was sealed")
			}
			if e := b.entries(entrySealUnavailable); len(e) != 1 || !bytes.Contains(e[0].Body, []byte("history changed")) {
				t.Errorf("no note: %v", b.told)
			}
			if err := b.Reseal(t.Context(), testRun); !errors.Is(err, ErrNotSealed) {
				if name != "damaged seal" && name != "seal of another run" {
					t.Errorf("a whole check passed: %v", err)
				}
			}
		})
	}
	for name, change := range map[string]func(*memState){
		"body":    func(s *memState) { s.install[1].Body = []byte(`{"kind":"key-made","ts":1}`) },
		"kind":    func(s *memState) { s.install[2].Kind = "loss" },
		"removed": func(s *memState) { s.install = s.install[:1] },
	} {
		t.Run("installation log, "+name, func(t *testing.T) {
			b := newBench(t)
			b.start()
			b.beat()
			b.beat()
			b.must(b.NotePolicy(t.Context(), nil))
			b.store.state.install = slices.Clone(b.store.state.install)
			change(&b.store.state)
			b.beat()
			b.beat()
			if n := len(b.store.state.seals[""]); n != 1 {
				t.Error("the changed installation log was sealed")
			}
			if len(b.entries(entrySealUnavailable)) != 1 {
				t.Error("no note")
			}
		})
	}
}

func mustHash(text string) Hash {
	hash, ok := ParseHash(text)
	if !ok {
		panic(text)
	}
	return hash
}

func TestADeletedRun(t *testing.T) {
	for _, sealed := range []bool{true, false} {
		b := newBench(t)
		b.start()
		b.end()
		warning := ""
		if !sealed {
			b.keys = noKeys
			warning = "unproven-deletion"
		}
		b.must(b.Delete(t.Context(), testRun, "admin"))
		if got := b.verdict("", warning); !got.Deleted {
			t.Error("not deleted")
		}
		if len(b.store.state.records[testRun]) != 0 || len(b.store.state.seals[testRun]) != 1 {
			t.Error("the records go and the seals stay")
		}
		// A loss of a run that is gone goes into the installation log.
		b.must(b.Lose(t.Context(), testRun, Loss{What: "row", Count: 1, FromTs: b.now, Reason: "full"}))
		if e := b.entries("loss"); len(e) != 1 || e[0].RunID == nil {
			t.Error("no entry of the loss")
		}
		if !sealed {
			continue
		}
		var file bytes.Buffer
		b.ok(b.Export(t.Context(), testRun, &file, false))
		read, err := ReadExport(file.Bytes())
		b.must(err)
		if got := read.Verify(PolicyHybrid); !got.Passed() || !got.Deleted || got.Unproven() {
			t.Errorf("the file: %s", show(got))
		}
	}
}

func TestTheSeqColumnIsChecked(t *testing.T) {
	b := newBench(t)
	b.start()
	b.net()
	b.end()
	b.store.state.records[testRun][2].Seq = 9
	b.verdict("columns", "")
}

func TestAnEndThatNobodySaw(t *testing.T) {
	b := newBench(t)
	b.start()
	b.must(b.Interrupt(t.Context(), testRun, &Loss{What: "batch", Count: 1, FromTs: b.now, Reason: "the keeper was lost"}))
	if got := b.verdict("not-ended", ""); got.Losses["batch"] != 1 || *got.SealedThrough != 2 {
		t.Errorf("got %+v", got)
	}
}

// A step that fails, wherever it is, leaves nothing of its transaction and does not harm the next one.
func TestAFailureAtEachStep(t *testing.T) {
	ctx := t.Context()
	full := errors.New("the disk is full")
	acts := []func(*bench) error{
		func(b *bench) error {
			_, err := b.Start(ctx, testRun, Start{HeartbeatSeconds: 60}, Actor{Kind: "system", VouchedBy: "cluster"})
			return err
		},
		func(b *bench) error { _, err := b.Append(ctx, testRun, netEvent(), netEvent()); return err },
		func(b *bench) error { _, err := b.Heartbeat(ctx, testRun); return err },
		func(b *bench) error { _, err := b.Heartbeat(ctx, testRun); return err },
		func(b *bench) error { _, err := b.End(ctx, testRun, End{State: "completed"}); return err },
		func(b *bench) error { _, err := b.Append(ctx, testRun, netEvent()); return err },
		func(b *bench) error { return b.Delete(ctx, testRun, "admin") },
	}
	failures := 0
	for at := 1; ; at++ {
		b, count, failed := newBench(t), 0, false
		b.store.step = func() error {
			if count++; count == at {
				failed = true
				return full
			}
			return nil
		}
		for i, act := range acts {
			before, _ := json.Marshal(b.store.state.records)
			installed := len(b.store.state.install)
			err := act(b)
			if errors.Is(err, full) {
				after, _ := json.Marshal(b.store.state.records)
				if !bytes.Equal(before, after) || installed != len(b.store.state.install) {
					t.Fatalf("step %d: the failed act %d left something", at, i)
				}
				failures++
				err = act(b)
			}
			b.must(err)
			if i < 4 {
				b.verdict("", map[bool]string{true: "unsealed-tail"}[i < 3])
			} else {
				b.verdict("", "")
			}
		}
		if !failed {
			break
		}
	}
	if failures < 25 {
		t.Errorf("only %d steps failed", failures)
	}
}

// The writer gives the bytes of the vectors for the same events, ids, times and keys.
func TestTheWriterGivesTheVectors(t *testing.T) {
	var file struct {
		Records []struct {
			Name         string            `json:"name"`
			File         string            `json:"file"`
			StoreOpen    bool              `json:"store_open"`
			Event        vectorEvent       `json:"event"`
			Record       string            `json:"record"`
			Hash         string            `json:"hash"`
			Bytes        int               `json:"bytes"`
			Moved        []string          `json:"moved"`
			BlobsWritten map[string]string `json:"blobs_written"`
		} `json:"records"`
		Refused []any `json:"refused"`
	}
	readVector(t, "records/records.json", &file)
	files := map[string]*bench{}
	public := 0
	for _, c := range file.Records {
		b := files[c.File]
		if b == nil {
			b = newBench(t)
			files[c.File] = b
			b.store.state.sender, b.device = testDevice, testDevice
		}
		if b.Blobs = nil; c.StoreOpen {
			b.Blobs = b
		}
		e := c.Event.event(t)
		id := e.EventID
		b.now, b.EventID = e.Ts, func(int64) string { return id }
		e.DeviceID, e.RunID, e.Seq, e.Prev, e.EventID = "", "", 0, Hash{}, ""
		var got Written
		var err error
		marker, _ := e.Attrs.Get("marker").Text()
		switch {
		case marker == "start" && e.Attrs.Get("heartbeatSeconds").kind != Absent:
			public++
			got, err = b.Start(t.Context(), testRun, Start{HeartbeatSeconds: 60, NoPolicy: true}, *e.Actor)
		case marker == "end":
			public++
			got, err = b.End(t.Context(), testRun, End{State: "completed", Summary: e.Summary, Actor: e.Actor})
		case marker != "":
			// A marker of an older form, which no public method makes.
			err = b.update(t.Context(), func(b *batch) error { got, err = b.add(testRun, e); return err })
		default:
			var all []Written
			if all, err = b.Append(t.Context(), testRun, e); err == nil {
				got = all[0]
			}
		}
		if err != nil {
			t.Fatalf("%s: %v", c.Name, err)
		}
		stored := b.store.state.records[testRun][got.Seq-1]
		if string(stored.Bytes) != c.Record || got.Hash.String() != c.Hash || stored.Hash != c.Hash {
			t.Errorf("%s: got  %.2000s\nwant %.2000s", c.Name, stored.Bytes, c.Record)
		}
		for _, content := range c.BlobsWritten {
			if string(b.kept[DigestOf([]byte(content)).SHA256]) != content {
				t.Errorf("%s: a blob was not kept", c.Name)
			}
		}
	}
	if public != 6 || len(files) != 4 {
		t.Errorf("%d markers by the public methods, %d files", public, len(files))
	}
}

// The base of the vectors, line by line: records, keys, entries, and what each seal signs.
func TestTheWriterGivesTheBaseOfTheVectors(t *testing.T) {
	b := newBench(t)
	b.store.state.sender, b.device = testDevice, testDevice
	want, err := ReadExport(readFile(t, "chain/base.jsonl"))
	b.must(err)
	b.must(b.update(t.Context(), func(x *batch) error {
		row := RunRow{ID: testRun, Started: true, StartedAt: testStart}
		for line := range want.Lines() {
			r, err := Read(line)
			if err != nil {
				return err
			}
			text := func(name string) string { s, _ := r.Get(name).Text(); return s }
			ts, _ := r.Get("ts").Whole()
			got, err := x.add(testRun, Event{EventID: text("event_id"), Ts: ts, Kind: text("kind"), Origin: text("origin"),
				Trust: text("trust"), Outcome: text("outcome"), Summary: text("summary"), Attrs: r.Get("attrs")})
			if err != nil {
				return err
			}
			if got.Seq == 3 {
				x.now = 1766000200000000
				if why, err := x.sealRun(&row, false); err != nil || why != "" {
					return fmt.Errorf("%s %w", why, err)
				}
				x.now = testStart
				if err := x.nameKeys(); err != nil {
					return err
				}
			}
			x.now = ts
		}
		// The end, whose entry has the time of the end and whose seals have a later one.
		row.State, row.EndedAt = "completed", x.now
		claim, err := x.claim(testRun)
		if err != nil {
			return err
		}
		if err := x.entry(entryRunHead, testRun, x.now, append(claim, Field("runId", TextValue(testRun)), Field("state", TextValue("completed")),
			Field("ended", BoolValue(true)), Field("startedAt", WholeValue(testStart)), Field("endedAt", WholeValue(x.now)))...); err != nil {
			return err
		}
		x.now = 1766000200000000
		if err := x.tx.PutRun(row); err != nil {
			return err
		}
		return x.seal(&row)
	}))
	b.now = 1766000200000000
	log, err := func() (checkedRun, error) {
		var out checkedRun
		err := b.store.View(context.Background(), func(r Reader) (err error) { out, err = b.checked(r, testRun); return err })
		return out, err
	}()
	b.must(err)
	var file bytes.Buffer
	b.must(ExportContent{RunID: testRun, DeviceID: testDevice, Records: log.log.Records, Keys: log.keys, Seals: log.log.Seals,
		Install: log.log.Install}.Write(&file))
	got, err := ReadExport(file.Bytes())
	b.must(err)
	if !slices.EqualFunc(slices.Collect(got.Lines()), slices.Collect(want.Lines()), bytes.Equal) {
		t.Error("the records differ")
	}
	if show(got.install) != show(want.install) {
		t.Errorf("the installation log: got  %s\nwant %s", show(got.install), show(want.install))
	}
	if !slices.Equal(got.KeyIDs, want.KeyIDs) || len(got.seals) != 3 {
		t.Errorf("keys %v, %d seals", got.KeyIDs, len(got.seals))
	}
	for i, signed := range got.seals {
		ours, err := OpenSeal(signed, PolicyHybrid, want.keys)
		theirs, theirErr := OpenSeal(want.seals[i], PolicyHybrid, want.keys)
		if err != nil || theirErr != nil || ours != theirs {
			t.Errorf("seal %d signs %+v (%v), want %+v", i, ours, err, theirs)
		}
	}
}

func TestIDsOfTheWriter(t *testing.T) {
	for _, ts := range []int64{-1, 0, testStart, maxWhole} {
		if id := newEventID(ts); !uuid(id) || id[14] != '7' || !strings.Contains("89ab", id[19:20]) {
			t.Errorf("no UUIDv7: %s", id)
		}
	}
	if id := newEventID(testStart); !strings.HasPrefix(id, "019b2df0-4") && len(id) != 36 || newDeviceID()[14] != '4' {
		t.Errorf("got %s", id)
	}
}

// An end that the core writes on the word of the place says so in its marker, for each reason, and a check shows it. A stop
// has no actor, and says that nobody knows who did it.
func TestAnEndOnTheWordOfThePlaceSaysSo(t *testing.T) {
	for _, one := range []End{
		{State: "failed", Reason: "not_started"}, {State: "failed", Reason: "not_supplied"}, {State: "interrupted", Reason: "stopped"},
	} {
		b := newBench(t)
		written, err := b.PlaceEnd(t.Context(), testRun, one)
		b.must(err)
		raw := b.store.state.records[testRun][written.Seq-1].Bytes
		record, err := Read(raw)
		b.must(err)
		said := func(name string) string { return record.Attr(name).text }
		want := ""
		if one.Reason == "stopped" {
			want = "not known"
		}
		if said("closedBy") != "core" || said("basis") != "place" || said("stoppedBy") != want || record.Get("actor").kind != Absent {
			t.Errorf("%s: %s", one.Reason, raw)
		}
		if !b.verdict("", "").ClosedByCore {
			t.Errorf("%s: the check does not say who wrote the end", one.Reason)
		}
	}
	b := newBench(t)
	b.start()
	b.end()
	if b.verdict("", "").ClosedByCore {
		t.Error("the end of a keeper is taken for the core's")
	}
	if _, err := b.PlaceEnd(t.Context(), testRun, End{State: "failed", Actor: &Actor{Kind: "system", VouchedBy: "cluster"}}); err == nil {
		t.Error("the place named an actor")
	}
}
