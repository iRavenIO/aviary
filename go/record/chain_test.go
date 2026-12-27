package record

import (
	"bytes"
	"slices"
	"strings"
	"testing"
)

// A changed log must never pass. Every byte of every record is changed in three ways; the records
// alone show each change, except in the last record, where only a seal does. Its hash changes, and
// that is what a seal holds.
func TestEveryChangedByteIsSeen(t *testing.T) {
	run := readRun(t, "chain/base.jsonl")
	run.options.DeviceID = ""
	run.options.Heads = []int64{1, 2, 3, 4, 5, 6, 7, 8}
	honest := run.check()
	if faults := honest.allFaults(); len(faults) != 0 {
		t.Fatalf("the base has faults: %s", show(faults))
	}
	last := len(run.records) - 1
	for i, record := range run.records {
		for at := range record.Bytes {
			for _, change := range []byte{0x01, 0x20, 0x80} {
				changed := slices.Clone(record.Bytes)
				changed[at] ^= change
				other := vectorRun{options: run.options, records: slices.Clone(run.records)}
				other.records[i].Bytes = changed
				got := other.check()
				if i < last && len(got.Faults) == 0 {
					t.Fatalf("record %d, byte %d changed by %#x: no fault", i+1, at, change)
				}
				if hash, there := got.Heads[int64(i)+1]; there && hash == honest.Heads[int64(i)+1] {
					t.Fatalf("record %d, byte %d changed by %#x: the same hash", i+1, at, change)
				}
			}
		}
	}
}

func kindsOf(faults Faults) string {
	var out []string
	for _, f := range faults {
		out = append(out, string(f.Kind))
	}
	return strings.Join(out, " ")
}

// asDatabase puts the right hash beside each record.
func asDatabase(run vectorRun) vectorRun {
	run.options.Database = true
	for i, record := range run.records {
		run.records[i].Hash = HashOf(record.Bytes).String()
	}
	return run
}

func TestChainAgainstADatabase(t *testing.T) {
	for _, c := range []struct {
		name, want string
		legacy     bool
		change     func(run *vectorRun)
	}{
		{"honest", "", false, func(*vectorRun) {}},
		{"a hash is gone", "hash link", false, func(r *vectorRun) { r.records[4].Hash = "" }},
		{"a hash is another one", "hash link", false, func(r *vectorRun) { r.records[4].Hash = r.records[3].Hash }},
		{"a hash in capitals", "hash link", false, func(r *vectorRun) { r.records[4].Hash = strings.ToUpper(r.records[4].Hash) }},
		{"the bytes changed", "hash", false, func(r *vectorRun) {
			r.records[4].Bytes = bytes.Replace(r.records[4].Bytes, []byte(`"outcome":"ok"`), []byte(`"outcome":"OK"`), 1)
		}},
		{"the bytes are gone", "hash", false, func(r *vectorRun) { r.records[4].Bytes = nil }},
		{"the bytes are empty", "hash link columns", false, func(r *vectorRun) { r.records[4].Bytes = []byte{} }},
		{"bytes and hash of one are gone", "hash link", false, func(r *vectorRun) { r.records[4] = Stored{} }},
		{"bytes and hash of the first are gone", "hash link", false, func(r *vectorRun) { r.records[0] = Stored{} }},
		{"all bytes are gone and the hashes stay", "hash", false, func(r *vectorRun) {
			for i := range r.records {
				r.records[i].Bytes = nil
			}
		}},
		{"a run from before the chain", "", true, func(r *vectorRun) {
			for i := range r.records {
				r.records[i] = Stored{}
			}
		}},
		{"a column differs", "columns", false, func(r *vectorRun) {
			r.records[4].Compare = func(record Record) string {
				if _, ok := record.Get("ts").Whole(); !ok {
					return "no record"
				}
				return "summary"
			}
		}},
	} {
		t.Run(c.name, func(t *testing.T) {
			run := asDatabase(readRun(t, "chain/base.jsonl"))
			c.change(&run)
			got := run.check()
			if have := kindsOf(got.Faults); have != c.want || got.Legacy != c.legacy {
				t.Errorf("got %q, legacy %v, want %q", have, got.Legacy, c.want)
			}
		})
	}
}

// An empty prev_hash must not fit to a record whose hash is gone.
func TestAnEmptyLinkFitsNothing(t *testing.T) {
	e := goodEvent()
	e.Seq, e.Prev = 2, HashOf(nil)
	m, _ := made(t, e, false)
	second := bytes.Replace(m.Bytes, []byte(e.Prev.String()), nil, 1)
	chain := NewChain(Options{RunID: e.RunID, Database: true})
	_, _ = chain.Add(Stored{})
	if _, err := chain.Add(Stored{Bytes: second, Hash: HashOf(second).String()}); err != nil {
		t.Fatal(err)
	}
	if got := kindsOf(chain.Result().Faults); got != "hash link" {
		t.Errorf("got %q", got)
	}
}

func TestARunWithoutRecords(t *testing.T) {
	got := NewChain(Options{RunID: "r"}).Result()
	if got.Records != 0 || got.Legacy || len(got.Faults) != 0 {
		t.Errorf("got %s", show(got))
	}
	for _, policy := range []SealPolicy{PolicyHybrid, PolicyPQ, ""} {
		verdict := Log{RunID: "r", Policy: policy}.Verify()
		if kindsOf(verdict.Faults) != "no-start" || verdict.Faults[0].Seq != nil {
			t.Errorf("got %s", show(verdict.Faults))
		}
	}
}

