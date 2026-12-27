package record

import (
	"errors"
	"math"
	"strings"
	"testing"
	"unicode/utf16"
)

func TestParseRefuses(t *testing.T) {
	for name, text := range map[string]string{
		"nothing":                       "",
		"only space":                    " \n",
		"a name twice deep inside":      `[{"a":{"b":[{"c":1,"d":2,"c":1}]}}]`,
		"a name twice, not neighbours":  `{"a":1,"b":2,"c":3,"a":1}`,
		"a zero byte":                   "[1]\x00",
		"a zero byte in a string":       "\"\x00\"",
		"a comma at the end":            `[1,]`,
		"a comma in an object":          `{"a":1,}`,
		"no colon":                      `{"a" 1}`,
		"an unquoted name":              `{a:1}`,
		"a capital word":                `True`,
		"half a word":                   `tru`,
		"minus alone":                   `-`,
		"minus zero one":                `-01`,
		"a hex number":                  `0x10`,
		"an underscore":                 `1_0`,
		"infinity":                      `Infinity`,
		"an open string":                `"abc`,
		"a backslash at the end":        `"\`,
		"a high surrogate and a letter": `"\ud83da"`,
		"two high surrogates":           `"\ud83d\ud83d"`,
		"a mark in front of a member":   "{\xEF\xBB\xBF\"a\":1}",
		"a no-break space":              "[\u00a01]",
		"a comment":                     `[1/**/]`,
		"65 objects":                    strings.Repeat(`{"a":`, 65) + "1" + strings.Repeat("}", 65),
	} {
		if v, err := Parse([]byte(text), MaxRecord); err == nil {
			t.Errorf("%s: accepted as %v", name, v)
		}
	}
}

func TestParseKeepsItsLimits(t *testing.T) {
	text := []byte(`["` + strings.Repeat("x", 96) + `"]`)
	if _, err := Parse(text, 100); err != nil {
		t.Errorf("100 bytes: %v", err)
	}
	for _, limit := range []int{99, 0, -1} {
		if _, err := Parse(text, limit); err == nil {
			t.Errorf("100 bytes were read with the limit %d", limit)
		}
	}
	// Deep text ends at level 65, whatever its length, and costs nothing more.
	deep := []byte(strings.Repeat("[", MaxLine))
	if n := testing.AllocsPerRun(1, func() { _, _ = Parse(deep, MaxLine) }); n > 10 {
		t.Errorf("a deep text cost %v allocations", n)
	}
	if _, err := ParsePlain(deep, MaxLine); err == nil {
		t.Error("a deep text was read as plain JSON")
	}
}

// The strict reader must refuse each of these; the plain one keeps every digit and every name.
func TestParsePlainKeepsWhatWasSent(t *testing.T) {
	const text = `{"a":null,"b":9007199254740993,"b":1e400,"é":-1E16}`
	if _, err := Parse([]byte(text), MaxRecord); err == nil {
		t.Error("the strict reader took it")
	}
	v, err := ParsePlain([]byte(text), MaxRecord)
	if err != nil {
		t.Fatal(err)
	}
	if out, err := v.Plain(); err != nil || string(out) != text {
		t.Errorf("got %s (%v)", out, err)
	}
	if _, err := v.Canonical(); !errors.Is(err, ErrRules) {
		t.Errorf("canonical: %v", err)
	}
	if _, whole := v.Get("b").Whole(); whole {
		t.Error("a number above 2^53 was rounded into a whole number")
	}
	for _, bad := range []string{"\"\xff\"", `"\ud800"`, `01`, `[1,]`} {
		if _, err := ParsePlain([]byte(bad), MaxRecord); err == nil {
			t.Errorf("%q was read", bad)
		}
	}
}

func TestNumbersAreWrittenAsECMAScriptWritesThem(t *testing.T) {
	for number, want := range map[float64]string{
		math.Copysign(0, -1): "0", 1e15 + 0.5: "1000000000000000.5", -0.0000015: "-0.0000015",
		0.000001: "0.000001", 9.999999999999997e-7: "9.999999999999997e-7", 1.5e-10: "1.5e-10",
		-5e-324: "-5e-324", 333333333.3333332: "333333333.3333332", 2.2250738585072014e-308: "2.2250738585072014e-308",
		1 << 53: "9007199254740992", 1e-100: "1e-100", 0.30000000000000004: "0.30000000000000004",
	} {
		if out, err := NumberValue(number).Canonical(); err != nil || string(out) != want {
			t.Errorf("got %s (%v), want %s", out, err, want)
		}
	}
	for _, number := range []float64{math.NaN(), math.Inf(1), 1<<53 + 2, -1e300} {
		if out, err := NumberValue(number).Canonical(); err == nil {
			t.Errorf("%v was written as %s", number, out)
		}
	}
	for _, number := range []int64{1<<53 + 1, math.MaxInt64, math.MinInt64} {
		if out, err := WholeValue(number).Canonical(); err == nil {
			t.Errorf("%d was written as %s", number, out)
		}
	}
}

func TestNamesAreOrderedByUTF16(t *testing.T) {
	names := []string{"", "a", "ab", "b", "\x7f", "\u0080", "\u07ff", "\ud7ff", "\ue000", "\uffff", "\U00010000", "\U0010ffff", "a\ue000", "a\U00010000"}
	for _, a := range names {
		for _, b := range names {
			want := 0
			x, y := utf16.Encode([]rune(a)), utf16.Encode([]rune(b))
			for i := 0; want == 0 && i < min(len(x), len(y)); i++ {
				want = int(x[i]) - int(y[i])
			}
			if want == 0 {
				want = len(x) - len(y)
			}
			if got := compareUTF16(a, b); (got < 0) != (want < 0) || (got > 0) != (want > 0) {
				t.Errorf("%q and %q: got %d, want %d", a, b, got, want)
			}
		}
	}
}

func TestCanonicalRefuses(t *testing.T) {
	deep := WholeValue(1)
	for range 65 {
		deep = ArrayValue(deep)
	}
	for name, v := range map[string]Value{
		"absent": {}, "null": NullValue(), "null in an array": ArrayValue(NullValue()),
		"absent in an array": ArrayValue(Value{}), "null as a member": ObjectValue(Field("a", NullValue())),
		"a name twice":           ObjectValue(Field("a", BoolValue(true)), Field("b", NullValue()), Field("a", BoolValue(true))),
		"a text that is no text": TextValue("\xff"), "a surrogate as bytes": TextValue("\xed\xa0\x80"),
		"a name that is no text": ObjectValue(Field("\xff", BoolValue(true))), "65 levels": deep,
	} {
		if out, err := v.Canonical(); err == nil {
			t.Errorf("%s was written as %q", name, out)
		}
	}
}

func TestParseHashTakesOneForm(t *testing.T) {
	good := HashOf(nil).String()
	if h, ok := ParseHash(good); !ok || h != HashOf(nil) {
		t.Error("its own form was refused")
	}
	for _, bad := range []string{"", good[7:], good[:len(good)-1], good + "0", "SHA384:" + good[7:], strings.ToUpper(good), "sha256:" + good[7:], good[:len(good)-1] + "g"} {
		if _, ok := ParseHash(bad); ok {
			t.Errorf("%q was read", bad)
		}
	}
}

func goodEvent() Event {
	return Event{
		DeviceID: "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10", RunID: "run_01HZ0000000000000000000000",
		EventID: "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a11", Seq: 1, Ts: 1766000000000000,
		Kind: "net", Origin: "host.vm", Trust: "host", Outcome: "ok", Summary: "e",
	}
}

func wantRefused(t *testing.T, e Event, store bool) {
	t.Helper()
	if made, err := e.Make(store); !errors.Is(err, ErrRefused) {
		t.Errorf("not refused (%v): %.300s", err, made.Bytes)
	}
}

func TestMakeRefuses(t *testing.T) {
	big := int64(maxWhole + 1)
	bad := "\xff"
	start := func(beat Value) Value {
		return ObjectValue(Field("marker", TextValue("start")), Field("heartbeatSeconds", beat))
	}
	for name, change := range map[string]func(*Event){
		"no kind":                    func(e *Event) { e.Kind = "" },
		"an unknown kind":            func(e *Event) { e.Kind = "Net" },
		"an unknown origin":          func(e *Event) { e.Origin = "host" },
		"an unknown trust":           func(e *Event) { e.Trust = "root" },
		"an unknown outcome":         func(e *Event) { e.Outcome = "fine" },
		"seq 0":                      func(e *Event) { e.Seq = 0 },
		"seq above 2^53":             func(e *Event) { e.Seq, e.Prev = big, HashOf(nil) },
		"ts above 2^53":              func(e *Event) { e.Ts = big },
		"end_ts above 2^53":          func(e *Event) { e.EndTs = &big },
		"parent_seq above 2^53":      func(e *Event) { e.ParentSeq = &big },
		"a first record with a link": func(e *Event) { e.Prev = HashOf(nil) },
		"a second record without":    func(e *Event) { e.Seq = 2 },
		"a device in capitals":       func(e *Event) { e.DeviceID = strings.ToUpper(e.DeviceID) },
		"another run id":             func(e *Event) { e.RunID = "run_1" },
		"an event id of version 4":   func(e *Event) { e.EventID = "0192f0c4-7b3a-4c1e-8a52-3f1d9e4b6a11" },
		"a summary that is no text":  func(e *Event) { e.Summary = bad },
		"a summary of 201":           func(e *Event) { e.Summary = strings.Repeat("é", 201) },
		"a tool id that is no text":  func(e *Event) { e.ToolUseID = &bad },
		"attrs as an array":          func(e *Event) { e.Attrs = ArrayValue() },
		"a blob twice":               func(e *Event) { e.Blobs = []Blob{{Part: "a"}, {Part: "a"}} },
		"a blob with half a digest":  func(e *Event) { e.Blobs = []Blob{{Part: "a", Name: strings.Repeat("a", 64), SHA384: "ab"}} },
		"a blob with another fault":  func(e *Event) { e.Blobs = []Blob{{Part: "a", Name: strings.Repeat("a", 64), Fault: "x"}} },
		"an actor of the agent": func(e *Event) {
			e.Trust, e.Actor = "agent", &Actor{Kind: "system", VouchedBy: "mac"}
		},
		"an actor without a voucher": func(e *Event) { e.Actor = &Actor{Kind: "system"} },
		"an id with a line feed":     func(e *Event) { e.Actor = &Actor{Kind: "person", ID: "a\n", VouchedBy: "mac"} },
		"an id of 513 bytes": func(e *Event) {
			e.Actor = &Actor{Kind: "person", ID: strings.Repeat("a", 513), VouchedBy: "mac"}
		},
		"a person without an id":      func(e *Event) { e.Actor = &Actor{Kind: "person", VouchedBy: "mac"} },
		"a program with an id":        func(e *Event) { e.Actor = &Actor{Kind: "program", ID: "x", VouchedBy: "mac"} },
		"odin without its id":         func(e *Event) { e.Actor = &Actor{Kind: "system", VouchedBy: "odin"} },
		"a voucher id of the cluster": func(e *Event) { e.Actor = &Actor{Kind: "system", VouchedBy: "cluster", VoucherID: "x"} },
		"a heartbeat of 14 s":         func(e *Event) { e.Kind, e.Attrs = "lifecycle", start(WholeValue(14)) },
		"a heartbeat of 60.5 s":       func(e *Event) { e.Kind, e.Attrs = "lifecycle", start(NumberValue(60.5)) },
		"a marker of the gateway": func(e *Event) {
			e.Kind, e.Origin, e.Attrs = "lifecycle", "host.gateway", HeartbeatAttrs()
		},
		"an unknown marker": func(e *Event) {
			e.Kind, e.Attrs = "lifecycle", ObjectValue(Field("marker", TextValue("begin")))
		},
		"an end in no state": func(e *Event) { e.Kind, e.Attrs = "lifecycle", EndAttrs("done", false) },
		"a marker too large to stay": func(e *Event) {
			e.Kind = "lifecycle"
			e.Attrs = ObjectValue(Field("marker", TextValue("heartbeat")), Field("x", TextValue(strings.Repeat("x", MaxRecord))))
		},
		"a seal note too large to stay": func(e *Event) { e.Kind, e.Attrs = "system", SealUnavailableAttrs(strings.Repeat("x", MaxRecord)) },
		"a loss without its attributes": func(e *Event) { e.Kind, e.Outcome = "loss", "error" },
		"a loss of nothing":             func(e *Event) { Loss{What: "row", FromTs: 1, ToTs: 2, Reason: "full"}.Apply(e) },
		"a loss that ends too early":    func(e *Event) { Loss{What: "row", Count: 1, FromTs: 3, ToTs: 2, Reason: "full"}.Apply(e) },
		"a loss of the guest": func(e *Event) {
			Loss{What: "row", Count: 1, FromTs: 1, ToTs: 2, Reason: "full"}.Apply(e)
			e.Trust = "guest"
		},
		"attrs that are no text": func(e *Event) { e.Attrs = ObjectValue(Field("a", TextValue(bad))) },
		"attrs that are no number": func(e *Event) {
			e.Attrs = ObjectValue(Field("a", NumberValue(math.NaN())))
		},
		"attrs of 65 levels": func(e *Event) { e.Attrs = nested(65) },
	} {
		t.Run(name, func(t *testing.T) {
			e := goodEvent()
			change(&e)
			wantRefused(t, e, true)
			wantRefused(t, e, false)
		})
	}
}

// nested gives an object with that many levels.
func nested(levels int) Value {
	v := ObjectValue()
	for range levels - 1 {
		v = ObjectValue(Field("a", v))
	}
	return v
}

func made(t testing.TB, e Event, store bool) (Made, Record) {
	t.Helper()
	m, err := e.Make(store)
	if err != nil {
		t.Fatal(err)
	}
	record, err := Read(m.Bytes)
	if err != nil {
		t.Fatal(err)
	}
	if again, err := record.Members().Canonical(); err != nil || string(again) != string(m.Bytes) {
		t.Fatalf("the record is not canonical (%v)", err)
	}
	if HashOf(m.Bytes) != m.Hash {
		t.Fatal("the hash is of other bytes")
	}
	return m, record
}

func TestMakeMovesAndCutsInOrder(t *testing.T) {
	flag := func(r Record, name string) bool { set, _ := r.Get(name).Bool(); return set }

	e := goodEvent()
	e.Attrs = nested(63)
	if m, _ := made(t, e, true); len(m.Moved) != 0 {
		t.Error("attributes of 63 levels moved, though the record has 64")
	}
	e.Attrs = nested(64)
	if m, r := made(t, e, true); len(m.Moved) != 1 || !r.Get("attrs_form").is("raw") {
		t.Error("attributes of 64 levels did not move")
	}
	if _, r := made(t, e, false); !flag(r, "attrs_omitted") || r.Get("attrs_form").Kind() != Absent {
		t.Error("without a store the record does not say that the attributes are lost")
	}

	// A size move holds the canonical bytes and has no form.
	e.Attrs = ObjectValue(Field("t", TextValue(strings.Repeat("x", MaxRecord))), Field("n", NullValue()))
	m, r := made(t, e, true)
	if len(m.Moved) != 1 || r.Get("attrs_form").Kind() != Absent || strings.Contains(string(m.Moved[0].Content), "null") {
		t.Error("a size move is not the canonical text")
	}
	if want := m.Moved[0].Digest; DigestOf(m.Moved[0].Content) != want || !r.Get("attrs_blob").Get("sha384").is(want.SHA384) {
		t.Error("the record names another blob")
	}

	// Both texts are cut in one step, and each only when it is longer than its limit.
	id := ""
	e = goodEvent()
	e.Summary, e.ToolUseID = strings.Repeat("\U0001F600", 64), &id
	m, _ = made(t, e, true)
	id = strings.Repeat("t", MaxRecord-len(m.Bytes)-len(`"summary_cut":true,`))
	e.Summary = strings.Repeat("\U0001F600", 200)
	if _, r = made(t, e, true); !flag(r, "summary_cut") || !flag(r, "tool_use_id_cut") || !r.Get("summary").is(strings.Repeat("\U0001F600", 64)) {
		t.Error("the two cuts are not one step, or not between code points")
	}
	e.Summary = strings.Repeat("s", 64)
	id = strings.Repeat("t", MaxRecord)
	if _, r = made(t, e, true); flag(r, "summary_cut") || !flag(r, "tool_use_id_cut") || !r.Get("tool_use_id").is(id[:128]) {
		t.Error("only the id of the tool is over its limit")
	}

	e = goodEvent()
	e.Blobs = []Blob{{Part: "é", Name: strings.Repeat("a", 64)}}
	if m, r = made(t, e, true); r.Get("blobs").Kind() != Absent || len(m.Moved) != 1 || m.Moved[0].Member != "blobs_blob" {
		t.Error("a name in blobs that is not ASCII did not move")
	}
	wantRefused(t, e, false)
	e.Blobs = []Blob{}
	if _, r = made(t, e, true); r.Get("blobs").Kind() != Object {
		t.Error("an empty map of blobs is gone")
	}
}

func TestMarkersAndLossesTheWriterMakes(t *testing.T) {
	policy := &Policy{ID: "p", Version: "1", Source: "file", SHA384: strings.Repeat("a", 96)}
	chain := NewChain(Options{RunID: goodEvent().RunID, Heads: []int64{6, 7}})
	var prev Hash
	seq := int64(0)
	add := func(change func(*Event)) {
		t.Helper()
		seq++
		e := goodEvent()
		e.Kind, e.Seq, e.Prev, e.Ts = "lifecycle", seq, prev, e.Ts+seq
		change(&e)
		m, _ := made(t, e, false)
		prev = m.Hash
		if _, err := chain.Add(Stored{Bytes: m.Bytes}); err != nil {
			t.Fatal(err)
		}
	}
	add(func(e *Event) { e.Attrs = StartAttrs(Start{HeartbeatSeconds: 60, Policy: policy}) })
	add(func(e *Event) { e.Attrs = StartAttrs(Start{HeartbeatSeconds: 600, NoPolicy: true}) })
	add(func(e *Event) { e.Attrs = HeartbeatAttrs() })
	add(func(e *Event) { Loss{What: "batch", Count: 1, FromTs: 1, ToTs: 2, Reason: "it ended"}.Apply(e) })
	add(func(e *Event) { e.Kind, e.Attrs = "system", SealUnavailableAttrs("no keys") })
	add(func(e *Event) { e.Attrs = EndAttrs("failed", true) })
	got := chain.Result()
	if len(got.Faults) != 0 || len(got.Markers) != 1 || got.Markers[0].Kind != FaultSealUnavailable || got.Losses["batch"] != 1 {
		t.Errorf("got %s %s %v", show(got.Faults), show(got.Markers), got.Losses)
	}
	if got.Records != 6 || got.First != 1 || got.Last != 6 || got.Heads[6] != prev || len(got.Heads) != 1 {
		t.Error("the heads are not the ones that were asked for")
	}
}
