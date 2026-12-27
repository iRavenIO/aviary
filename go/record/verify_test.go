package record

import (
	"bytes"
	"slices"
	"strings"
	"testing"
	"time"
)

const (
	testRun    = "run_01HZ0000000000000000000000"
	testDevice = "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10"
)

// world is a whole log that this package made itself: a run, the installation log and the seals.
type world struct {
	t       testing.TB
	keys    keyPair
	records [][]byte
	seals   [][]byte
	install []InstallEntry
}

func newWorld(t testing.TB) *world {
	w := &world{t: t, keys: readKeys(t)[0]}
	var prev Hash
	for i, attrs := range []Value{StartAttrs(Start{HeartbeatSeconds: 60}), HeartbeatAttrs(), HeartbeatAttrs(), EndAttrs("completed", false)} {
		e := markerAt(int64(i)*60, attrs)
		e.RunID, e.DeviceID, e.Seq, e.Prev = testRun, testDevice, int64(i)+1, prev
		m, err := e.Make(false)
		if err != nil {
			t.Fatal(err)
		}
		w.records, prev = append(w.records, m.Bytes), m.Hash
	}
	w.seals = append(w.seals, w.seal(ScopeRun, 4, prev))
	w.add("key-made", nil)
	w.add("run-head", new(testRun), Field("eventCount", WholeValue(4)),
		Field("chainHead", TextValue(prev.String())), Field("headSeq", WholeValue(4)))
	return w
}

func (w *world) head() Hash { return HashOf(w.records[len(w.records)-1]) }

func (w *world) add(kind string, run *string, members ...Member) {
	w.t.Helper()
	var prev Hash
	if n := len(w.install); n > 0 {
		prev, _ = ParseHash(w.install[n-1].Hash)
	}
	e, err := MakeInstallEntry(int64(len(w.install))+1, 1766000000000000, kind, run, prev, members...)
	if err != nil {
		w.t.Fatal(err)
	}
	w.install = append(w.install, e)
}

func (w *world) seal(scope string, seq int64, head Hash) []byte {
	w.t.Helper()
	s := Seal{DeviceID: testDevice, Scope: scope, Head: head, Seq: seq, Ts: 1766000000000000, Policy: PolicyHybrid}
	if scope == ScopeRun {
		s.RunID = testRun
	}
	signed, err := s.Sign(w.keys.signers...)
	if err != nil {
		w.t.Fatal(err)
	}
	return signed
}

// sealInstall puts a seal over the newest entry.
func (w *world) sealInstall() {
	last := w.install[len(w.install)-1]
	head, _ := ParseHash(last.Hash)
	w.seals = append(w.seals, w.seal(ScopeInstall, last.ID, head))
}

func (w *world) log() Log {
	records := make([]Stored, len(w.records))
	for i, record := range w.records {
		records[i] = Stored{Bytes: record}
	}
	return Log{RunID: testRun, DeviceID: testDevice, Records: slices.Values(records), Seals: w.seals,
		Install: w.install, Keys: KeysOf(w.keys.public...), Policy: PolicyHybrid}
}

func (w *world) file() []byte {
	w.t.Helper()
	log := w.log()
	var out bytes.Buffer
	content := ExportContent{RunID: log.RunID, DeviceID: log.DeviceID, Records: log.Records,
		Keys: w.keys.public, Seals: log.Seals, Install: log.Install, VerifiedAt: time.Unix(1766000000, 0)}
	if err := content.Write(&out); err != nil {
		w.t.Fatal(err)
	}
	return out.Bytes()
}

func (w *world) ids() []string { return []string{w.keys.public[0].ID(), w.keys.public[1].ID()} }

