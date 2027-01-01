package record

import (
	"errors"
	"fmt"
	"slices"
	"strings"
	"unicode/utf8"
)

// ErrRefused is the error for an event that must not be written. The caller treats it as a lost
// record and writes a Loss, or refuses the act that the event stands for.
var ErrRefused = errors.New("the event cannot be recorded")

func refuse(format string, args ...any) error {
	return fmt.Errorf("%w: "+format, append([]any{ErrRefused}, args...)...)
}

const (
	kindLifecycle  = "lifecycle"
	kindLoss       = "loss"
	kindProcess    = "process"
	kindSystem     = "system"
	originHostVM   = "host.vm"
	originRuntime  = "runtime"
	trustHost      = "host"
	trustAgent     = "agent"
	outcomeError   = "error"
	maxSummary     = 200
	cutSummary     = 64
	cutToolUseID   = 128
	digitsOfSHA256 = 64
	digitsOfSHA384 = 96
)

// The closed lists of section 4 of the contract. A writer uses only these; a reader takes any.
var (
	kinds = strings.Fields("system user context assistant tool process file net dns blocked " +
		"checkpoint apply gap alert lifecycle advisor browser loss")
	origins = strings.Fields("host.gateway host.share host.vm host.monitor guest.sensor " +
		"guest.terminal agent.hook agent.otel runtime")
	trusts     = strings.Fields("host guest guest-root agent")
	outcomes   = strings.Fields("ok error blocked running")
	blobFaults = strings.Fields("no-store missing unreadable digest-mismatch no-digest")
)

// Event is what goes into a record.
type Event struct {
	DeviceID, RunID, EventID string
	// Seq is the number of the record in its run, from 1.
	Seq int64
	// Prev is the hash of the record before it. The first record has none.
	Prev Hash
	// Ts and EndTs are microseconds since 1970 in UTC.
	Ts                           int64
	EndTs                        *int64
	Kind, Origin, Trust, Outcome string
	// Summary has at most 200 characters (code points).
	Summary   string
	ParentSeq *int64
	ToolUseID *string
	// Actor is only for an event that the host observed.
	Actor *Actor
	// Attrs is an object, or Absent. A member that is null is left out. Give what the program sent,
	// also when it breaks the strict rules: Make then moves it to a blob.
	Attrs Value
	// Blobs names the bodies of the event. Nil: the event has no member for them.
	Blobs []Blob
}

// Blob is one entry of the member blobs.
type Blob struct {
	// Part is the name of the entry, for example requestBody.
	Part string
	// Name is the SHA-256 of the content in 64 lower-case hex digits. Another text is kept and
	// marked as no digest.
	Name string
	// SHA384 is the second digest in hex, or empty when it is not known. Fault then says why:
	// no-store, missing, unreadable, digest-mismatch, or no-digest (also when it is empty).
	SHA384, Fault string
}

// Made is a finished record.
type Made struct {
	// Bytes are the record. They are stored and hashed as they are.
	Bytes []byte
	Hash  Hash
	// Moved are the parts that went out of the record into blobs. The caller keeps every one before
	// the record is committed; when it cannot, the write of the event fails.
	Moved []Moved
}

// Moved is the content of a blob that a record names in the member Member: attrs_blob or blobs_blob.
type Moved struct {
	Member string
	Digest
	Content []byte
}

// Make gives the record of the event, or an ErrRefused error. store says whether a blob store is
// open. An event is not refused for its size: its parts move to blobs or are cut, in the order of
// section 4.2 of the contract, and the record says so.
func (e Event) Make(store bool) (Made, error) {
	if err := e.check(); err != nil {
		return Made{}, err
	}
	d := draft{event: e, store: store}
	if err := d.placeAttrs(); err != nil {
		return Made{}, err
	}
	if err := d.placeBlobs(); err != nil {
		return Made{}, err
	}
	for {
		out, err := d.bytes()
		if err != nil {
			return Made{}, err
		}
		if len(out) <= MaxRecord {
			if err := d.checkMoved(); err != nil {
				return Made{}, err
			}
			return Made{Bytes: out, Hash: HashOf(out), Moved: d.moved}, nil
		}
		if !d.smaller() {
			return Made{}, refuse("it is still longer than %d bytes with every part moved or cut",
				MaxRecord)
		}
	}
}

