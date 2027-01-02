package record

import (
	"bytes"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"iter"
	"slices"
	"strings"
	"time"
)

// The schemas of the lines of an export file. A seal line has the name of the seal in it.
const (
	schemaExport  = "aviary-export/v1"
	schemaKey     = "aviary-key/v1"
	schemaInstall = "aviary-install/v1"
)

const lineFeed = 0x0A

// ErrNotAnExport says that a file has not the form of section 10 of the contract. Nothing in it was
// checked.
var ErrNotAnExport = errors.New("not an export file")

func notAnExport(format string, args ...any) error {
	return fmt.Errorf("%w: %s", ErrNotAnExport, fmt.Sprintf(format, args...))
}

// Export is an export file that was read and not checked yet. Everything in it is a claim of the
// file, the keys as well.
type Export struct {
	RunID, DeviceID string
	// Schema is SchemaService when the first record is one of a service, and else Schema. All records must have
	// the same.
	Schema string
	// Claims of the header are for a person to see. They make no check weaker.
	Claims Claims
	// KeyIDs are the ids of the keys in the file, each once, in the order of the file. A key whose id is not
	// the digest of the key, or whose algorithm is not known, is left out. [Verdict.SignedBy] says which of
	// them signed.
	KeyIDs []string
	// Begin is where the records begin when the header says that the first ones are gone, or nil. It is a claim as well.
	Begin *Beginning

	keys    Keys
	records []byte
	seals   [][]byte
	install []InstallEntry
}

// nextLine cuts the first line that is not empty. Only a line feed ends a line.
func nextLine(data []byte) (line, rest []byte, ok bool) {
	for len(data) > 0 {
		line, rest, _ = bytes.Cut(data, []byte{lineFeed})
		if len(line) > 0 {
			return line, rest, true
		}
		data = rest
	}
	return nil, nil, false
}

// ReadExport reads the bytes of a file. They must not change while the Export is in use: its records
// are parts of them.
func ReadExport(data []byte) (*Export, error) {
	first, rest, _ := nextLine(data)
	header, err := Parse(first, MaxLine)
	run, named := header.Get("run_id").Text()
	device, sent := header.Get("device_id").Text()
	count, counted := header.Get("records").Whole()
	if err != nil || !header.Get("schema").is(schemaExport) || !named || !sent || !counted || count < 0 {
		return nil, notAnExport("the first line is not an export header")
	}
	out := &Export{RunID: run, DeviceID: device, Schema: Schema, Claims: claimsIn(header), keys: Keys{}, records: rest}
	if out.Begin, err = beginIn(header.Get("begins")); err != nil {
		return nil, err
	}
	for range count {
		var ok bool
		if _, rest, ok = nextLine(rest); !ok {
			return nil, notAnExport("the header counts %d records and the file has fewer", count)
		}
	}
	out.records = out.records[:len(out.records)-len(rest)]
	if line, _, ok := nextLine(out.records); ok {
		if record, err := Read(line); err == nil && record.Get("schema").is(SchemaService) {
			out.Schema = SchemaService
		}
	}
	for {
		line, after, ok := nextLine(rest)
		if !ok {
			return out, nil
		}
		if err := out.line(line); err != nil {
			return nil, err
		}
		rest = after
	}
}

func beginIn(value Value) (*Beginning, error) {
	if value.kind == Absent {
		return nil, nil
	}
	seq, numbered := value.Get("seq").Whole()
	text, named := value.Get("prev_hash").Text()
	hash, right := ParseHash(text)
	beat, given := value.Get("heartbeat_seconds").Whole()
	if !numbered || seq < 2 || !named || !right || !given && value.Get("heartbeat_seconds").kind != Absent {
		return nil, notAnExport("the header does not say where the records begin")
	}
	return &Beginning{Seq: seq, PrevHash: hash, HeartbeatSeconds: beat}, nil
}