func TestWhatIsWrittenPasses(t *testing.T) {
	w := newWorld(t)
	w.sealInstall()
	export, err := ReadExport(w.file())
	if err != nil {
		t.Fatal(err)
	}
	answer, trusted := export.Trusted(PolicyHybrid, testRun, w.ids()...)
	if !trusted || answer.Records != 4 || *answer.SealedThrough != 4 || len(export.install) != 1 {
		t.Errorf("got %s", show(answer))
	}
	if got := slices.Collect(export.Lines()); !slices.EqualFunc(got, w.records, bytes.Equal) {
		t.Error("the file has other records")
	}
	log := w.log()
	log.WholeInstall, log.Runs = true, map[string]bool{testRun: true}
	if got := log.Verify(); !got.Passed() {
		t.Errorf("the whole log: %s", show(got.Faults))
	}
	log.Runs = map[string]bool{}
	if got := log.Verify(); kindsOf(got.Faults) != "vanished" {
		t.Errorf("a run that is gone: %s", show(got.Faults))
	}
}

// The keys come from the file. Anybody can write a whole log and sign it with keys of his own.
func TestKeysOfAFileAreNeverTrustedByThemselves(t *testing.T) {
	w := newWorld(t)
	own := w.ids()
	mallory := newWorld(t)
	mallory.keys = readKeys(t)[1]
	mallory.seals = [][]byte{mallory.seal(ScopeRun, 4, mallory.head())}
	mallory.sealInstall()
	export, err := ReadExport(mallory.file())
	if err != nil {
		t.Fatal(err)
	}
	if got, ok := export.Trusted(PolicyHybrid, testRun); !got.Passed() || ok {
		t.Errorf("with no keys named: %s", show(got))
	}
	if got, ok := export.Trusted(PolicyHybrid, testRun, own...); ok || export.KeysAre(own...) {
		t.Errorf("with the keys of the sender named: %s", show(got))
	}
	honest, err := ReadExport(w.file())
	if err != nil {
		t.Fatal(err)
	}
	for _, named := range [][]string{own[:1], {own[0], own[1], mallory.ids()[0]}, {"", own[0]}} {
		if _, ok := honest.Trusted(PolicyHybrid, testRun, named...); ok {
			t.Errorf("trusted with %q", named)
		}
	}
	// A key line under the id of another key is left out, so its seals have no key.
	swapped := bytes.Replace(mallory.file(), []byte(`"key_id":"`+mallory.ids()[0]), []byte(`"key_id":"`+own[0]), 1)
	if export, err = ReadExport(swapped); err != nil || slices.Contains(export.KeyIDs, own[0]) {
		t.Errorf("a key under the id of another one: %q (%v)", export.KeyIDs, err)
	}
	if got := export.Verify(PolicyHybrid); got.Passed() {
		t.Error("a seal without its key passed")
	}
}

func TestBothSignaturesMustHold(t *testing.T) {
	w := newWorld(t)
	keys := KeysOf(w.keys.public...)
	body := func(policy SealPolicy) Seal {
		return Seal{DeviceID: testDevice, Scope: ScopeRun, RunID: testRun, Head: w.head(), Seq: 4, Policy: policy}
	}
	for _, c := range []struct {
		name       string
		signers    []Signer
		says       SealPolicy
		hybrid, pq bool
	}{
		{"both", w.keys.signers, PolicyHybrid, true, true},
		{"only ML-DSA-87, and it says pq", w.keys.signers[:1], PolicyPQ, false, true},
		{"only P-384", w.keys.signers[1:], PolicyHybrid, false, false},
		{"P-384 twice", []Signer{w.keys.signers[1], w.keys.signers[1]}, PolicyHybrid, false, false},
	} {
		signed, err := body(c.says).Sign(c.signers...)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := OpenSeal(signed, PolicyHybrid, keys); (err == nil) != c.hybrid {
			t.Errorf("%s: hybrid: %v", c.name, err)
		}
		if _, err := OpenSeal(signed, PolicyPQ, keys); (err == nil) != c.pq {
			t.Errorf("%s: pq: %v", c.name, err)
		}
		for _, policy := range []SealPolicy{"", "Hybrid", "none"} {
			if _, err := OpenSeal(signed, policy, keys); err == nil {
				t.Errorf("%s: the policy %q was met", c.name, policy)
			}
		}
		if _, err := OpenSeal(signed, PolicyPQ, nil); err == nil {
			t.Errorf("%s: good without a key", c.name)
		}
	}
}