// check looks at everything but attrs and blobs.
func (e Event) check() error {
	for _, list := range []struct {
		name, value string
		values      []string
	}{
		{"kind", e.Kind, kinds}, {"origin", e.Origin, origins},
		{"trust", e.Trust, trusts}, {"outcome", e.Outcome, outcomes},
	} {
		if !slices.Contains(list.values, list.value) {
			return refuse("no such %s: %q", list.name, list.value)
		}
	}
	for _, number := range []struct {
		name  string
		value *int64
		least int64
	}{
		{"seq", &e.Seq, 1}, {"parent_seq", e.ParentSeq, 1},
		{"ts", &e.Ts, -maxWhole}, {"end_ts", e.EndTs, -maxWhole},
	} {
		if v := number.value; v != nil && (*v < number.least || *v > maxWhole) {
			return refuse("%s is out of range: %d", number.name, *v)
		}
	}
	switch {
	case !uuid(e.DeviceID):
		return refuse("device_id is no lower-case UUID")
	case !uuid(e.EventID) || e.EventID[14] != '7':
		return refuse("event_id is no lower-case UUIDv7")
	case !IsRunID(e.RunID):
		return refuse("run_id is not run_ and a ULID")
	case (e.Seq == 1) != e.Prev.IsZero():
		return refuse("the first record names no previous one, and every other record does")
	case !utf8.ValidString(e.Summary) || utf8.RuneCountInString(e.Summary) > maxSummary:
		return refuse("summary is not UTF-8 of at most %d characters", maxSummary)
	case e.ToolUseID != nil && !utf8.ValidString(*e.ToolUseID):
		return refuse("tool_use_id is not UTF-8")
	case e.Attrs.kind != Absent && e.Attrs.kind != Null && e.Attrs.kind != Object:
		return refuse("attrs is not an object")
	case e.Origin == originRuntime && e.Trust != trustAgent:
		return refuse("what a runtime says of itself has the trust agent")
	}
	if e.Actor != nil {
		if e.Trust != trustHost {
			return refuse("only an event that the host observed has an actor")
		}
		if err := e.Actor.Check(); err != nil {
			return err
		}
	}
	return e.checkForm()
}

func uuid(text string) bool {
	if len(text) != 36 || text[8] != '-' || text[13] != '-' || text[18] != '-' || text[23] != '-' {
		return false
	}
	digits := text[:8] + text[9:13] + text[14:18] + text[19:23] + text[24:]
	return hexDigits(digits, 32)
}

// IsRunID is true for "run_" and a ULID in capitals. A ULID has 128 bits in 26 letters of five, so its
// first one is at most 7.
func IsRunID(text string) bool {
	id, named := strings.CutPrefix(text, "run_")
	return named && len(id) == 26 && id[0] <= '7' && !strings.ContainsFunc(id, func(c rune) bool {
		return (c < '0' || c > '9') && (c < 'A' || c > 'Z' || strings.ContainsRune("ILOU", c))
	})
}

// draft is a record on its way: which parts stand in it, which moved and which were cut.
type draft struct {
	event Event
	store bool
	// attrs and blobs are the text that stands in the record, or nil.
	attrs, blobs          []byte
	attrsRaw              bool
	attrsOmitted          bool
	summaryCut, toolIDCut bool
	cut                   bool
	moved                 []Moved
}

// placeAttrs puts the attributes into the record, or into a blob when they break the strict rules.
func (d *draft) placeAttrs() error {
	attrs := d.event.Attrs
	if attrs.kind != Object {
		return nil
	}
	strict := writer{names: asciiNames, leaveOutNull: true}
	var err error
	if d.attrs, err = strict.write(attrs, 1); err == nil {
		return nil
	}
	// More than 64 levels of their own, or a text that is not UTF-8: no reader would take it back.
	raw, err := attrs.Plain()
	if err != nil {
		return refuse("attrs: %w", err)
	}
	d.attrs, d.attrsRaw = nil, d.store
	d.move("attrs_blob", raw)
	return nil
}

// move puts a part into a blob. Without a store the attributes are lost, and the record says so.
func (d *draft) move(member string, content []byte) {
	if !d.store {
		d.attrsOmitted = true
		return
	}
	d.moved = append(d.moved, Moved{Member: member, Digest: DigestOf(content), Content: content})
}

// placeBlobs puts the names of the bodies into the record, or into a blob when a part has a name
// that is not ASCII.
func (d *draft) placeBlobs() error {
	if d.event.Blobs == nil {
		return nil
	}
	entries := make([]Member, 0, len(d.event.Blobs))
	names := make([]Member, 0, len(d.event.Blobs))
	for _, blob := range d.event.Blobs {
		entry, err := blob.value()
		if err != nil {
			return err
		}
		entries = append(entries, Field(blob.Part, entry))
		names = append(names, Field(blob.Part, TextValue(blob.Name)))
	}
	all := ObjectValue(entries...)
	if nameTwice(all.inner.members) {
		return refuse("two blobs have one name")
	}
	out, err := all.Canonical()
	if err == nil {
		d.blobs = out
		return nil
	}
	raw, err := ObjectValue(names...).Plain()
	if err != nil {
		return refuse("blobs: %w", err)
	}
	if !d.store {
		return refuse("a name in blobs is not ASCII and no blob store is open")
	}
	d.move("blobs_blob", raw)
	return nil
}

