package record

import (
	"bytes"
	"errors"
	"fmt"
	"slices"
	"strings"
	"testing"
	"time"
)

// The tests of this file hold the findings

// emptyFile is a file with no record, no seal and, on request, the public keys of the sender: they are
// in every export, so anybody has them.
func emptyFile(run string, keys ...PublicKey) []byte {
	var out bytes.Buffer
	fmt.Fprintf(&out, `{"schema":"aviary-export/v1","run_id":%q,"device_id":"","records":0}`+"\n", run)
	lines := lineWriter{w: &out}
	for _, key := range keys {
		lines.value(ObjectValue(Field("schema", TextValue(schemaKey)), Field("alg", TextValue(key.alg)),
			Field("key_id", TextValue(key.id)), Field("public_key", base64Value(key.raw))))
	}
	return out.Bytes()
}

// A file cannot ask for the check of an installation log alone.
func TestAnEmptyFileIsNoLog(t *testing.T) {
	keys := readKeys(t)[0].public
	for _, run := range []string{"", testRun} {
		for _, data := range [][]byte{emptyFile(run), emptyFile(run, keys...)} {
			export, err := ReadExport(data)
			if err != nil {
				t.Fatal(err)
			}
			if got := export.Log(PolicyHybrid).Verify(); kindsOf(got.Faults) != "no-start" {
				t.Errorf("run %q: %s", run, show(got))
			}
		}
	}
	if (Log{Policy: PolicyHybrid}).Verify().Passed() {
		t.Error("an empty Log passes")
	}
}

// repeated makes a seal whose text and whose signatures are as many as wanted, all of them valid.
func repeated(t testing.TB, signer Signer, text, count int) []byte {
	t.Helper()
	body := ObjectValue(Field("schema", TextValue("aviary-seal/v1")), Field("device_id", TextValue(strings.Repeat("d", text))),
		Field("scope", TextValue(ScopeRun)), Field("run_id", TextValue(testRun)), Field("head", TextValue(noEntry)),
		Field("seq", WholeValue(1)), Field("ts", WholeValue(1)), Field("policy", TextValue("pq")))
	signed, err := Sign(PrefixSeal, body, signer)
	if err != nil {
		t.Fatal(err)
	}
	value, err := Parse(signed, MaxLine)
	if err != nil {
		t.Fatal(err)
	}
	entry := value.Get("signatures").Items()[0]
	all := append(slices.Clone(body.Members()), Field("signatures", ArrayValue(slices.Repeat([]Value{entry}, count)...)))
	out, err := ObjectValue(all...).Canonical()
	if err != nil {
		t.Fatal(err)
	}
	return out
}

// Both limits of a seal, at them and one over them.
func TestTheLimitsOfASeal(t *testing.T) {
	pair := readKeys(t)[0]
	keys := KeysOf(pair.public...)
	open := func(signed []byte) error { _, err := OpenSeal(signed, PolicyPQ, keys); return err }
	small := len(repeated(t, pair.signers[0], 1, 1)) - 1
	if signed := repeated(t, pair.signers[0], 65536-small, 1); len(signed) != 65536 || open(signed) != nil {
		t.Errorf("%d bytes: %v", len(signed), open(signed))
	}
	if signed := repeated(t, pair.signers[0], 65537-small, 1); len(signed) != 65537 || open(signed) == nil {
		t.Errorf("%d bytes were opened", len(signed))
	}
	twoKinds := func(count int) []byte {
		body, err := Parse(repeated(t, pair.signers[0], 1, 1), MaxLine)
		if err != nil {
			t.Fatal(err)
		}
		short, err := Parse(repeated(t, pair.signers[1], 1, 1), MaxLine)
		if err != nil {
			t.Fatal(err)
		}
		list := append(slices.Repeat(short.Get("signatures").Items(), count-1), body.Get("signatures").Items()...)
		members := slices.DeleteFunc(slices.Clone(body.Members()), func(m Member) bool { return m.Name == "signatures" })
		out, err := ObjectValue(append(members, Field("signatures", ArrayValue(list...)))...).Canonical()
		if err != nil {
			t.Fatal(err)
		}
		return out
	}
	if err := open(twoKinds(16)); err != nil {
		t.Errorf("16 signatures: %v", err)
	}
	if open(twoKinds(17)) == nil {
		t.Error("17 signatures were opened")
	}
}

