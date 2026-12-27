package record

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"math"
	"slices"
	"testing"
	"unicode/utf8"
)

// FuzzParse checks that no text ends the reader, that it takes nothing that is not JSON, and that
// what it takes has one canonical form.
func FuzzParse(f *testing.F) {
	for _, c := range readCanonical(f).Read {
		input, err := hex.DecodeString(c.InputHex)
		if err != nil {
			f.Fatal(err)
		}
		f.Add(input)
	}
	for _, record := range readRun(f, "records/command-run.jsonl").records {
		f.Add(record.Bytes)
	}
	f.Fuzz(func(t *testing.T, data []byte) {
		value, err := Parse(data, MaxRecord)
		plain, plainErr := ParsePlain(data, MaxRecord)
		if plainErr == nil && (!json.Valid(data) || !utf8.Valid(data)) {
			t.Fatalf("read, and it is no JSON: %q", data)
		}
		if plainErr == nil {
			text, unwritten := plain.Plain()
			if unwritten != nil {
				t.Fatalf("plain JSON that cannot be written: %v", unwritten)
			}
			if again, err := ParsePlain(text, 8*MaxRecord); err != nil {
				t.Fatalf("plain JSON that cannot be read again: %v", err)
			} else if twice, err := again.Plain(); err != nil || !bytes.Equal(twice, text) {
				t.Fatalf("%q became %q (%v)", text, twice, err)
			}
			if _, unwritten := plain.Canonical(); (unwritten == nil) != (err == nil) {
				t.Fatalf("the writer and the strict reader disagree about %q: %v, %v", data, unwritten, err)
			}
		}
		if err != nil {
			return
		}
		if plainErr != nil {
			t.Fatalf("the strict reader took what the plain one refuses: %v", plainErr)
		}
		canonicalTwice(t, value)
	})
}

// canonicalTwice writes a value, reads it back and writes it again.
func canonicalTwice(t *testing.T, value Value) {
	t.Helper()
	text, err := value.Canonical()
	if err != nil {
		t.Fatalf("a value that was read cannot be written: %v", err)
	}
	again, err := Parse(text, 8*MaxRecord)
	if err != nil {
		t.Fatalf("%q cannot be read again: %v", text, err)
	}
	if twice, err := again.Canonical(); err != nil || !bytes.Equal(twice, text) {
		t.Fatalf("%q became %q (%v)", text, twice, err)
	}
}

// FuzzRoundTrip checks numbers and texts against the standard library, which must read the
// canonical form as the same value.
func FuzzRoundTrip(f *testing.F) {
	for _, number := range []float64{0, 0.1, 5e-324, 1e-7, 0.000001, -2.5, maxWhole, 1e16, math.Inf(1)} {
		f.Add(math.Float64bits(number), "a\u0000\"\\/\u2028\U0001F600\ufeff")
	}
	f.Fuzz(func(t *testing.T, bits uint64, text string) {
		number := math.Float64frombits(bits)
		value := ObjectValue(Field("number", NumberValue(number)), Field("text", TextValue(text)))
		out, err := value.Canonical()
		honest := utf8.ValidString(text) && !math.IsNaN(number) && !math.IsInf(number, 0) &&
			(number != math.Trunc(number) || math.Abs(number) <= maxWhole)
		if (err == nil) != honest {
			t.Fatalf("%v and %q: %v", number, text, err)
		}
		if err != nil {
			return
		}
		canonicalTwice(t, value)
		var other struct {
			Number float64 `json:"number"`
			Text   string  `json:"text"`
		}
		if err := json.Unmarshal(out, &other); err != nil || other.Number != number || other.Text != text {
			t.Fatalf("%s is another value: %v (%v)", out, other, err)
		}
	})
}

