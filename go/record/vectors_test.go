package record

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io/fs"
	"maps"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// vectorRoot holds the logs with a known answer. They are read where they are, never copied.
const vectorRoot = "../../tests/fixtures/record-vectors"

// The groups of cases with the number of cases each. A number that changes means that the vectors
// changed, so somebody has to look.
var vectorGroups = map[string]int{
	"actor": 6, "chain": 37, "markers": 39, "records": 4, "seals": 44, "install-log": 29, "exports": 29,
}

type vectorFault struct {
	Kind      FaultKind `json:"kind"`
	Count     int       `json:"count"`
	Seq       *int64    `json:"seq"`
	InstallID *int64    `json:"install_id"`
}

type vectorCase struct {
	Name          string         `json:"name"`
	What          string         `json:"what"`
	File          string         `json:"file"`
	Policy        string         `json:"policy"`
	NotAnExport   bool           `json:"not_an_export"`
	Faults        []vectorFault  `json:"faults"`
	Warnings      []vectorFault  `json:"warnings"`
	Losses        map[string]int `json:"losses"`
	SealedThrough *int64         `json:"sealed_through"`
	Records       int            `json:"records"`
	Deleted       bool           `json:"deleted"`
	FailClosedOff bool           `json:"fail_closed_off"`
	Legacy        bool           `json:"legacy"`
	KeyIDs        []string       `json:"key_ids"`
	Actors        []struct {
		Seq   int64  `json:"seq"`
		Shown string `json:"shown"`
	} `json:"actors"`
}

// readVector decodes a file of the vectors. A member that no test knows fails: it may be a new group.
func readVector(t testing.TB, name string, into any) {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(vectorRoot, name))
	if err != nil {
		t.Fatal(err)
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(into); err != nil {
		t.Fatalf("%s: %v", name, err)
	}
}

func readCases(t testing.TB, group string) []vectorCase {
	t.Helper()
	var file struct {
		Cases []vectorCase `json:"cases"`
	}
	readVector(t, group+"/cases.json", &file)
	return file.Cases
}

type vectorRun struct {
	options Options
	records []Stored
}

// readRun gives the records of a file and what they are held against.
func readRun(t testing.TB, file string) vectorRun {
	t.Helper()
	log := readLog(t, file)
	return vectorRun{
		options: Options{RunID: log.RunID, DeviceID: log.DeviceID, Database: log.Database, LiveAt: log.LiveAt},
		records: slices.Collect(log.Records),
	}
}

func readFile(t testing.TB, file string) []byte {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(vectorRoot, file))
	if err != nil {
		t.Fatal(err)
	}
	return data
}

// readLog reads an export file, or the file beside it for what no export can carry.
func readLog(t testing.TB, file string) Log {
	t.Helper()
	if path.Ext(file) == ".json" {
		return readDatabase(t, file)
	}
	export, err := ReadExport(readFile(t, file))
	if err != nil {
		t.Fatalf("%s: %v", file, err)
	}
	return export.Log(PolicyHybrid)
}

type vectorKey struct {
	Alg       string `json:"alg"`
	KeyID     string `json:"key_id"`
	PublicKey []byte `json:"public_key"`
}

func (k vectorKey) key(t testing.TB) PublicKey {
	t.Helper()
	key, err := NewPublicKey(k.Alg, k.PublicKey)
	if err != nil || key.ID() != k.KeyID {
		t.Fatalf("a key of the vectors: %v", err)
	}
	return key
}

func readDatabase(t testing.TB, file string) Log {
	t.Helper()
	var from struct {
		RunID    string `json:"run_id"`
		DeviceID string `json:"device_id"`
		Live     bool   `json:"live"`
		Now      int64  `json:"now"`
		Records  []struct {
			Bytes []byte `json:"bytes"`
			Hash  string `json:"hash"`
			Prev  string `json:"prev_hash"`
		} `json:"records"`
		ExistingRuns []string `json:"existing_runs"`
		InstallLog   []struct {
			ID    int64   `json:"id"`
			Kind  string  `json:"kind"`
			RunID *string `json:"run_id"`
			Ts    int64   `json:"ts"`
			Body  []byte  `json:"body"`
			Hash  string  `json:"hash"`
			Prev  string  `json:"prev_hash"`
		} `json:"install_log"`
		InstallLogComplete bool        `json:"install_log_complete"`
		Keys               []vectorKey `json:"keys"`
		Seals              [][]byte    `json:"seals"`
	}
	readVector(t, file, &from)
	out := Log{RunID: from.RunID, DeviceID: from.DeviceID, Database: true, Seals: from.Seals,
		WholeInstall: from.InstallLogComplete, Policy: PolicyHybrid, Keys: Keys{}}
	if from.Live {
		out.LiveAt = from.Now
	}
	if from.ExistingRuns != nil {
		out.Runs = map[string]bool{}
		for _, run := range from.ExistingRuns {
			out.Runs[run] = true
		}
	}
	for _, key := range from.Keys {
		out.Keys[key.KeyID] = key.key(t)
	}
	for _, e := range from.InstallLog {
		out.Install = append(out.Install, InstallEntry{e.ID, e.Kind, e.RunID, e.Ts, e.Body, e.Hash, e.Prev})
	}
	var records []Stored
	for _, record := range from.Records {
		records = append(records, Stored{Bytes: record.Bytes, Hash: record.Hash, Link: record.Prev})
	}
	out.Records = slices.Values(records)
	return out
}