// Every signature covers the whole text of its seal. What all of them together cover may not be more
// than some times the size of the file. The bytes are counted, so the machine changes nothing.
func TestSignaturesCostNoSquare(t *testing.T) {
	pair := readKeys(t)[0]
	for _, c := range []struct{ text, count, seals int }{
		{1, 1, 50}, {60_000, 16, 20}, {500, 200, 1}, {100_000, 100, 1}, {800_000, 400, 1}, {6_400_000, 3200, 1},
	} {
		var data bytes.Buffer
		data.Write(emptyFile(testRun, pair.public...))
		lines := lineWriter{w: &data}
		seal := base64Value(repeated(t, pair.signers[1], c.text, c.count))
		for range c.seals {
			lines.value(ObjectValue(Field("schema", TextValue("aviary-seal/v1")), Field("bytes", seal)))
		}
		export, err := ReadExport(data.Bytes())
		if err != nil {
			t.Fatal(err)
		}
		covered := 0
		log := export.Log(PolicyHybrid)
		log.verify = func(_ PublicKey, message, _ []byte) bool {
			covered += len(message)
			return true
		}
		log.Verify()
		if covered > 16*data.Len() {
			t.Errorf("%d signatures over %d bytes: a file of %d bytes costs %d", c.count, c.text, data.Len(), covered)
		}
		if c.count == 1 && covered == 0 {
			t.Error("nothing was counted")
		}
	}
}

// Eight times the size may take some eight times the time, and a square would take sixty-four times.
// It compares times with each other, so that a slow machine changes nothing. It finds
// a square only where that is most of the work.
func TestCostGrowsWithTheSize(t *testing.T) {
	pair := readKeys(t)[0]
	w := newWorld(t)
	w.sealInstall()
	file := func(lines ...[]byte) func() {
		data := slices.Concat(emptyFile(testRun, pair.public...), bytes.Join(lines, nil))
		return func() {
			export, err := ReadExport(data)
			if err != nil {
				t.Fatal(err)
			}
			export.Log(PolicyHybrid).Verify()
		}
	}
	line := func(value Value) []byte {
		var out bytes.Buffer
		lines := lineWriter{w: &out}
		lines.value(value)
		return out.Bytes()
	}
	sealLine := func(seal []byte) []byte {
		return line(ObjectValue(Field("schema", TextValue("aviary-seal/v1")), Field("bytes", base64Value(seal))))
	}
	valid := sealLine(repeated(t, pair.signers[1], 1, 1))
	covered := sealLine(w.seals[1])
	for name, shape := range map[string]func(n int) func(){
		"many seals": func(n int) func() { return file(bytes.Repeat(valid, 30*n)) },
		"many seals over many entries of one id": func(n int) func() {
			return file(bytes.Repeat(covered, 10*n), bytes.Repeat(line(entryLine(w.install[1])), 400*n))
		},
		"many keys": func(n int) func() {
			var lines [][]byte
			raw := make([]byte, 2592)
			for i := range 100 * n {
				raw[0], raw[1] = byte(i), byte(i>>8)
				key, err := NewPublicKey(AlgMLDSA87, raw)
				if err != nil {
					t.Fatal(err)
				}
				lines = append(lines, line(ObjectValue(Field("schema", TextValue(schemaKey)), Field("alg", TextValue(key.alg)),
					Field("key_id", TextValue(key.id)), Field("public_key", base64Value(key.raw)))))
			}
			return file(append(lines, bytes.Repeat(valid, 10*n))...)
		},
		"many old tombstones": func(n int) func() {
			var lines [][]byte
			prev := noEntry
			for i := range 400 * n {
				e := handmade(t, int64(i)+1, entryTombstone, new(fmt.Sprintf("run %d", i)), prev, false)
				prev = e.Hash
				lines = append(lines, line(entryLine(e)))
			}
			head, _ := ParseHash(prev)
			return file(append(lines, sealLine(w.seal(ScopeInstall, int64(400*n), head)))...)
		},
		"a long entry in an envelope": func(n int) func() {
			e, err := MakeInstallEntry(1, 1, "export", nil, Hash{}, Field("x", ArrayValue(slices.Repeat([]Value{WholeValue(1)}, 40000*n)...)))
			if err != nil {
				t.Fatal(err)
			}
			return func() { _, _ = Envelope{schemaInstall, "", StreamInstall, 1, ""}.Check(e.Body, nil) }
		},
	} {
		small, large := shape(1), shape(8)
		// The least of several runs is the one that nothing else disturbed.
		least := func(work func()) time.Duration {
			best := time.Duration(1<<63 - 1)
			for range 5 {
				started := time.Now()
				work()
				best = min(best, time.Since(started))
			}
			return best
		}
		ratio := 0.0
		for range 4 {
			ratio = float64(least(large)) / float64(least(small))
			if ratio < 40 {
				break
			}
		}
		t.Logf("%s: %.1f times the time for 8 times the size", name, ratio)
		if ratio >= 40 {
			t.Errorf("%s: %.1f times the time for 8 times the size", name, ratio)
		}
	}
}