func TestAPrefixIsForOneUse(t *testing.T) {
	w := newWorld(t)
	keys := KeysOf(w.keys.public...)
	all := []Prefix{PrefixSeal, PrefixRunKey, PrefixRunKeyV2, PrefixPolicy, PrefixReceipt, PrefixKeyChange}
	for _, made := range all {
		body := ObjectValue(Field("schema", TextValue(made.schema())), Field("a", WholeValue(1)))
		signed, err := Sign(made, body, w.keys.signers...)
		if err != nil {
			t.Fatal(err)
		}
		for _, asked := range all {
			if _, err := Open(asked, signed, PolicyHybrid, keys); (err == nil) != (asked == made) {
				t.Errorf("signed for %q, opened for %q: %v", made, asked, err)
			}
			// With the schema changed as well, the signature is still for another message.
			renamed := bytes.Replace(signed, []byte(made.schema()), []byte(asked.schema()), 1)
			if _, err := Open(asked, renamed, PolicyHybrid, keys); (err == nil) != (asked == made) {
				t.Errorf("signed for %q, renamed for %q: %v", made, asked, err)
			}
			if _, err := Sign(asked, body, w.keys.signers...); (err == nil) != (asked == made) {
				t.Errorf("a body of %q signed for %q: %v", made, asked, err)
			}
		}
		for _, other := range []Prefix{"", "aviary-seal/v1", "aviary-seal/v2\n", Prefix(strings.ToUpper(string(made)))} {
			if _, err := Open(other, signed, PolicyHybrid, keys); err == nil {
				t.Errorf("opened under %q", other)
			}
			if _, err := Sign(other, ObjectValue(Field("schema", TextValue(other.schema()))), w.keys.signers...); err == nil {
				t.Errorf("signed under %q", other)
			}
		}
	}
	if _, err := Sign(PrefixSeal, ObjectValue(Field("schema", TextValue("aviary-seal/v1")), Field("signatures", ArrayValue())), w.keys.signers...); err == nil {
		t.Error("a body with signatures was signed")
	}
	if _, err := Sign(PrefixSeal, ObjectValue(Field("schema", TextValue("aviary-seal/v1")))); err == nil {
		t.Error("nobody signed, and it was given out")
	}
}

type brokenSigner struct{ Signer }

func (brokenSigner) Sign([]byte) ([]byte, error) { return []byte("no signature"), nil }

func TestSealsThatAreNotMade(t *testing.T) {
	w := newWorld(t)
	good := Seal{DeviceID: testDevice, Scope: ScopeRun, RunID: testRun, Head: w.head(), Seq: 4, Policy: PolicyHybrid}
	if _, err := good.Sign(brokenSigner{w.keys.signers[0]}); err == nil {
		t.Error("a signature that does not verify was given out")
	}
	for name, change := range map[string]func(*Seal){
		"a scope":                  func(s *Seal) { s.Scope = "all" },
		"a run of the install":     func(s *Seal) { s.Scope = ScopeInstall },
		"a negative seq":           func(s *Seal) { s.Seq = -1 },
		"a seq that is too large":  func(s *Seal) { s.Seq = maxWhole + 1 },
		"a time that is too large": func(s *Seal) { s.Ts = maxWhole + 1 },
		"no policy":                func(s *Seal) { s.Policy = "" },
	} {
		seal := good
		change(&seal)
		if _, err := seal.Sign(w.keys.signers...); err == nil {
			t.Errorf("%s: signed", name)
		}
	}
	for _, alg := range []string{AlgMLDSA87, AlgECDSAP384, "ed25519"} {
		for _, size := range []int{0, 31, 47, 49, 64} {
			if _, err := NewSigner(alg, make([]byte, size)); err == nil {
				t.Errorf("%s: a private key of %d zero bytes", alg, size)
			}
			if _, err := NewPublicKey(alg, make([]byte, size)); err == nil {
				t.Errorf("%s: a public key of %d bytes", alg, size)
			}
		}
	}
	if _, err := NewPublicKey(AlgECDSAP384, make([]byte, 96)); err == nil {
		t.Error("a point that is not on the curve")
	}
}