func (r vectorRun) check() Result {
	chain := NewChain(r.options)
	for _, record := range r.records {
		_, _ = chain.Add(record)
	}
	return chain.Result()
}

// allFaults joins the two steps in the order of finding.
func (r Result) allFaults() Faults {
	all := slices.Clone(r.Faults)
	all.Merge(r.Markers)
	return all
}

func sameNumber(a, b *int64) bool {
	if a == nil || b == nil {
		return a == b
	}
	return *a == *b
}

func sameFaults(got Faults, want []vectorFault) bool {
	return slices.EqualFunc(got, want, func(g Fault, w vectorFault) bool {
		return g.Kind == w.Kind && g.Count == w.Count && sameNumber(g.Seq, w.Seq) && sameNumber(g.Entry, w.InstallID)
	})
}

// Every case with its whole answer.
func TestRunsOfTheVectors(t *testing.T) {
	for group, count := range vectorGroups {
		cases := readCases(t, group)
		if len(cases) != count {
			t.Errorf("%s has %d cases, not %d", group, len(cases), count)
		}
		for _, c := range cases {
			t.Run(group+"/"+c.Name, func(t *testing.T) {
				if c.NotAnExport {
					if _, err := ReadExport(readFile(t, c.File)); !errors.Is(err, ErrNotAnExport) {
						t.Fatalf("read as an export: %v", err)
					}
					return
				}
				log := readLog(t, c.File)
				log.Policy = SealPolicy(c.Policy)
				checkVerdict(t, c, log.Verify())
				records := slices.Collect(log.Records)
				for _, actor := range c.Actors {
					record, err := Read(records[actor.Seq-1].Bytes)
					if err != nil || record.ShowActor() != actor.Shown {
						t.Errorf("actor of %d: got %q (%v), want %q", actor.Seq, record.ShowActor(), err, actor.Shown)
					}
				}
				if len(c.KeyIDs) > 0 {
					export, err := ReadExport(readFile(t, c.File))
					if err != nil || !slices.Equal(export.KeyIDs, c.KeyIDs) {
						t.Errorf("keys: got %q (%v), want %q", export.KeyIDs, err, c.KeyIDs)
					}
				}
			})
		}
	}
}

func checkVerdict(t *testing.T, c vectorCase, got Verdict) {
	t.Helper()
	if !sameFaults(got.Faults, c.Faults) {
		t.Errorf("faults: got %s, want %s", show(got.Faults), show(c.Faults))
	}
	if !sameFaults(got.Warnings, c.Warnings) {
		t.Errorf("warnings: got %s, want %s", show(got.Warnings), show(c.Warnings))
	}
	if !maps.Equal(got.Losses, c.Losses) {
		t.Errorf("losses: got %v, want %v", got.Losses, c.Losses)
	}
	if !sameNumber(got.SealedThrough, c.SealedThrough) {
		t.Errorf("sealed through: got %s, want %s", show(got.SealedThrough), show(c.SealedThrough))
	}
	if got.Records != c.Records || got.Deleted != c.Deleted || got.FailClosedOff != c.FailClosedOff || got.Legacy != c.Legacy {
		t.Errorf("records %d, deleted %v, fail closed off %v, legacy %v; want %d, %v, %v, %v",
			got.Records, got.Deleted, got.FailClosedOff, got.Legacy, c.Records, c.Deleted, c.FailClosedOff, c.Legacy)
	}
}

func show(faults any) string {
	text, _ := json.Marshal(faults)
	return string(text)
}