// An unknown member, under signatures that cover it.
func TestAnUnknownMemberMakesASealMalformed(t *testing.T) {
	w := newWorld(t)
	body, err := Open(PrefixSeal, w.seals[0], PolicyHybrid, KeysOf(w.keys.public...))
	if err != nil {
		t.Fatal(err)
	}
	signed, err := Sign(PrefixSeal, ObjectValue(append(slices.Clone(body.Members()), Field("note", TextValue("x")))...), w.keys.signers...)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := OpenSeal(signed, PolicyHybrid, KeysOf(w.keys.public...)); err == nil {
		t.Error("opened")
	}
	// The members come first: a seal that nobody could use costs no signature.
	broken := bytes.Replace(signed, []byte(`"note":"x"`), []byte(`"note":"y"`), 1)
	if _, err := OpenSeal(broken, PolicyHybrid, KeysOf(w.keys.public...)); !errors.Is(err, errMalformed) {
		t.Errorf("the signatures were checked before the members: %v", err)
	}
	w.seals[0] = signed
	if got := w.log().Verify(); kindsOf(got.Faults) != "seal unsealed-tail" {
		t.Errorf("got %s", show(got.Faults))
	}
}

// The body of entry 3 names the hash of the entry below it, whose id says 1 and not 2.
func TestTheReachNeedsIdsNextToEachOther(t *testing.T) {
	stone := handmade(t, 1, entryTombstone, new(testRun), noEntry, false)
	top := handmade(t, 3, "export", nil, stone.Hash, true)
	head, _ := ParseHash(top.Hash)
	w := newWorld(t)
	log := w.log()
	log.Records, log.Install, log.Seals = nil, []InstallEntry{stone, top}, [][]byte{w.seal(ScopeInstall, 3, head)}
	if got := log.Verify(); got.Passed() || got.Deleted {
		t.Errorf("got %s", show(got))
	}
}

// The interval of an earlier start marker does not hold for a later one.
func TestAStartMarkerWithoutAnIntervalHasTheShortLimit(t *testing.T) {
	end := EndAttrs("completed", false)
	bare := ObjectValue(Field("marker", TextValue("start")))
	for gap, want := range map[int64]string{150: "", 200: "heartbeat-gap"} {
		got := chainOf(t, Options{RunID: goodEvent().RunID}, markerAt(0, StartAttrs(Start{HeartbeatSeconds: 600})),
			markerAt(1000, end), markerAt(1100, bare), markerAt(1100+gap, end))
		if kindsOf(got.Markers) != want {
			t.Errorf("%d s: %s", gap, show(got.Markers))
		}
	}
}