// handmade is a line that anybody can write: right in itself, and nothing covers it.
func handmade(t testing.TB, id int64, kind string, run *string, prev string, linked bool, members ...Member) InstallEntry {
	t.Helper()
	all := append(slices.Clone(members), Field("kind", TextValue(kind)), Field("ts", WholeValue(1766000000000000)))
	if run != nil {
		all = append(all, Field("run_id", TextValue(*run)))
	}
	if linked {
		all = append(all, Field("prev_hash", TextValue(prev)))
	}
	body, err := ObjectValue(all...).Canonical()
	if err != nil {
		t.Fatal(err)
	}
	return InstallEntry{ID: id, Kind: kind, RunID: run, Ts: 1766000000000000, Body: body, Hash: HashOf(body).String(), Prev: prev}
}

// A run whose records were taken away must not pass as deleted because somebody wrote a tombstone.
// The attacks are the ones
func TestAHandmadeTombstoneProvesNothing(t *testing.T) {
	w := newWorld(t)
	for range 3 {
		w.add("export", new(testRun), Field("file_sha384", TextValue("x")))
	}
	w.sealInstall()
	refused := func(name string, install []InstallEntry, seals [][]byte) {
		t.Helper()
		log := w.log()
		log.Records, log.Install, log.Seals = nil, install, seals
		if got := log.Verify(); got.Passed() || got.Deleted {
			t.Errorf("%s: %s", name, show(got))
		}
	}
	for _, id := range []int64{0, 1, 2, 3, 4, 5, 6, 7, 99, -1, maxWhole, -maxWhole} {
		for _, linked := range []bool{false, true} {
			prev := noEntry
			if id > 1 && id <= 6 {
				prev = w.install[id-2].Hash
			}
			stone := handmade(t, id, entryTombstone, new(testRun), prev, linked)
			real := w.install
			refused("alone", []InstallEntry{stone}, w.seals)
			refused("first", append([]InstallEntry{stone}, real...), w.seals)
			refused("last", append(slices.Clone(real), stone), w.seals)
			refused("twice", append(append([]InstallEntry{stone}, real...), stone), w.seals)
			sorted := append(slices.Clone(real), stone)
			slices.SortStableFunc(sorted, func(a, b InstallEntry) int { return int(max(-1, min(1, a.ID-b.ID))) })
			refused("in order", sorted, w.seals)
			if id >= 1 && id <= int64(len(real)) {
				replaced := slices.Clone(real)
				replaced[id-1] = stone
				refused("in place of an entry", replaced, w.seals)
				// The column says what the seal wants, and the body does not.
				forged := slices.Clone(replaced)
				forged[id-1].Hash = real[id-1].Hash
				refused("with the hash of the real entry", forged, w.seals)
			}
		}
	}
	// A valid seal of another device, and one of other keys, over the handmade entry.
	stone := handmade(t, 1, entryTombstone, new(testRun), noEntry, false)
	head, _ := ParseHash(stone.Hash)
	other, err := Seal{DeviceID: strings.Repeat("0", 36), Scope: ScopeInstall, Head: head, Seq: 1, Policy: PolicyHybrid}.Sign(w.keys.signers...)
	if err != nil {
		t.Fatal(err)
	}
	refused("under a seal of another device", []InstallEntry{stone}, [][]byte{other})
	mallory := world{t: t, keys: readKeys(t)[1]}
	refused("under a seal of other keys", []InstallEntry{stone}, [][]byte{mallory.seal(ScopeInstall, 1, head)})
}