// FuzzChain makes a run of three records out of the input, which must have no fault, and changes
// one byte of the first or the second, which must have one.
func FuzzChain(f *testing.F) {
	f.Add([]byte(`{"a":1}`), "e", "toolu", uint32(7), byte(1))
	f.Add([]byte(`{"a":null,"b":9007199254740993}`), "\ufeffe\u0301", "", uint32(500), byte(0x80))
	f.Fuzz(func(t *testing.T, attrs []byte, summary, tool string, at uint32, change byte) {
		value, err := ParsePlain(attrs, 4*MaxRecord)
		if err != nil {
			value = ObjectValue(Field("raw", TextValue(hex.EncodeToString(attrs))))
		}
		run := vectorRun{options: Options{RunID: goodEvent().RunID, DeviceID: goodEvent().DeviceID}}
		var prev Hash
		for seq := range int64(3) {
			e := goodEvent()
			e.Seq, e.Prev, e.Summary, e.ToolUseID, e.Attrs = seq+1, prev, summary, &tool, value
			m, err := e.Make(true)
			if err != nil {
				return
			}
			prev = m.Hash
			run.records = append(run.records, Stored{Bytes: m.Bytes})
		}
		if got := run.check(); len(got.Faults) != 0 {
			t.Fatalf("an honest run has faults: %s", show(got.Faults))
		}
		if change == 0 {
			return
		}
		record := run.records[at%2].Bytes
		place := int(at/2) % len(record)
		record[place] ^= change
		if got := run.check(); len(got.Faults) == 0 {
			t.Fatalf("record %d changed at %d and no fault: %q", at%2+1, place, record)
		}
	})
}

// FuzzExport checks that no file ends the reader or the verifier, and that a file which passes with the
// right keys has records that the keys sealed: the verdict must not come from a file without a seal.
func FuzzExport(f *testing.F) {
	keys := newWorld(f).ids()
	for _, name := range []string{"chain/base.jsonl", "install-log/deleted.jsonl", "install-log/deleted-in-the-old-form.jsonl", "exports/empty-lines.jsonl"} {
		f.Add(readFile(f, name))
	}
	f.Add([]byte(`{"schema":"aviary-export/v1","run_id":"r","device_id":"d","records":0}`))
	f.Add(emptyFile(""))
	f.Add(emptyFile("", newWorld(f).keys.public...))
	f.Fuzz(func(t *testing.T, data []byte) {
		export, err := ReadExport(data)
		if err != nil {
			return
		}
		answer, trusted := export.Trusted(PolicyHybrid, export.RunID, keys...)
		if (trusted || (answer.Passed() && export.KeysAre(keys...))) && !answer.Deleted && (answer.SealedThrough == nil || *answer.SealedThrough < 1) {
			t.Fatalf("trusted without a seal: %s", show(answer))
		}
		if answer.Records != len(slices.Collect(export.Lines())) {
			t.Fatal("the verifier saw another number of records than the reader")
		}
		// What was read can be written, and the file made from it gives the same answer.
		log := export.Log(PolicyHybrid)
		var out bytes.Buffer
		content := ExportContent{RunID: export.RunID, DeviceID: export.DeviceID, Records: log.Records, Seals: log.Seals,
			Install: log.Install, Force: true}
		if err := content.Write(&out); err != nil {
			t.Fatalf("a file that was read cannot be written: %v", err)
		}
		again, err := ReadExport(out.Bytes())
		if err != nil {
			t.Fatalf("what was written cannot be read: %v", err)
		}
		if !slices.EqualFunc(slices.Collect(again.Lines()), slices.Collect(export.Lines()), bytes.Equal) {
			t.Fatal("the records changed on the way")
		}
	})
}

// FuzzSeal checks that a seal which opens is one that the holder of the keys made. Only the seed can
// be, or another signature list over the same body.
func FuzzSeal(f *testing.F) {
	w := newWorld(f)
	keys := KeysOf(w.keys.public...)
	want, err := OpenSeal(w.seals[0], PolicyHybrid, keys)
	if err != nil {
		f.Fatal(err)
	}
	f.Add(w.seals[0])
	f.Add([]byte(`{"device_id":"d","head":"x","policy":"pq","schema":"aviary-seal/v1","scope":"install","seq":1,"signatures":[{"alg":"a","key_id":"k","sig":"e30="}],"ts":1}`))
	f.Fuzz(func(t *testing.T, data []byte) {
		claimOf(data)
		if value, err := Parse(data, MaxLine); err == nil {
			_, _ = sealOf(value)
			signatureOf(value)
		}
		for _, policy := range []SealPolicy{PolicyHybrid, PolicyPQ} {
			if got, err := OpenSeal(data, policy, keys); err == nil && got != want {
				t.Fatalf("a seal that nobody made: %+v", got)
			}
		}
		_, _ = Open(PrefixReceipt, data, PolicyPQ, keys)
	})
}