func (b Blob) value() (Value, error) {
	if !hexDigits(b.Name, digitsOfSHA256) {
		return ObjectValue(
			Field("name", TextValue(b.Name)), Field("fault", TextValue("not-a-digest"))), nil
	}
	if b.SHA384 != "" {
		if !hexDigits(b.SHA384, digitsOfSHA384) || b.Fault != "" {
			return Value{}, refuse("the SHA-384 of a blob is no digest, or it has a fault as well")
		}
		return Digest{SHA256: b.Name, SHA384: b.SHA384}.value(), nil
	}
	fault := b.Fault
	if fault == "" {
		fault = "no-digest"
	}
	if !slices.Contains(blobFaults, fault) {
		return Value{}, refuse("no such fault of a blob: %q", fault)
	}
	return ObjectValue(Field("sha256", TextValue(b.Name)), Field("fault", TextValue(fault))), nil
}

// smaller takes the next part out of a record that is too large. False: nothing is left.
func (d *draft) smaller() bool {
	toolID := d.event.ToolUseID
	switch {
	case d.attrs != nil:
		content := d.attrs
		d.attrs = nil
		d.move("attrs_blob", content)
	case d.blobs != nil && d.store:
		content := d.blobs
		d.blobs = nil
		d.move("blobs_blob", content)
	default:
		// Both texts are cut in one step, each only when it is longer than its cut.
		if utf8.RuneCountInString(d.event.Summary) > cutSummary {
			d.event.Summary = firstRunes(d.event.Summary, cutSummary)
			d.summaryCut = true
		}
		if toolID != nil && utf8.RuneCountInString(*toolID) > cutToolUseID {
			cut := firstRunes(*toolID, cutToolUseID)
			d.event.ToolUseID = &cut
			d.toolIDCut = true
		}
		if d.cut {
			return false
		}
		d.cut = true
		return d.summaryCut || d.toolIDCut
	}
	return true
}

// firstRunes cuts between two code points, never inside one.
func firstRunes(text string, count int) string {
	for at := range text {
		if count == 0 {
			return text[:at]
		}
		count--
	}
	return text
}

// checkMoved refuses a record whose meaning went away with its attributes. A verifier reads markers
// and losses only from the record itself, and an exec without its arguments would hide what ran.
func (d *draft) checkMoved() error {
	if d.attrs != nil || d.event.Attrs.kind != Object {
		return nil
	}
	attrs := d.event.Attrs
	unavailable, _ := attrs.Get("sealUnavailable").Bool()
	switch {
	case d.event.Kind == kindLifecycle, d.event.Kind == kindLoss,
		d.event.Kind == kindSystem && unavailable:
		return refuse("the attributes of a %s record must stay in it", d.event.Kind)
	case d.attrsOmitted && d.event.Kind == kindProcess && attrs.Get("step").is("opened"):
		return refuse("what was opened cannot be stored")
	}
	return nil
}

func (d *draft) bytes() ([]byte, error) {
	e := d.event
	members := []Member{
		Field("schema", TextValue(Schema)), Field("device_id", TextValue(e.DeviceID)),
		Field("run_id", TextValue(e.RunID)), Field("seq", WholeValue(e.Seq)),
		Field("event_id", TextValue(e.EventID)), Field("ts", WholeValue(e.Ts)),
		Field("kind", TextValue(e.Kind)), Field("origin", TextValue(e.Origin)),
		Field("trust", TextValue(e.Trust)), Field("outcome", TextValue(e.Outcome)),
		Field("summary", TextValue(e.Summary)),
	}
	if !e.Prev.IsZero() {
		members = append(members, Field("prev_hash", TextValue(e.Prev.String())))
	}
	if e.EndTs != nil {
		members = append(members, Field("end_ts", WholeValue(*e.EndTs)))
	}
	if e.ParentSeq != nil {
		members = append(members, Field("parent_seq", WholeValue(*e.ParentSeq)))
	}
	if e.ToolUseID != nil {
		members = append(members, Field("tool_use_id", TextValue(*e.ToolUseID)))
	}
	if e.Actor != nil {
		members = append(members, Field("actor", e.Actor.value()))
	}
	for _, moved := range d.moved {
		members = append(members, Field(moved.Member, moved.value()))
	}
	for _, flag := range []struct {
		name string
		set  bool
	}{
		{"attrs_omitted", d.attrsOmitted}, {"summary_cut", d.summaryCut},
		{"tool_use_id_cut", d.toolIDCut},
	} {
		if flag.set {
			members = append(members, Field(flag.name, BoolValue(true)))
		}
	}
	if d.attrsRaw {
		members = append(members, Field("attrs_form", TextValue("raw")))
	}
	if d.attrs != nil {
		members = append(members, Field("attrs", Value{kind: written, text: string(d.attrs)}))
	}
	if d.blobs != nil {
		members = append(members, Field("blobs", Value{kind: written, text: string(d.blobs)}))
	}
	out, err := ObjectValue(members...).Canonical()
	if err != nil {
		return nil, refuse("%w", err)
	}
	return out, nil
}