// chainOf makes the records of a run with right links; ts of each is the start plus its seconds.
func chainOf(t testing.TB, options Options, events ...Event) Result {
	t.Helper()
	chain := NewChain(options)
	var prev Hash
	for i, e := range events {
		e.Seq, e.Prev = int64(i+1), prev
		m, _ := made(t, e, false)
		prev = m.Hash
		if _, err := chain.Add(Stored{Bytes: m.Bytes}); err != nil {
			t.Fatal(err)
		}
	}
	return chain.Result()
}

func markerAt(seconds int64, attrs Value) Event {
	e := goodEvent()
	e.Kind, e.Attrs = "lifecycle", attrs
	e.Ts += seconds * 1_000_000
	return e
}

func TestMarkerRulesBesideTheVectors(t *testing.T) {
	run := goodEvent().RunID
	start := StartAttrs(Start{HeartbeatSeconds: 60})
	now := func(seconds int64) int64 { return goodEvent().Ts + seconds*1_000_000 }

	// A run that is live again after an end marker is watched again.
	got := chainOf(t, Options{RunID: run, LiveAt: now(161)}, markerAt(0, start),
		markerAt(5, EndAttrs("completed", false)), markerAt(10, start))
	if kindsOf(got.Markers) != "heartbeat-gap" || *got.Markers[0].Seq != 3 {
		t.Errorf("live after an end: got %s", show(got.Markers))
	}
	// Between an end and the next start nothing is counted.
	got = chainOf(t, Options{RunID: run}, markerAt(0, start), markerAt(5, EndAttrs("completed", false)),
		markerAt(900, start), markerAt(901, EndAttrs("completed", false)))
	if len(got.Markers) != 0 {
		t.Errorf("after an end: got %s", show(got.Markers))
	}
	// A time far in the future of a live run cannot turn the sum around.
	got = chainOf(t, Options{RunID: run, LiveAt: 1<<63 - 1}, markerAt(0, start))
	if kindsOf(got.Markers) != "heartbeat-gap" {
		t.Errorf("a late check: got %s", show(got.Markers))
	}
	// A loss that does not say what was lost is still shown.
	e := goodEvent()
	Loss{What: "row", Count: 1, FromTs: 1, ToTs: 2, Reason: "full"}.Apply(&e)
	m, _ := made(t, e, false)
	chain := NewChain(Options{RunID: run})
	_, _ = chain.Add(Stored{Bytes: bytes.Replace(m.Bytes, []byte(`"what"`), []byte(`"whaT"`), 1)})
	if chain.Result().Losses[""] != 1 {
		t.Error("a loss was passed over in silence")
	}
	// A marker comes from the origin host.vm; the start marker of another part is none.
	m, _ = made(t, markerAt(0, start), false)
	chain = NewChain(Options{RunID: run})
	_, _ = chain.Add(Stored{Bytes: bytes.Replace(m.Bytes, []byte("host.vm"), []byte("host.share"), 1)})
	if got := kindsOf(chain.Result().Markers); got != "no-start not-ended" {
		t.Errorf("a marker of another origin: got %q", got)
	}
}

// The sender is the first device a record names when nobody gives one.
func TestTheSenderIsTheFirstDevice(t *testing.T) {
	run := readRun(t, "chain/of-another-device.jsonl")
	want := run.options.DeviceID
	run.options.DeviceID = ""
	got := run.check()
	if got.Sender != want || kindsOf(got.Faults) != "columns" || *got.Faults[0].Seq != 5 {
		t.Errorf("sender %q, %s", got.Sender, show(got.Faults))
	}
}

func TestShowActorNeverGuesses(t *testing.T) {
	for actor, want := range map[string]string{
		`{"kind":"person","id":"a","vouched_by":"mac"}`:              "a, says this Mac",
		`{"kind":"person","id":"a\u0085b\u200b","vouched_by":"mac"}`: `a\u{85}b\u{200B}, says this Mac`,
		`{"kind":"person","id":"","vouched_by":"mac"}`:               "not known to this version",
		`{"kind":"person","id":"a\n","vouched_by":"mac"}`:            "not known to this version",
		`{"kind":"person","vouched_by":"mac"}`:                       "not known to this version",
		`{"kind":"system","id":"a","vouched_by":"mac"}`:              "not known to this version",
		`{"kind":"system","vouched_by":"odin"}`:                      "not known to this version",
		`{"kind":"system","vouched_by":"mac","voucher_id":""}`:       "not known to this version",
		`{"kind":"system","vouched_by":"mac","voucher_id":5}`:        "not known to this version",
		`[]`: "not known to this version",
	} {
		record, err := Read([]byte(`{"trust":"host","actor":` + actor + `}`))
		if err != nil {
			t.Fatal(err)
		}
		if got := record.ShowActor(); got != want {
			t.Errorf("%s: got %q, want %q", actor, got, want)
		}
		guest, err := Read([]byte(`{"trust":"guest","actor":` + actor + `}`))
		if err != nil || guest.ShowActor() != "not recorded" {
			t.Errorf("%s of the guest: %q (%v)", actor, guest.ShowActor(), err)
		}
	}
}

func TestResultIsACopy(t *testing.T) {
	run := readRun(t, "chain/summary-changed.jsonl")
	chain := NewChain(run.options)
	var first Result
	for i, record := range run.records {
		_, _ = chain.Add(record)
		if i == 5 {
			first = chain.Result()
			first.Faults.Add(FaultLink, Nowhere, "")
			first.Losses["row"] = 9
		}
	}
	if got := chain.Result(); got.Faults[0].Count != 1 || got.Losses["row"] != 0 || first.Records != 6 {
		t.Errorf("a caller changed the chain: %s", show(got.Faults))
	}
}