func TestADeletion(t *testing.T) {
	w := newWorld(t)
	w.add(entryTombstone, new(testRun), Field("eventCount", WholeValue(4)),
		Field("chainHead", TextValue(w.head().String())), Field("headSeq", WholeValue(4)))
	log := w.log()
	log.Records, log.WholeInstall, log.Runs = nil, true, map[string]bool{}
	// Honest, and no seal covers it yet.
	if got := log.Verify(); !got.Passed() || !got.Unproven() {
		t.Errorf("the whole log before the seal: %s", show(got))
	}
	only := log
	only.RunID, only.Seals = "", nil
	if got := only.Verify(); !got.Passed() || kindsOf(got.Warnings) != "unproven-deletion" {
		t.Errorf("the installation log alone: %s", show(got))
	}
	w.sealInstall()
	log.Seals = w.seals
	for _, whole := range []bool{true, false} {
		log.WholeInstall = whole
		if got := log.Verify(); !got.Passed() || !got.Deleted || got.Unproven() {
			t.Errorf("whole %v, after the seal: %s", whole, show(got))
		}
	}
	// A link in the middle is cut, or an entry is taken out: the seal reaches no further.
	w.add("export", nil)
	w.add("export", nil)
	w.seals = w.seals[:1]
	w.sealInstall()
	log.Seals, log.Install = w.seals, w.install
	if got := log.Verify(); !got.Passed() {
		t.Fatalf("sealed two entries later: %s", show(got))
	}
	log.Install = slices.Delete(slices.Clone(w.install), 3, 4)
	if got := log.Verify(); got.Passed() || got.Deleted {
		t.Errorf("an entry between seal and tombstone is gone: %s", show(got))
	}
	log.Install = slices.Clone(w.install)
	log.Install[3].Ts++
	if got := log.Verify(); got.Passed() || got.Deleted {
		t.Errorf("a copy between seal and tombstone differs: %s", show(got))
	}
	// Without the seal of the tombstone, in a file.
	log.Install, log.Seals = w.install, w.seals[:1]
	if got := log.Verify(); got.Passed() || got.Deleted {
		t.Errorf("no seal in a file: %s", show(got))
	}
}

// A body that is an event record is never an entry, and a number of a false seal costs no memory.
func TestHostileInstallationLines(t *testing.T) {
	w := newWorld(t)
	for _, name := range []string{"schema", "seq"} {
		if _, err := MakeInstallEntry(1, 1, "export", nil, Hash{}, Field(name, WholeValue(1))); err == nil {
			t.Errorf("an entry with the member %s was made", name)
		}
	}
	w.sealInstall()
	log := w.log()
	log.Seals = append(slices.Clone(w.seals), w.seal(ScopeInstall, maxWhole, Hash{}))
	if got := log.Verify(); !got.Passed() {
		// In a file nobody can say that an entry should be there.
		t.Errorf("a seal over an entry that is not in the file: %s", show(got.Faults))
	}
	log.WholeInstall = true
	if got := log.Verify(); kindsOf(got.Faults) != "install-log" || *got.Faults[0].Entry != maxWhole {
		t.Errorf("a seal past the end of a whole log: %s", show(got.Faults))
	}
}

