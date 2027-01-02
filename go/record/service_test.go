package record

import (
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

// goVectors holds the logs with a known answer that this module writes.
const goVectors = "../../tests/fixtures/record-vectors-go"

const serviceStream = "run_01K2SERV1CE000000000000000"

func serviceEvent(seq int64, prev Hash) ServiceEvent {
	at := 1766000000000000 + seq*1_000_000
	return ServiceEvent{
		DeviceID: testDevice, EventID: "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a1" + string(rune('0'+seq)),
		Stream: serviceStream, Seq: seq, Prev: prev, Ts: at, SeenTs: at, Action: "user.sign-in", Outcome: "ok",
		Trust: TrustService, Source: "sign-in",
		Actor: &Actor{Kind: "person", ID: "anna@example.com", VouchedBy: "odin", VoucherID: "odin-1"},
	}
}

func relayedEvent(seq int64, prev Hash) ServiceEvent {
	e := serviceEvent(seq, prev)
	e.Trust, e.Source, e.SourceID, e.SeenTs = TrustRelayed, "directory", "audit/4711", e.Ts+90_000_000
	return e
}

// with gives a record with other members, as no writer of this module makes it. Absent takes one away.
func with(t testing.TB, record []byte, members ...Member) []byte {
	t.Helper()
	read, err := Read(record)
	if err != nil {
		t.Fatal(err)
	}
	all := read.Members().Members()
	for _, m := range members {
		all = slices.DeleteFunc(slices.Clone(all), func(is Member) bool { return is.Name == m.Name })
		if m.Value.kind != Absent {
			all = append(all, m)
		}
	}
	out, err := ObjectValue(all...).Canonical()
	if err != nil {
		t.Fatal(err)
	}
	return out
}

// chained makes each record with the hash of the one before it.
func chained(make ...func(seq int64, prev Hash) []byte) [][]byte {
	var out [][]byte
	var prev Hash
	for i, one := range make {
		out = append(out, one(int64(i)+1, prev))
		prev = HashOf(out[i])
	}
	return out
}

type goVector struct {
	name, what, run string
	records         [][]byte
	// sealed is the record under the seal. 0: the last one.
	sealed int64
	// change is done after the seal.
	change func([][]byte) [][]byte
	// begin is what the header says of the beginning.
	begin *Beginning
}

func goVectorList(t testing.TB) []goVector {
	service := func(change func(*ServiceEvent)) func(int64, Hash) []byte {
		return func(seq int64, prev Hash) []byte {
			e := serviceEvent(seq, prev)
			change(&e)
			made, err := e.Make()
			if err != nil {
				t.Fatal(err)
			}
			return made.Bytes
		}
	}
	event := func(e Event, run string) func(int64, Hash) []byte {
		return func(seq int64, prev Hash) []byte {
			e.DeviceID, e.RunID, e.Seq, e.Prev = testDevice, run, seq, prev
			made, err := e.Make(false)
			if err != nil {
				t.Fatal(err)
			}
			return made.Bytes
		}
	}
	other := func(make func(int64, Hash) []byte, members ...Member) func(int64, Hash) []byte {
		return func(seq int64, prev Hash) []byte { return with(t, make(seq, prev), members...) }
	}
	signIn := service(func(*ServiceEvent) {})
	refused := service(func(e *ServiceEvent) { e.Outcome, e.Actor = "blocked", nil })
	role := service(func(e *ServiceEvent) {
		e.Action, e.Targets = "role.changed", []Target{{"user", "bert@example.com"}, {"role", "admin"}}
		e.Attrs = ObjectValue(Field("was", TextValue("reader")))
	})
	relayed := service(func(e *ServiceEvent) { *e = relayedEvent(e.Seq, e.Prev) })

	start := event(markerAt(0, StartAttrs(Start{HeartbeatSeconds: 60})), testRun)
	beat := event(markerAt(20, HeartbeatAttrs()), testRun)
	end := event(markerAt(30, EndAttrs("completed", false)), testRun)
	said := markerAt(10, ObjectValue(Field("turn", WholeValue(1))))
	said.Kind, said.Origin, said.Trust = "assistant", originRuntime, trustAgent
	runtime := event(said, testRun)
	claim := func(kind string, attrs Value) func(int64, Hash) []byte {
		return other(runtime, Field("kind", TextValue(kind)), Field("attrs", attrs))
	}
	stream := chained(signIn, refused, role, signIn)
	long := chained(start, runtime, beat, runtime, end)
	from := func(first int64) func([][]byte) [][]byte {
		return func(all [][]byte) [][]byte { return all[first-1:] }
	}
	third := &Beginning{Seq: 3, PrevHash: HashOf(long[1]), HeartbeatSeconds: 60}
	return []goVector{
		{name: "service", what: "a service's log of its own acts", run: serviceStream, records: stream},
		{name: "relayed", what: "two records were fetched from another system", run: serviceStream,
			records: chained(signIn, relayed, role, relayed)},
		{name: "changed", what: "the second record of a service was changed", run: serviceStream, records: stream,
			change: func(all [][]byte) [][]byte {
				all[1] = with(t, all[1], Field("outcome", TextValue("ok")))
				return all
			}},
		{name: "removed", what: "the second record of a service was taken away", run: serviceStream, records: stream,
			change: func(all [][]byte) [][]byte { return slices.Delete(all, 1, 2) }},
		{name: "cut", what: "the last record of a service was taken away", run: serviceStream, records: stream,
			change: func(all [][]byte) [][]byte { return all[:3] }},
		{name: "unsealed-tail", what: "the last record of a service is behind the seal", run: serviceStream,
			records: stream, sealed: 3},
		{name: "another-trust", what: "a record of a service says trust host", run: serviceStream,
			records: chained(signIn, other(signIn, Field("trust", TextValue("host"))))},
		{name: "relayed-without-a-source-id", what: "a relayed record does not name its source's record",
			run: serviceStream, records: chained(signIn, other(relayed, Field("source_id", Value{})))},
		{name: "a-loss-is-none", what: "a service's record with the kind and trust of a loss of a run", run: serviceStream,
			records: chained(signIn, other(signIn, Field("kind", TextValue("loss"))))},
		{name: "run-event-in-a-service", what: "an event of a run in the log of a service", run: serviceStream,
			records: chained(signIn, event(said, serviceStream), signIn)},
		{name: "service-event-in-a-run", what: "a record of a service in the log of a run", run: testRun,
			records: chained(start, other(signIn, Field("run_id", TextValue(testRun))), end)},
		{name: "runtime", what: "a runtime reports of itself", run: testRun, records: chained(start, runtime, end)},
		{name: "runtime-says-it-ended", what: "a runtime writes an end marker, and the host none", run: testRun,
			records: chained(start, claim("lifecycle", EndAttrs("completed", false)))},
		{name: "runtime-says-it-started", what: "a runtime writes a start marker, and the host none", run: testRun,
			records: chained(claim("lifecycle", StartAttrs(Start{HeartbeatSeconds: 60})), beat, end)},
		{name: "runtime-says-a-loss", what: "a runtime writes a loss", run: testRun,
			records: chained(start, claim("loss", ObjectValue(Field("what", TextValue("gateway")))), end)},
		{name: "another-origin", what: "an origin that no version knows", run: testRun,
			records: chained(start, other(runtime, Field("origin", TextValue("agent.another"))), end)},
		{name: "begins-later", what: "the first two records are gone, and the header says so", run: testRun,
			records: long, change: from(3), begin: third},
		{name: "begins-after-another-record", what: "the header names another hash before the first record", run: testRun,
			records: long, change: from(3), begin: &Beginning{Seq: 3, PrevHash: HashOf(long[0])}},
		{name: "begins-later-than-it-says", what: "one record more is gone than the header says", run: testRun,
			records: long, change: from(4), begin: third},
		{name: "begins-later-unsaid", what: "the first two records are gone, and the header does not say so", run: testRun,
			records: long, change: from(3)},
	}
}

// file is the export file. It is written by hand where the writer would refuse the log.
func (v goVector) file(t testing.TB) []byte {
	keys := readKeys(t)[0]
	sealed := v.sealed
	if sealed == 0 {
		sealed = int64(len(v.records))
	}
	seal, err := Seal{DeviceID: testDevice, Scope: ScopeRun, RunID: v.run, Head: HashOf(v.records[sealed-1]), Seq: sealed,
		Ts: 1766000100000000, Policy: PolicyHybrid}.Sign(keys.signers...)
	if err != nil {
		t.Fatal(err)
	}
	records := slices.Clone(v.records)
	if v.change != nil {
		records = v.change(records)
	}
	var out bytes.Buffer
	err = ExportContent{RunID: v.run, DeviceID: testDevice, Keys: keys.public, Seals: [][]byte{seal}, Begin: v.begin,
		VerifiedAt: time.Unix(1766000200, 0), Records: func(yield func(Stored) bool) {
			for _, record := range records {
				if !yield(Stored{Bytes: record}) {
					return
				}
			}
		}}.Write(&out)
	if err != nil {
		t.Fatal(err)
	}
	return out.Bytes()
}

func (v goVector) caseOf(got Verdict, known bool) map[string]any {
	faults := func(all Faults) []map[string]any {
		out := []map[string]any{}
		for _, f := range all {
			one := map[string]any{"kind": f.Kind, "count": f.Count}
			if f.Seq != nil {
				one["seq"] = *f.Seq
			}
			out = append(out, one)
		}
		return out
	}
	out := map[string]any{"name": v.name, "what": v.what, "file": v.name + ".jsonl", "policy": PolicyHybrid,
		"records": got.Records, "losses": got.Losses, "faults": faults(got.Faults), "warnings": faults(got.Warnings)}
	if got.SealedThrough != nil {
		out["sealed_through"] = *got.SealedThrough
	}
	if known {
		out["relayed"] = got.Relayed
		if got.From > 1 {
			out["from"] = got.From
		}
	}
	return out
}

// The files of record-vectors-go and the answers for them. cases.json has the ones of this version, and older.json the
// ones of a reader that knows only the schema of a run.
func TestVectorsOfThisModule(t *testing.T) {
	write := os.Getenv("AVIARY_WRITE_VECTORS") == "1"
	var cases, older []map[string]any
	names := []string{".gitattributes", "README.md", "cases.json", "older.json"}
	for _, v := range goVectorList(t) {
		name := filepath.Join(goVectors, v.name+".jsonl")
		names = append(names, v.name+".jsonl")
		if write {
			if err := os.WriteFile(name, v.file(t), 0o644); err != nil {
				t.Fatal(err)
			}
		}
		data, err := os.ReadFile(name)
		if err != nil {
			t.Fatal(err)
		}
		export, err := ReadExport(data)
		if err != nil {
			t.Fatal(v.name, err)
		}
		// A signature is another one each time, so the lines of the records are compared.
		now, err := ReadExport(v.file(t))
		if err != nil || !bytes.Equal(now.records, export.records) {
			t.Errorf("%s: the code writes other records: %v", v.name, err)
		}
		cases = append(cases, v.caseOf(export.Verify(PolicyHybrid), true))
		log := export.Log(PolicyHybrid)
		log.Schema, log.Begin = Schema, nil
		older = append(older, v.caseOf(log.Verify(), false))
	}
	for name, list := range map[string][]map[string]any{"cases.json": cases, "older.json": older} {
		want, err := json.MarshalIndent(map[string]any{"cases": list}, "", "  ")
		if err != nil {
			t.Fatal(err)
		}
		want = append(want, '\n')
		if write {
			if err := os.WriteFile(filepath.Join(goVectors, name), want, 0o644); err != nil {
				t.Fatal(err)
			}
		}
		if got, err := os.ReadFile(filepath.Join(goVectors, name)); err != nil || !bytes.Equal(got, want) {
			t.Errorf("%s has not the answers of the code: %v", name, err)
		}
	}
	entries, err := os.ReadDir(goVectors)
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range entries {
		if !slices.Contains(names, entry.Name()) {
			t.Errorf("no test names the file %s", entry.Name())
		}
	}
}

// The answers once more by hand, so that a wrong one cannot come from the code alone.
func TestAnswersOfTheServiceVectors(t *testing.T) {
	type answer struct {
		faults  string
		relayed int
	}
	want := map[string]answer{
		"service": {}, "relayed": {relayed: 2}, "changed": {faults: "link"}, "removed": {faults: "seq link"},
		"cut": {faults: "seal unsealed-tail"}, "unsealed-tail": {faults: "unsealed-tail"},
		"another-trust": {faults: "columns"}, "relayed-without-a-source-id": {faults: "columns", relayed: 1},
		"a-loss-is-none": {}, "run-event-in-a-service": {faults: "schema"}, "service-event-in-a-run": {faults: "schema"},
		"runtime": {}, "runtime-says-it-ended": {faults: "not-ended"}, "runtime-says-it-started": {faults: "no-start"},
		"runtime-says-a-loss": {faults: "columns"}, "another-origin": {},
		"begins-later": {}, "begins-after-another-record": {faults: "link"},
		"begins-later-than-it-says": {faults: "seq link"}, "begins-later-unsaid": {faults: "seq link no-start"},
	}
	keys := readKeys(t)[0]
	ids := []string{keys.public[0].ID(), keys.public[1].ID()}
	for _, v := range goVectorList(t) {
		export, err := ReadExport(v.file(t))
		if err != nil {
			t.Fatal(err)
		}
		verdict, asRun := export.Trusted(PolicyHybrid, v.run, ids...)
		_, asService := export.TrustedService(PolicyHybrid, v.run, ids...)
		expected, listed := want[v.name]
		if got := (answer{kindsOf(verdict.Faults), verdict.Relayed}); !listed || got != expected {
			t.Errorf("%s: got %v, want %v", v.name, got, expected)
		}
		ok, service := expected.faults == "" && v.begin == nil, v.run == serviceStream
		if asRun != (ok && !service) || asService != (ok && service) {
			t.Errorf("%s: trusted as a run %v, as a service %v", v.name, asRun, asService)
		}
		if len(verdict.Losses) > 0 {
			t.Errorf("%s: counts a loss", v.name)
		}
	}
}

func TestWhatARuntimeSaysHasNoActor(t *testing.T) {
	e := goodEvent()
	e.Origin, e.Trust = originRuntime, trustAgent
	made, err := e.Make(false)
	if err != nil {
		t.Fatal(err)
	}
	actor := Field("actor", Actor{Kind: "person", ID: "anna", VouchedBy: "mac"}.value())
	record, err := Read(with(t, made.Bytes, actor))
	if err != nil {
		t.Fatal(err)
	}
	if _, state := record.Actor(); state != ActorNotRecorded {
		t.Errorf("an actor counts: %v", state)
	}
	for _, trust := range []string{"host", "guest", "guest-root"} {
		e.Trust = trust
		if _, err := e.Make(false); !errors.Is(err, ErrRefused) {
			t.Errorf("a runtime with the trust %s: %v", trust, err)
		}
	}
}

func TestTheActorOfAService(t *testing.T) {
	for _, e := range []ServiceEvent{serviceEvent(1, Hash{}), relayedEvent(1, Hash{})} {
		made, err := e.Make()
		if err != nil {
			t.Fatal(err)
		}
		record, _ := Read(made.Bytes)
		if actor, state := record.Actor(); state != ActorKnown || actor != *e.Actor {
			t.Errorf("%s: %v, %v", e.Trust, actor, state)
		}
	}
}

func TestEventsOfAServiceThatAreRefused(t *testing.T) {
	long := strings.Repeat("a", 129)
	for name, change := range map[string]func(*ServiceEvent){
		"sender":             func(e *ServiceEvent) { e.DeviceID = "me" },
		"event id":           func(e *ServiceEvent) { e.EventID = testDevice[:14] + "4" + testDevice[15:] },
		"stream":             func(e *ServiceEvent) { e.Stream = StreamInstall },
		"first with a hash":  func(e *ServiceEvent) { e.Prev = HashOf(nil) },
		"second without one": func(e *ServiceEvent) { e.Seq = 2 },
		"seq":                func(e *ServiceEvent) { e.Seq = 0 },
		"time":               func(e *ServiceEvent) { e.Ts = maxWhole + 1 },
		"time it was seen":   func(e *ServiceEvent) { e.SeenTs = -maxWhole - 1 },
		"no action":          func(e *ServiceEvent) { e.Action = "" },
		"action too long":    func(e *ServiceEvent) { e.Action = long },
		"action in capitals": func(e *ServiceEvent) { e.Action = "User.signIn" },
		"two dots":           func(e *ServiceEvent) { e.Action = "user..in" },
		"dot at the end":     func(e *ServiceEvent) { e.Action = "user." },
		"outcome":            func(e *ServiceEvent) { e.Outcome = "fine" },
		"trust":              func(e *ServiceEvent) { e.Trust = trustHost },
		"no source":          func(e *ServiceEvent) { e.Source = "" },
		"source too long":    func(e *ServiceEvent) { e.Source = long },
		"source with a line": func(e *ServiceEvent) { e.Source = "a\nb" },
		"source id":          func(e *ServiceEvent) { e.SourceID = "\x00" },
		"relayed with no id": func(e *ServiceEvent) { e.Trust = TrustRelayed },
		"actor":              func(e *ServiceEvent) { e.Actor = &Actor{Kind: "person", VouchedBy: "mac"} },
		"type of a target":   func(e *ServiceEvent) { e.Targets = []Target{{"A user", "1"}} },
		"id of a target":     func(e *ServiceEvent) { e.Targets = []Target{{"user", ""}} },
		"attrs":              func(e *ServiceEvent) { e.Attrs = TextValue("x") },
		"null in the attrs":  func(e *ServiceEvent) { e.Attrs = ObjectValue(Field("x", NullValue())) },
		"too large": func(e *ServiceEvent) {
			e.Attrs = ObjectValue(Field("x", TextValue(strings.Repeat("a", MaxRecord))))
		},
	} {
		e := serviceEvent(1, Hash{})
		change(&e)
		if _, err := e.Make(); !errors.Is(err, ErrRefused) {
			t.Errorf("%s: %v", name, err)
		}
	}
	e := serviceEvent(1, Hash{})
	e.Action, e.Source = long[:128], long[:128]
	if _, err := e.Make(); err != nil {
		t.Errorf("at the limit: %v", err)
	}
}

func TestTheEnvelopeOfAService(t *testing.T) {
	made, err := serviceEvent(1, Hash{}).Make()
	if err != nil {
		t.Fatal(err)
	}
	sent := Envelope{Schema: SchemaService, Sender: testDevice, Stream: serviceStream, Sequence: 1}
	if hash, err := sent.Check(made.Bytes, nil); err != nil || hash != made.Hash {
		t.Errorf("%v", err)
	}
	sent.Schema = Schema
	if _, err := sent.Check(made.Bytes, nil); err == nil {
		t.Error("a record of a service was taken as one of a run")
	}
	sent.Schema = "odin-event/v2"
	if _, err := sent.Check(made.Bytes, nil); !errors.Is(err, ErrUnknownSchema) {
		t.Errorf("another version: %v", err)
	}
}
