package record

import (
	"bytes"
	"errors"
	"slices"
	"strings"
	"testing"
	"time"
)

// tenRecords is a run of ten records with a heartbeat each 20 seconds.
func tenRecords(t testing.TB) [][]byte {
	event := func(after int64, attrs Value) func(int64, Hash) []byte {
		return func(seq int64, prev Hash) []byte {
			e := markerAt(after, attrs)
			e.DeviceID, e.RunID, e.Seq, e.Prev = testDevice, testRun, seq, prev
			made, err := e.Make(false)
			if err != nil {
				t.Fatal(err)
			}
			return made.Bytes
		}
	}
	all := []func(int64, Hash) []byte{event(0, StartAttrs(Start{HeartbeatSeconds: 60}))}
	for i := range int64(8) {
		all = append(all, event(20*(i+1), HeartbeatAttrs()))
	}
	return chained(append(all, event(180, EndAttrs("completed", false)))...)
}

func storedOf(records [][]byte) func(func(Stored) bool) {
	return func(yield func(Stored) bool) {
		for _, record := range records {
			if !yield(Stored{Bytes: record}) {
				return
			}
		}
	}
}

func sealAt(t testing.TB, seq int64, head Hash) []byte {
	seal, err := Seal{DeviceID: testDevice, Scope: ScopeRun, RunID: testRun, Head: head, Seq: seq,
		Ts: 1766000100000000, Policy: PolicyHybrid}.Sign(readKeys(t)[0].signers...)
	if err != nil {
		t.Fatal(err)
	}
	return seal
}

func TestARunWhoseFirstRecordsAreGone(t *testing.T) {
	all := tenRecords(t)
	third := &Beginning{Seq: 4, PrevHash: HashOf(all[2])}
	last := sealAt(t, 10, HashOf(all[9]))
	for _, c := range []struct {
		name, faults string
		records      [][]byte
		begin        *Beginning
		seals        [][]byte
		from         int64
	}{
		{"whole", "", all, nil, [][]byte{last}, 1},
		{"whole, and it says so", "", all, &Beginning{Seq: 1}, [][]byte{last}, 1},
		{"from record 4", "", all[3:], third, [][]byte{last}, 4},
		{"another hash before it", "link", all[3:], &Beginning{Seq: 4, PrevHash: HashOf(all[1])}, [][]byte{last}, 4},
		{"no hash before it", "link", all[3:], &Beginning{Seq: 4}, [][]byte{last}, 4},
		{"record 5 is the first", "seq link", all[4:], third, [][]byte{last}, 4},
		{"record 3 is the first", "seq link", all[2:], third, [][]byte{last}, 4},
		{"it does not say so", "seq link no-start", all[3:], nil, [][]byte{last}, 1},
		{"a seal before the beginning", "", all[3:], third, [][]byte{sealAt(t, 2, HashOf(all[0])), last}, 4},
		{"a seal of the record before the first", "", all[3:], third, [][]byte{sealAt(t, 3, HashOf(all[2])), last}, 4},
		{"that seal with another head", "seal", all[3:], third, [][]byte{sealAt(t, 3, HashOf(all[0])), last}, 4},
		{"only a seal before the beginning", "unsealed-tail", all[3:], third, [][]byte{sealAt(t, 3, HashOf(all[2]))}, 4},
		{"no record is left", "no-start", nil, third, [][]byte{last}, 4},
	} {
		keys := readKeys(t)[0]
		verdict := Log{RunID: testRun, DeviceID: testDevice, Records: storedOf(c.records), Seals: c.seals,
			Keys: KeysOf(keys.public...), Policy: PolicyHybrid, Begin: c.begin}.Verify()
		got := kindsOf(verdict.Faults)
		if c.name == "no record is left" {
			got = strings.TrimSpace(strings.Replace(got, "seal", "", 1))
		}
		if got != c.faults || verdict.From != c.from {
			t.Errorf("%s: got %q from %d, want %q from %d", c.name, got, verdict.From, c.faults, c.from)
		}
	}
}

func TestTheTimeCountsFromTheFirstRecordThatIsThere(t *testing.T) {
	all := tenRecords(t)
	late := slices.Clone(all[3:5])
	// The next marker comes 200 seconds after record 4.
	e := markerAt(60+200, HeartbeatAttrs())
	e.DeviceID, e.RunID, e.Seq, e.Prev = testDevice, testRun, 5, HashOf(all[3])
	made, err := e.Make(false)
	if err != nil {
		t.Fatal(err)
	}
	late[1] = made.Bytes
	for seconds, gap := range map[int64]bool{0: true, 60: true, 90: false, 1 << 40: true, -1: true} {
		chain := NewChain(Options{RunID: testRun, DeviceID: testDevice,
			Begin: &Beginning{Seq: 4, PrevHash: HashOf(all[2]), HeartbeatSeconds: seconds}})
		for _, record := range late {
			_, _ = chain.Add(Stored{Bytes: record})
		}
		if got := strings.Contains(kindsOf(chain.Result().Markers), string(FaultHeartbeatGap)); got != gap {
			t.Errorf("an interval of %d s: a gap %v, want %v", seconds, got, gap)
		}
	}
}

func TestAnExportThatBeginsLater(t *testing.T) {
	all := tenRecords(t)
	keys := readKeys(t)[0]
	begin := &Beginning{Seq: 4, PrevHash: HashOf(all[2]), HeartbeatSeconds: 60}
	var out bytes.Buffer
	err := ExportContent{RunID: testRun, DeviceID: testDevice, Keys: keys.public, Begin: begin,
		Seals: [][]byte{sealAt(t, 10, HashOf(all[9]))}, VerifiedAt: time.Unix(1766000200, 0),
		Records: storedOf(all[3:])}.Write(&out)
	if err != nil {
		t.Fatal(err)
	}
	export, err := ReadExport(out.Bytes())
	if err != nil {
		t.Fatal(err)
	}
	if export.Begin == nil || *export.Begin != *begin {
		t.Errorf("the beginning is %v", export.Begin)
	}
	if export.Claims.Warning == nil || !strings.Contains(*export.Claims.Warning, "before record 4 are gone") {
		t.Errorf("the header says nothing of it in words")
	}
	verdict, trusted := export.Trusted(PolicyHybrid, testRun, keys.public[0].ID(), keys.public[1].ID())
	if !verdict.Passed() || verdict.From != 4 || verdict.Records != 7 || trusted {
		t.Errorf("faults %v, from %d, %d records, trusted %v", verdict.Faults, verdict.From, verdict.Records, trusted)
	}
	hash := HashOf(all[2]).String()
	for _, begins := range []string{`3`, `null`, `{}`, `{"seq":4}`, `{"prev_hash":"` + hash + `"}`,
		`{"prev_hash":"` + hash + `","seq":1}`, `{"prev_hash":"x","seq":4}`,
		`{"heartbeat_seconds":"60","prev_hash":"` + hash + `","seq":4}`} {
		header := `{"begins":` + begins + `,"device_id":"d","records":0,"run_id":"r","schema":"aviary-export/v1"}`
		if _, err := ReadExport([]byte(header)); !errors.Is(err, ErrNotAnExport) {
			t.Errorf("begins %s: %v", begins, err)
		}
	}
}