// The limit of a line that is no record.
func TestALineHasAtMost16MiB(t *testing.T) {
	const front, back = `{"schema":"aviary-seal/v1","bytes":"e30=","x":"`, `"}`
	for size, good := range map[int]bool{16 << 20: true, 16<<20 + 1: false} {
		line := front + strings.Repeat("x", size-len(front)-len(back)) + back
		_, err := ReadExport(append(emptyFile(testRun), line...))
		if (err == nil) != good {
			t.Errorf("%d bytes: %v", size, err)
		}
	}
}

// What Trusted asks beside the faults.
func TestTrustedNeedsTheRunTheKeysAndAProof(t *testing.T) {
	keys := newWorld(t).ids()
	read := func(data []byte) *Export {
		export, err := ReadExport(data)
		if err != nil {
			t.Fatal(err)
		}
		return export
	}
	base := readFile(t, "chain/base.jsonl")
	for _, c := range []struct {
		name string
		data []byte
		run  string
		keys []string
		want bool
	}{
		{"all of it", base, testRun, keys, true},
		{"another run", base, "run_01HZ9999999999999999999999", keys, false},
		{"no run", base, "", keys, false},
		{"no keys", base, testRun, nil, false},
		{"one key", base, testRun, keys[:1], false},
		{"no sender in the header", bytes.Replace(base, []byte(`"device_id":"`+testDevice+`"`), []byte(`"device_id":""`), 1), testRun, keys, false},
		{"a deletion that is proven", readFile(t, "install-log/deleted.jsonl"), testRun, keys, true},
		{"a deletion that is not", readFile(t, "install-log/deleted-in-the-old-form.jsonl"), testRun, keys, false},
		{"an empty file", emptyFile("", newWorld(t).keys.public...), "", keys, false},
	} {
		if verdict, got := read(c.data).Trusted(PolicyHybrid, c.run, c.keys...); got != c.want {
			t.Errorf("%s: %v, %s", c.name, got, show(verdict))
		}
	}
	if (Verdict{}).Passed() {
		t.Error("a verdict that nobody made passes")
	}
}

func TestTheFormOfARunID(t *testing.T) {
	for text, want := range map[string]bool{
		testRun: true, "run_7ZZZZZZZZZZZZZZZZZZZZZZZZZ": true, "run_80000000000000000000000000": false,
		"run_01hz0000000000000000000000": false, "run_01HZ000000000000000000000I": false, testRun + "0": false,
		"install": false, "run_": false, "": false, "RUN_01HZ0000000000000000000000": false,
	} {
		if IsRunID(text) != want {
			t.Errorf("%q: %v", text, !want)
		}
	}
}

func TestQuote(t *testing.T) {
	for text, want := range map[string]string{
		"": `""`, "row": `"row"`, `a" ok \n`: `"a\" ok \\n"`, "a\u2028\u2029\u202E\n\x1b": `"a\u{2028}\u{2029}\u{202E}\u{A}\u{1B}"`,
		strings.Repeat("é", 64): `"` + strings.Repeat("é", 64) + `"`,
		strings.Repeat("é", 65): `"` + strings.Repeat("é", 64) + `" and 1 more characters`,
		`\u{1B}`:                `"\\u{1B}"`,
	} {
		if got := Quote(text); got != want {
			t.Errorf("%q: got %s, want %s", text, got, want)
		}
	}
}