// line reads a line after the records.
func (x *Export) line(line []byte) error {
	value, err := Parse(line, MaxLine)
	schema, ok := value.Get("schema").Text()
	if err != nil || !ok {
		return notAnExport("a line after the records is not an export entry")
	}
	switch schema {
	case schemaKey:
		alg, hasAlg := value.Get("alg").Text()
		id, hasID := value.Get("key_id").Text()
		raw, hasKey := base64Of(value.Get("public_key"))
		if !hasAlg || !hasID || !hasKey {
			return notAnExport("a key line is incomplete")
		}
		if key, err := NewPublicKey(alg, raw); err == nil && key.id == id {
			if _, again := x.keys[id]; !again {
				x.KeyIDs = append(x.KeyIDs, id)
			}
			x.keys[id] = key
		}
	case PrefixSeal.schema():
		seal, ok := base64Of(value.Get("bytes"))
		if !ok {
			return notAnExport("a seal line is incomplete")
		}
		x.seals = append(x.seals, seal)
	case schemaInstall:
		entry, ok := entryOf(value)
		if !ok {
			return notAnExport("an installation log line is incomplete")
		}
		x.install = append(x.install, entry)
	default:
		return notAnExport("an unknown line: %s", Quote(schema))
	}
	return nil
}

func entryOf(line Value) (InstallEntry, bool) {
	var e InstallEntry
	var ok [7]bool
	e.ID, ok[0] = line.Get("id").Whole()
	e.Kind, ok[1] = line.Get("kind").Text()
	e.Ts, ok[2] = line.Get("ts").Whole()
	e.Body, ok[3] = base64Of(line.Get("body"))
	e.Hash, ok[4] = line.Get("hash").Text()
	e.Prev, ok[5] = line.Get("prev_hash").Text()
	e.RunID, ok[6] = optionalText(line.Get("run_id"))
	return e, ok == [7]bool{true, true, true, true, true, true, true}
}

// Log gives what the verifier needs. The keys in it are the ones of the file, so a verdict on it
// says nothing about the sender: see [Export.Verify]. A file is always checked as an ended run.
func (x *Export) Log(policy SealPolicy) Log {
	return Log{RunID: x.RunID, Schema: x.Schema, DeviceID: x.DeviceID, Records: x.stored(), Seals: x.seals,
		Install: x.install, Keys: x.keys, Policy: policy, Begin: x.Begin}
}

// Lines goes over the records as they stand in the file.
func (x *Export) Lines() iter.Seq[[]byte] {
	return func(yield func([]byte) bool) {
		for line, rest, ok := nextLine(x.records); ok; line, rest, ok = nextLine(rest) {
			if !yield(line) {
				return
			}
		}
	}
}

func (x *Export) stored() iter.Seq[Stored] {
	return func(yield func(Stored) bool) {
		for line := range x.Lines() {
			if !yield(Stored{Bytes: line}) {
				return
			}
		}
	}
}

// Verify checks the file with the keys that it brings along. Without a fault it says only that the file
// fits together: anybody can write such a file with keys of his own. Look at [Export.KeysAre] as well,
// or use [Export.Trusted].
func (x *Export) Verify(policy SealPolicy) Verdict { return x.Log(policy).Verify() }

// KeysAre is true when the file has exactly the keys with these ids, and at least one was named.
func (x *Export) KeysAre(ids ...string) bool {
	wanted := make(map[string]bool, len(ids))
	for _, id := range ids {
		wanted[id] = true
		if _, ok := x.keys[id]; !ok {
			return false
		}
	}
	for _, id := range x.KeyIDs {
		if !wanted[id] {
			return false
		}
	}
	return len(ids) > 0
}

// Trusted is the question of a program when no person looks at the answer: is this the good log of the
// run that I mean, from the sender that I mean? The run and the ids of the sender's keys must come from
// somewhere else than the file. It is true when the file is about that run and has exactly these keys,
// there is no fault, and a deletion is proven. A run whose deletion is proven is trusted and has no
// records: look at Deleted. A file that names no sender in its header is not trusted, and neither is the log of a
// service. A file that says that its first records are gone is not trusted either: a caller who knows from somewhere else
// where the run begins puts that into [Export.Log] and verifies it.
func (x *Export) Trusted(policy SealPolicy, run string, keyIDs ...string) (Verdict, bool) {
	return x.trusted(Schema, policy, run, keyIDs)
}

// TrustedService is Trusted for a stream of a service. Look at Relayed as well: for those records the sender is no
// witness.
func (x *Export) TrustedService(policy SealPolicy, stream string, keyIDs ...string) (Verdict, bool) {
	return x.trusted(SchemaService, policy, stream, keyIDs)
}