// Cost must grow with the size and not with its square: many equal lines, many seals, one long line.
func TestAHostileFileStaysCheap(t *testing.T) {
	w := newWorld(t)
	w.sealInstall()
	base := bytes.SplitAfter(w.file(), []byte{lineFeed})
	many := func(line []byte, count int) []byte {
		return append(bytes.Join(base, nil), bytes.Repeat(line, count)...)
	}
	last := len(base) - 2
	files := map[string][]byte{
		"entries of one id":     many(base[last], 20_000),
		"seals that fail":       many([]byte(`{"bytes":"e30=","schema":"aviary-seal/v1"}`+"\n"), 100_000),
		"line feeds":            many([]byte("\n"), 20_000_000),
		"a long record":         []byte(`{"schema":"aviary-export/v1","run_id":"r","device_id":"d","records":1}` + "\n" + strings.Repeat("[", 30_000_000)),
		"many short records":    append([]byte(`{"schema":"aviary-export/v1","run_id":"r","device_id":"d","records":500000}`+"\n"), bytes.Repeat([]byte("x\n"), 500_000)...),
		"a count that is false": []byte(`{"schema":"aviary-export/v1","run_id":"r","device_id":"d","records":9007199254740992}`),
	}
	for name, data := range files {
		started := time.Now()
		export, err := ReadExport(data)
		if err == nil {
			export.Verify(PolicyHybrid)
		}
		// No limit here: a slow machine is no fault. A square would take hours and end in the time limit of the
		// test itself.
		t.Logf("%s: %d bytes in %s (%v)", name, len(data), time.Since(started), err)
	}
}

func TestWhatIsNotExported(t *testing.T) {
	w := newWorld(t)
	content := func() ExportContent {
		return ExportContent{RunID: testRun, DeviceID: testDevice, Records: w.log().Records, Keys: w.keys.public,
			Seals: w.seals, Install: w.install}
	}
	var out bytes.Buffer
	x := content()
	x.Live = true
	if x.Write(&out) == nil {
		t.Error("a live run")
	}
	x = content()
	x.Faults.Add(FaultLink, AtSeq(2), "x")
	if x.Write(&out) == nil {
		t.Error("a run with a fault")
	}
	w.records[1] = append([]byte("\n"), w.records[1]...)
	x = content()
	if x.Write(&out) == nil {
		t.Error("a record with a line feed")
	}
	if out.Len() > 0 {
		t.Error("something was written before the refusal")
	}
	x.Force = true
	if err := x.Write(&out); err != nil {
		t.Fatal(err)
	}
	export, err := ReadExport(out.Bytes())
	if err != nil {
		t.Fatal(err)
	}
	if got := export.Verify(PolicyHybrid); kindsOf(got.Faults) != "link columns" || *got.Faults[1].Seq != 2 {
		t.Errorf("by force: %s", show(got.Faults))
	}
	x = content()
	x.Records, x.Force = slices.Values([]Stored{{}, {}}), true
	if x.Write(&out) == nil {
		t.Error("a run from before the chain")
	}
}

// An entry below the sealed one is reached through its link, and only through it.
func TestEnvelopesOfEntriesBelowASeal(t *testing.T) {
	w := newWorld(t)
	w.add("export", nil)
	w.sealInstall()
	seal, err := OpenSeal(w.seals[1], PolicyHybrid, KeysOf(w.keys.public...))
	if err != nil {
		t.Fatal(err)
	}
	at := Envelope{"aviary-install/v1", testDevice, StreamInstall, 3, w.install[2].Prev}
	if _, err := at.Check(w.install[2].Body, &seal); err != nil {
		t.Fatal(err)
	}
	for id := 2; id >= 1; id-- {
		if _, _, err := at.CheckBelow(w.install[2].Body); err == nil {
			t.Error("another entry was taken for the one below")
		}
		below, hash, err := at.CheckBelow(w.install[id-1].Body)
		if err != nil || hash.String() != w.install[id-1].Hash || below.Sequence != int64(id) || below.Sender != testDevice {
			t.Fatalf("entry %d: %+v (%v)", id, below, err)
		}
		at = below
	}
	if _, _, err := at.CheckBelow(w.install[0].Body); err == nil {
		t.Error("an entry below the first one")
	}
	claimed := Envelope{"aviary-install/v1", testDevice, StreamInstall, 3, w.install[2].Prev}
	if _, err := claimed.Check(w.install[2].Body, nil); err == nil {
		t.Error("a sender was believed without a seal")
	}
}