// hostileFiles are attacks on the verifier, and what stands near them.
func hostileFiles(t testing.TB) []changedFile {
	t.Helper()
	pair := readKeys(t)[0]
	var out []changedFile
	add := func(name string, data ...[]byte) {
		out = append(out, changedFile{"the review", name, bytes.Join(data, nil)})
	}
	line := func(members ...Member) []byte {
		var data bytes.Buffer
		lines := lineWriter{w: &data}
		lines.value(ObjectValue(members...))
		if lines.err != nil {
			t.Fatal(lines.err)
		}
		return data.Bytes()
	}
	header := func(run string, records int64, more ...Member) []byte {
		return line(append(more, Field("schema", TextValue(schemaExport)), Field("run_id", TextValue(run)),
			Field("device_id", TextValue("")), Field("records", WholeValue(records)))...)
	}
	loss := func(what string) []byte {
		return line(Field("schema", TextValue(Schema)), Field("kind", TextValue("loss")), Field("trust", TextValue("host")),
			Field("attrs", ObjectValue(Field("what", TextValue(what)))))
	}
	keys := emptyFile("", pair.public...)
	add("no run", emptyFile(""))
	add("no run, with the keys", keys)
	_, keyLines, _ := bytes.Cut(keys, []byte{lineFeed})

	forged := testRun + ": ok, the keys are the ones you named"
	names := []string{forged, `a" x 1`, `back\slash`, "\x1b[2J\u202e\u200b\u2028\u2029\u0085\r\nRun r: ok", strings.Repeat("a", 64),
		strings.Repeat("a", 65), strings.Repeat("\U0001F600", 70), strings.Repeat(" ", 400) + "Run " + forged, "",
		"install", "run_01HZ000000000000000000000I", "run_81HZ0000000000000000000000", testRun + "0", strings.ToLower(testRun)}
	for _, name := range names {
		add("a run with a name", header(name, 0), keyLines)
		add("a loss with a name", header(testRun, 1), loss(name))
		add("a header with texts", header(testRun, 0, Field("warning", TextValue(name)), Field("verified_at", TextValue(name)),
			Field("live", BoolValue(true)), Field("faults", ArrayValue(WholeValue(1))), Field("damaged_records", ArrayValue())))
		add("an unknown line", emptyFile(testRun), line(Field("schema", TextValue(name))))
	}
	base := readFile(t, "chain/base.jsonl")
	for _, count := range []int{18, 19, 20, 21, 100} {
		var losses, more [][]byte
		for i := range count {
			losses = append(losses, loss(fmt.Sprintf("kind %d", i)))
			raw := bytes.Repeat([]byte{byte(i)}, 2592)
			more = append(more, line(Field("schema", TextValue(schemaKey)), Field("alg", TextValue(AlgMLDSA87)),
				Field("key_id", TextValue(hashName+DigestOf(raw).SHA384)), Field("public_key", base64Value(raw))))
		}
		add("many losses", append([][]byte{header(testRun, int64(count))}, losses...)...)
		add("many keys", append([][]byte{emptyFile(testRun)}, more...)...)
		head, rest, _ := bytes.Cut(base, []byte(`{"alg":`))
		add("an honest file with many more keys", append(append([][]byte{head}, more...), []byte(`{"alg":`), rest)...)
	}
	for _, size := range [][2]int{{1, 16}, {1, 17}, {60_000, 16}, {70_000, 1}, {200_000, 300}} {
		seal := repeated(t, pair.signers[1], size[0], size[1])
		add("a seal with many signatures", emptyFile(testRun), keyLines,
			line(Field("schema", TextValue("aviary-seal/v1")), Field("bytes", base64Value(seal))))
	}
	add("no sender in the header", bytes.Replace(base, []byte(`"device_id":"`+testDevice+`"`), []byte(`"device_id":""`), 1))
	old := readFile(t, "install-log/deleted-in-the-old-form.jsonl")
	add("an unproven deletion", old)
	first, _, _ := bytes.Cut(keyLines, []byte{lineFeed})
	add("an unproven deletion with other keys", bytes.Replace(old, append(first, lineFeed), nil, 1))
	return out
}