func (x *Export) trusted(schema string, policy SealPolicy, run string, keyIDs []string) (Verdict, bool) {
	verdict := x.Verify(policy)
	return verdict, x.Schema == schema && verdict.Passed() && verdict.From == 1 && !verdict.Unproven() &&
		run != "" && x.RunID == run && x.DeviceID != "" && x.KeysAre(keyIDs...)
}

// Claims are what the header says beside the values that are checked. Nothing covers them. A nil one is
// not there.
type Claims struct {
	// Live: the run was live at the export.
	Live bool
	// VerifiedAt and Warning are texts of the file: show them with [Quote].
	VerifiedAt, Warning *string
	// Faults and Damaged are the lengths of the lists "faults" and "damaged_records".
	Faults, Damaged *int
}

func claimsIn(header Value) Claims {
	var c Claims
	c.Live, _ = header.Get("live").Bool()
	for name, at := range map[string]**string{"verified_at": &c.VerifiedAt, "warning": &c.Warning} {
		if text, ok := header.Get(name).Text(); ok {
			*at = &text
		}
	}
	for name, at := range map[string]**int{"faults": &c.Faults, "damaged_records": &c.Damaged} {
		if list := header.Get(name); list.kind == Array {
			*at = new(len(list.Items()))
		}
	}
	return c
}

// ExportContent is what goes into a file.
type ExportContent struct {
	RunID, DeviceID string
	// Records in the order of seq. They are gone over twice.
	Records iter.Seq[Stored]
	Keys    []PublicKey
	// Seals of the run and of the installation log. Of the last ones only the first that covers the
	// entries of the run is written.
	Seals   [][]byte
	Install []InstallEntry
	// Begin is where the records begin when the first ones of the run are gone, or nil. The header says it, also in
	// words.
	Begin *Beginning
	// Live: the run is live, so the records end where it is now.
	Live bool
	// VerifiedAt is the time of the check whose faults are Faults.
	VerifiedAt time.Time
	Faults     Faults
	// Force writes a live or a faulty run too, with a marker in the place of a record that no line can
	// carry. The faults go into the header, and a verifier finds them again.
	Force bool
}

// carried is true for bytes that one line can hold.
func carried(record []byte) bool { return len(record) > 0 && !bytes.Contains(record, []byte{lineFeed}) }

// Write writes the file. The bytes of records are never changed, also when they are damaged.
func (x ExportContent) Write(w io.Writer) error {
	if !x.Force && (x.Live || len(x.Faults) > 0) {
		return errors.New("record: a live run or one with faults is only exported by force")
	}
	header, err := x.header()
	if err != nil {
		return err
	}
	out := lineWriter{w: w}
	out.value(header)
	position := x.Begin.from() - 1
	for stored := range x.records() {
		position++
		if carried(stored.Bytes) {
			out.line(stored.Bytes)
		} else {
			out.value(ObjectValue(Field("schema", TextValue(SchemaMissing)), Field("seq", WholeValue(position))))
		}
	}
	for _, key := range x.Keys {
		out.value(ObjectValue(Field("schema", TextValue(schemaKey)), Field("alg", TextValue(key.alg)),
			Field("key_id", TextValue(key.id)), Field("public_key", base64Value(key.raw))))
	}
	first, last := x.covered()
	written := false
	for _, seal := range x.Seals {
		install, seq := claimOf(seal)
		if install && (written || seq == nil || *seq != last || last == 0) {
			continue
		}
		written = written || install
		out.value(ObjectValue(Field("schema", TextValue(PrefixSeal.schema())), Field("bytes", base64Value(seal))))
	}
	for _, entry := range x.Install {
		own := entry.RunID != nil && *entry.RunID == x.RunID
		if (last > 0 && entry.ID >= first && entry.ID <= last) || (last == 0 && own) {
			out.value(entryLine(entry))
		}
	}
	return out.err
}

func (x ExportContent) records() iter.Seq[Stored] {
	if x.Records == nil {
		return func(func(Stored) bool) {}
	}
	return x.Records
}