func TestNoVectorIsPassedOver(t *testing.T) {
	used := map[string]bool{"README.md": true, "canonical.json": true, "envelope.json": true,
		"signatures.json": true, "test-keys.json": true, "records/records.json": true, ".gitattributes": true}
	for group := range vectorGroups {
		used[group+"/cases.json"] = true
		for _, c := range readCases(t, group) {
			used[path.Clean(c.File)] = true
		}
	}
	err := fs.WalkDir(os.DirFS(vectorRoot), ".", func(name string, entry fs.DirEntry, err error) error {
		if err == nil && !entry.IsDir() && !used[name] {
			t.Errorf("no test names the file %s", name)
		}
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
}

func TestSignaturesOfTheVectors(t *testing.T) {
	var file struct {
		Signatures []struct {
			Alg     string `json:"alg"`
			Context string `json:"context"`
			KeyID   string `json:"key_id"`
			Message string `json:"message"`
			Sig     []byte `json:"sig"`
		} `json:"signatures"`
	}
	readVector(t, "signatures.json", &file)
	keys := Keys{}
	for _, pair := range readKeys(t) {
		for _, key := range pair.public {
			keys[key.ID()] = key
		}
	}
	if len(file.Signatures) < 336 {
		t.Errorf("only %d signatures", len(file.Signatures))
	}
	contexts := 0
	for i, s := range file.Signatures {
		key, ok := keys.find(s.Alg, s.KeyID)
		if !ok {
			t.Fatalf("signature %d is of a key that is not in the vectors", i)
		}
		if s.Context != "" {
			contexts++
		}
		// The context stays empty, so a signature with one is no signature here.
		if got, want := key.verify([]byte(s.Message), s.Sig), s.Context == ""; got != want {
			t.Errorf("signature %d of %s: got %v, want %v", i, s.Alg, got, want)
		}
		if key.verify([]byte(s.Message+" "), s.Sig) {
			t.Errorf("signature %d of %s fits another message", i, s.Alg)
		}
	}
	if contexts == 0 {
		t.Error("no signature has a context")
	}
}

type keyPair struct {
	name    string
	public  []PublicKey
	signers []Signer
}

// readKeys reads the keys that made the vectors. They are for tests and guard nothing.
func readKeys(t testing.TB) []keyPair {
	t.Helper()
	var file struct {
		Keys []struct {
			Name   string      `json:"name"`
			Seed   []byte      `json:"ml_dsa_87_seed"`
			P384   []byte      `json:"p384_private_key"`
			Public []vectorKey `json:"public_keys"`
		} `json:"keys"`
	}
	readVector(t, "test-keys.json", &file)
	var out []keyPair
	for _, k := range file.Keys {
		pair := keyPair{name: k.Name}
		for i, private := range [][]byte{k.Seed, k.P384} {
			signer, err := NewSigner([]string{AlgMLDSA87, AlgECDSAP384}[i], private)
			if err != nil {
				t.Fatal(err)
			}
			pair.signers = append(pair.signers, signer)
			pair.public = append(pair.public, k.Public[i].key(t))
			if signer.Public().ID() != k.Public[i].KeyID {
				t.Fatalf("the private key %s gives another public one", k.Name)
			}
		}
		out = append(out, pair)
	}
	return out
}

func TestEnvelopesOfTheVectors(t *testing.T) {
	var file struct {
		Cases []struct {
			Name        string `json:"name"`
			What        string `json:"what"`
			Answer      string `json:"answer"`
			Body        string `json:"body"`
			Hash        string `json:"hash"`
			InstallSeal string `json:"install_seal"`
			Sent        struct {
				Schema   string `json:"schema"`
				Sender   string `json:"sender"`
				Stream   string `json:"stream"`
				Sequence int64  `json:"sequence"`
				Prev     string `json:"prev_hash"`
			} `json:"sent"`
		} `json:"cases"`
		Prefixes []struct {
			Prefix string `json:"prefix"`
			Known  bool   `json:"known"`
		} `json:"prefixes"`
	}
	readVector(t, "envelope.json", &file)
	if len(file.Cases) != 12 || len(file.Prefixes) != 10 {
		t.Errorf("%d cases and %d prefixes", len(file.Cases), len(file.Prefixes))
	}
	keys := KeysOf(readKeys(t)[0].public...)
	for _, c := range file.Cases {
		t.Run(c.Name, func(t *testing.T) {
			var seal *Seal
			if c.InstallSeal != "" {
				opened, err := OpenSeal([]byte(c.InstallSeal), PolicyHybrid, keys)
				if err != nil {
					t.Fatal(err)
				}
				seal = &opened
			}
			sent := Envelope{c.Sent.Schema, c.Sent.Sender, c.Sent.Stream, c.Sent.Sequence, c.Sent.Prev}
			hash, err := sent.Check([]byte(c.Body), seal)
			answer := "refused"
			switch {
			case err == nil:
				answer = "accepted"
			case errors.Is(err, ErrUnknownSchema):
				answer = "unknown"
			case errors.Is(err, ErrNoSender):
				answer = "kept-apart"
			}
			if answer != c.Answer {
				t.Errorf("got %s (%v), want %s", answer, err, c.Answer)
			}
			if (answer == "accepted" || answer == "kept-apart") && hash.String() != c.Hash {
				t.Errorf("got the hash %s, want %s", hash, c.Hash)
			}
		})
	}
	for _, p := range file.Prefixes {
		if Prefix(p.Prefix).Known() != p.Known {
			t.Errorf("the prefix %q is known: %v", p.Prefix, !p.Known)
		}
	}
}

type canonicalVectors struct {
	Read []struct {
		Name      string `json:"name"`
		Accepted  bool   `json:"accepted"`
		Canonical string `json:"canonical"`
		Input     string `json:"input"`
		InputHex  string `json:"input_hex"`
	} `json:"read"`
	Write []struct {
		Name      string `json:"name"`
		Canonical string `json:"canonical"`
		Members   []struct {
			Name  string `json:"name"`
			Value int64  `json:"value"`
		} `json:"members"`
	} `json:"write"`
	Hash []struct {
		Name       string `json:"name"`
		Bytes      string `json:"bytes"`
		Hash       string `json:"hash"`
		NotTheHash string `json:"not_the_hash"`
	} `json:"hash"`
}

func readCanonical(t testing.TB) canonicalVectors {
	t.Helper()
	var file canonicalVectors
	readVector(t, "canonical.json", &file)
	return file
}

func TestCanonicalVectors(t *testing.T) {
	file := readCanonical(t)
	if len(file.Read) != 53 || len(file.Write) != 1 || len(file.Hash) != 2 {
		t.Errorf("read %d, write %d, hash %d", len(file.Read), len(file.Write), len(file.Hash))
	}
	for _, c := range file.Read {
		t.Run(c.Name, func(t *testing.T) {
			input, err := hex.DecodeString(c.InputHex)
			if err != nil {
				t.Fatal(err)
			}
			value, err := Parse(input, MaxRecord)
			if !c.Accepted {
				if err == nil {
					t.Fatal("accepted")
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if out, err := value.Canonical(); err != nil || string(out) != c.Canonical {
				t.Errorf("got %q (%v), want %q", out, err, c.Canonical)
			}
		})
	}
	for _, c := range file.Write {
		var members []Member
		for _, m := range c.Members {
			members = append(members, Field(m.Name, WholeValue(m.Value)))
		}
		value := ObjectValue(members...)
		// The order is a matter of the writer alone: a log holds no such name.
		if out, err := (writer{names: anyNames}).write(value, 0); err != nil || string(out) != c.Canonical {
			t.Errorf("%s: got %q (%v), want %q", c.Name, out, err, c.Canonical)
		}
		if _, err := value.Canonical(); err == nil {
			t.Errorf("%s: a name that is not ASCII was written", c.Name)
		}
	}
	for _, c := range file.Hash {
		if got := HashOf([]byte(c.Bytes)).String(); got != c.Hash || got == c.NotTheHash {
			t.Errorf("%s: got %s, want %s", c.Name, got, c.Hash)
		}
		if got := hashName + DigestOf([]byte(c.Bytes)).SHA384; got != c.NotTheHash {
			t.Errorf("%s: the digest of content is %s, want %s", c.Name, got, c.NotTheHash)
		}
	}
}

type vectorEvent struct {
	DeviceID string  `json:"device_id"`
	RunID    string  `json:"run_id"`
	EventID  string  `json:"event_id"`
	Seq      int64   `json:"seq"`
	PrevHash string  `json:"prev_hash"`
	Ts       int64   `json:"ts"`
	EndTs    *int64  `json:"end_ts"`
	Kind     string  `json:"kind"`
	Origin   string  `json:"origin"`
	Trust    string  `json:"trust"`
	Outcome  string  `json:"outcome"`
	Summary  string  `json:"summary"`
	Parent   *int64  `json:"parent_seq"`
	ToolUse  *string `json:"tool_use_id"`
	Actor    *struct {
		Kind      string `json:"kind"`
		ID        string `json:"id"`
		VouchedBy string `json:"vouched_by"`
		VoucherID string `json:"voucher_id"`
	} `json:"actor"`
	AttrsJSON  *string `json:"attrs_json"`
	BlobsJSON  *string `json:"blobs_json"`
	KnownBlobs map[string]struct {
		SHA384 string `json:"sha384"`
		Fault  string `json:"fault"`
	} `json:"known_blobs"`
}

func (v vectorEvent) event(t *testing.T) Event {
	t.Helper()
	e := Event{
		DeviceID: v.DeviceID, RunID: v.RunID, EventID: v.EventID, Seq: v.Seq, Ts: v.Ts, EndTs: v.EndTs,
		Kind: v.Kind, Origin: v.Origin, Trust: v.Trust, Outcome: v.Outcome, Summary: v.Summary,
		ParentSeq: v.Parent, ToolUseID: v.ToolUse,
	}
	if v.PrevHash != "" {
		var ok bool
		if e.Prev, ok = ParseHash(v.PrevHash); !ok {
			t.Fatal("prev_hash of the vector")
		}
	}
	if v.Actor != nil {
		e.Actor = &Actor{Kind: v.Actor.Kind, ID: v.Actor.ID, VouchedBy: v.Actor.VouchedBy, VoucherID: v.Actor.VoucherID}
	}
	if v.AttrsJSON != nil {
		var err error
		if e.Attrs, err = ParsePlain([]byte(*v.AttrsJSON), MaxLine); err != nil {
			t.Fatal(err)
		}
	}
	if v.BlobsJSON != nil {
		blobs, err := ParsePlain([]byte(*v.BlobsJSON), MaxLine)
		if err != nil {
			t.Fatal(err)
		}
		e.Blobs = []Blob{}
		for _, m := range blobs.Members() {
			name, ok := m.Value.Text()
			if !ok {
				t.Fatal("a vector with blobs that are no texts: Blob has no form for it")
			}
			known := v.KnownBlobs[name]
			e.Blobs = append(e.Blobs, Blob{Part: m.Name, Name: name, SHA384: known.SHA384, Fault: known.Fault})
		}
	}
	return e
}

func TestRecordsTheWriterMakes(t *testing.T) {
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
		Refused []struct {
			Name      string   `json:"name"`
			What      string   `json:"what"`
			StoreOpen bool     `json:"store_open"`
			ArgvBytes int      `json:"argv_bytes"`
			ArgvHex   []string `json:"argv_hex"`
		} `json:"refused"`
	}
	readVector(t, "records/records.json", &file)
	if len(file.Records) != 62 || len(file.Refused) != 2 {
		t.Errorf("%d records and %d refused", len(file.Records), len(file.Refused))
	}
	next := map[string]int{}
	for _, c := range file.Records {
		t.Run(c.File+"/"+c.Name, func(t *testing.T) {
			made, err := c.Event.event(t).Make(c.StoreOpen)
			if err != nil {
				t.Fatal(err)
			}
			if string(made.Bytes) != c.Record || len(made.Bytes) != c.Bytes || made.Hash.String() != c.Hash {
				t.Errorf("got  %.2000s\nwant %.2000s", made.Bytes, c.Record)
			}
			record, err := Read(made.Bytes)
			if err != nil {
				t.Fatal(err)
			}
			var moved []string
			for _, name := range []string{"attrs_blob", "attrs_form", "attrs_omitted", "blobs_blob", "summary_cut", "tool_use_id_cut"} {
				if record.Get(name).Kind() != Absent {
					moved = append(moved, name)
				}
			}
			if !slices.Equal(moved, c.Moved) {
				t.Errorf("moved: got %q, want %q", moved, c.Moved)
			}
			written := map[string]string{}
			for _, m := range made.Moved {
				written[m.Member] = string(m.Content)
			}
			if !maps.Equal(written, c.BlobsWritten) {
				t.Errorf("the content of the blobs differs: %d of %d", len(written), len(c.BlobsWritten))
			}
			// The file has the same records in the same order.
			at := next[c.File]
			next[c.File]++
			if run := readRun(t, c.File); at >= len(run.records) || !bytes.Equal(run.records[at].Bytes, made.Bytes) {
				t.Errorf("record %d of %s is another one", at+1, c.File)
			}
		})
	}
	for _, c := range file.Refused {
		t.Run(c.Name, func(t *testing.T) {
			argv := []Value{TextValue(strings.Repeat("x", c.ArgvBytes))}
			if len(c.ArgvHex) > 0 {
				argv = nil
			}
			for _, text := range c.ArgvHex {
				raw, err := hex.DecodeString(text)
				if err != nil {
					t.Fatal(err)
				}
				argv = append(argv, TextValue(string(raw)))
			}
			e := goodEvent()
			e.Kind, e.Attrs = "process", ObjectValue(Field("act", TextValue("exec")),
				Field("step", TextValue("opened")), Field("id", TextValue("main")), Field("argv", ArrayValue(argv...)))
			wantRefused(t, e, c.StoreOpen)
		})
	}
}