// header goes over the records once, to count them and to name the ones that a marker replaces.
func (x ExportContent) header() (Value, error) {
	count, chained := int64(0), false
	var damaged []Value
	for stored := range x.records() {
		count++
		chained = chained || stored.Bytes != nil
		if carried(stored.Bytes) {
			continue
		}
		if !x.Force {
			return Value{}, fmt.Errorf("record: record %d has no bytes or a line feed in them; only force writes a marker", count)
		}
		damaged = append(damaged, WholeValue(x.Begin.from()-1+count))
	}
	if count > 0 && !chained {
		return Value{}, errors.New("record: the run was made before the log was chained; there is nothing to export")
	}
	ids := make([]Value, len(x.Keys))
	for i, key := range x.Keys {
		ids[i] = TextValue(key.id)
	}
	members := []Member{
		Field("schema", TextValue(schemaExport)), Field("device_id", TextValue(x.DeviceID)),
		Field("run_id", TextValue(x.RunID)), Field("records", WholeValue(count)),
		Field("live", BoolValue(x.Live)), Field("key_ids", ArrayValue(ids...)),
		Field("verified_at", TextValue(x.VerifiedAt.UTC().Format(time.RFC3339))),
	}
	if len(damaged) > 0 {
		members = append(members, Field("damaged_records", ArrayValue(damaged...)))
	}
	var warnings []string
	if x.Live {
		warnings = append(warnings, "the run was live at export; the records end where it was then")
	}
	if from := x.Begin.from(); from > 1 {
		begins := []Member{Field("seq", WholeValue(from)), Field("prev_hash", TextValue(x.Begin.PrevHash.String()))}
		if beat := x.Begin.HeartbeatSeconds; beat > 0 {
			begins = append(begins, Field("heartbeat_seconds", WholeValue(beat)))
		}
		members = append(members, Field("begins", ObjectValue(begins...)))
		warnings = append(warnings, fmt.Sprintf("this is not the whole run: the records before record %d are gone", from))
	}
	if len(warnings) > 0 {
		members = append(members, Field("warning", TextValue(strings.Join(warnings, "; "))))
	}
	if len(x.Faults) > 0 {
		faults := make([]Value, len(x.Faults))
		for i, fault := range x.Faults {
			faults[i] = fault.value()
		}
		members = append(members, Field("faults", ArrayValue(faults...)))
	}
	return ObjectValue(members...), nil
}

// value has the kind, the detail and the place, as the header and the JSON form of a verdict show it.
func (f Fault) value() Value {
	members := []Member{Field("kind", TextValue(string(f.Kind))), Field("detail", TextValue(f.Detail))}
	if f.Seq != nil {
		members = append(members, Field("seq", WholeValue(*f.Seq)))
	}
	if f.Entry != nil {
		members = append(members, Field("install_id", WholeValue(*f.Entry)))
	}
	return ObjectValue(members...)
}

// covered gives the entries from the first one of the run to the first install seal that covers its
// last one. last is 0 without such a seal.
func (x ExportContent) covered() (first, last int64) {
	var own []int64
	for _, entry := range x.Install {
		if entry.RunID != nil && *entry.RunID == x.RunID {
			own = append(own, entry.ID)
		}
	}
	if len(own) == 0 {
		return 0, 0
	}
	first, need := slices.Min(own), slices.Max(own)
	for _, seal := range x.Seals {
		if install, seq := claimOf(seal); install && seq != nil && *seq >= need && (last == 0 || *seq < last) {
			last = *seq
		}
	}
	return first, last
}

func entryLine(entry InstallEntry) Value {
	members := []Member{
		Field("schema", TextValue(schemaInstall)), Field("id", WholeValue(entry.ID)),
		Field("kind", TextValue(entry.Kind)), Field("ts", WholeValue(entry.Ts)),
		Field("body", base64Value(entry.Body)), Field("hash", TextValue(entry.Hash)),
		Field("prev_hash", TextValue(entry.Prev)),
	}
	if entry.RunID != nil {
		members = append(members, Field("run_id", TextValue(*entry.RunID)))
	}
	return ObjectValue(members...)
}

func base64Value(data []byte) Value { return TextValue(base64.StdEncoding.EncodeToString(data)) }

// lineWriter keeps the first error.
type lineWriter struct {
	w   io.Writer
	err error
}

func (o *lineWriter) line(line []byte) {
	if o.err == nil {
		_, o.err = o.w.Write(append(slices.Clip(line), lineFeed))
	}
}

func (o *lineWriter) value(value Value) {
	line, err := value.Canonical()
	if o.err == nil {
		o.err = err
	}
	o.line(line)
}
