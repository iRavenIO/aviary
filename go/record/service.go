package record

import (
	"slices"
	"strings"
	"unicode/utf8"
)

// The values of the member trust of a [ServiceEvent].
const (
	// TrustService: the sender is the system that acted, and it wrote the record as it acted.
	TrustService = "service"
	// TrustRelayed: the sender fetched the event later from another system. The record is the word of that system, and the
	// chain proves only that nobody changed it after SeenTs.
	TrustRelayed = "relayed"
)

const (
	maxDotted     = 128
	maxTargetType = 64
)

// Target is what an act of a service was done to.
type Target struct {
	Type, ID string
}

// ServiceEvent is what goes into a record of a service about its own acts, and not about a run (section 4.6 of the
// contract). It has no markers and no heartbeats, so a log of them says nothing of the time between two records.
type ServiceEvent struct {
	DeviceID, EventID string
	// Stream has the form of a run id. A service with one stream uses the same one for ever.
	Stream string
	// Seq is the number of the record in its stream, from 1.
	Seq int64
	// Prev is the hash of the record before it. The first record has none.
	Prev Hash
	// Ts is when it happened and SeenTs when the sender learned it, in microseconds since 1970 in UTC.
	Ts, SeenTs int64
	// Action is a dotted name, for example user.sign-in.
	Action string
	// Outcome is ok, error, blocked or running.
	Outcome string
	// Trust is TrustService or TrustRelayed.
	Trust string
	// Source is the system that the event is from, and SourceID its id there. A relayed event has both.
	Source, SourceID string
	// Actor is who acted, or nil when nobody knows.
	Actor   *Actor
	Targets []Target
	// Attrs is an object of the service, or Absent. Nothing is moved out of a record, so it must fit.
	Attrs Value
}

// Make gives the record of the event, or an ErrRefused error.
func (e ServiceEvent) Make() (Made, error) {
	if err := e.check(); err != nil {
		return Made{}, err
	}
	members := []Member{
		Field("schema", TextValue(SchemaService)), Field("device_id", TextValue(e.DeviceID)),
		Field("run_id", TextValue(e.Stream)), Field("seq", WholeValue(e.Seq)),
		Field("event_id", TextValue(e.EventID)), Field("ts", WholeValue(e.Ts)),
		Field("seen_ts", WholeValue(e.SeenTs)), Field("action", TextValue(e.Action)),
		Field("outcome", TextValue(e.Outcome)), Field("trust", TextValue(e.Trust)),
		Field("source", TextValue(e.Source)),
	}
	if !e.Prev.IsZero() {
		members = append(members, Field("prev_hash", TextValue(e.Prev.String())))
	}
	if e.SourceID != "" {
		members = append(members, Field("source_id", TextValue(e.SourceID)))
	}
	if e.Actor != nil {
		members = append(members, Field("actor", e.Actor.value()))
	}
	if len(e.Targets) > 0 {
		targets := make([]Value, len(e.Targets))
		for i, t := range e.Targets {
			targets[i] = ObjectValue(Field("type", TextValue(t.Type)), Field("id", TextValue(t.ID)))
		}
		members = append(members, Field("targets", ArrayValue(targets...)))
	}
	if e.Attrs.kind != Absent {
		members = append(members, Field("attrs", e.Attrs))
	}
	out, err := ObjectValue(members...).Canonical()
	if err != nil {
		return Made{}, refuse("%w", err)
	}
	if len(out) > MaxRecord {
		return Made{}, refuse("it is longer than %d bytes", MaxRecord)
	}
	// The reader has the last word, so that no writer makes what a verifier calls a fault.
	record, err := Read(out)
	if err != nil {
		return Made{}, refuse("%w", err)
	}
	if name := record.wrongService(); name != "" {
		return Made{}, refuse("%s has not the form of the contract", name)
	}
	return Made{Bytes: out, Hash: HashOf(out)}, nil
}

// check holds what a reader does not ask.
func (e ServiceEvent) check() error {
	switch {
	case !uuid(e.DeviceID):
		return refuse("device_id is no lower-case UUID")
	case !uuid(e.EventID) || e.EventID[14] != '7':
		return refuse("event_id is no lower-case UUIDv7")
	case !IsRunID(e.Stream):
		return refuse("the stream is not run_ and a ULID")
	case e.Seq < 1:
		return refuse("seq is out of range: %d", e.Seq)
	case (e.Seq == 1) != e.Prev.IsZero():
		return refuse("the first record names no previous one, and every other record does")
	case e.Attrs.kind != Absent && e.Attrs.kind != Object:
		return refuse("attrs is not an object")
	case e.Actor != nil:
		return e.Actor.Check()
	}
	return nil
}

// wrongService names the first member of a service's record that has not the form of the contract, or "".
func (r Record) wrongService() string {
	text := func(name string, fits func(string) bool) bool {
		value, ok := r.Get(name).Text()
		return ok && fits(value)
	}
	one := func(values ...string) func(string) bool {
		return func(value string) bool { return slices.Contains(values, value) }
	}
	relayed := r.Get("trust").is(TrustRelayed)
	switch {
	case !text("trust", one(TrustService, TrustRelayed)):
		return "trust"
	case !text("outcome", one(outcomes...)):
		return "outcome"
	case !text("action", func(value string) bool { return dotted(value, maxDotted) }):
		return "action"
	case !text("source", func(value string) bool { return plainText(value, maxDotted) }):
		return "source"
	case (relayed || r.Get("source_id").kind != Absent) &&
		!text("source_id", func(value string) bool { return plainText(value, maxActorID) }):
		return "source_id"
	}
	if _, ok := r.Get("seen_ts").Whole(); !ok {
		return "seen_ts"
	}
	if kind := r.Get("attrs").kind; kind != Absent && kind != Object {
		return "attrs"
	}
	if targets := r.Get("targets"); targets.kind != Absent && !targetsFit(targets) {
		return "targets"
	}
	return ""
}

func targetsFit(targets Value) bool {
	for _, target := range targets.Items() {
		kind, hasKind := target.Get("type").Text()
		id, hasID := target.Get("id").Text()
		if !hasKind || !hasID || !dotted(kind, maxTargetType) || !plainText(id, maxActorID) {
			return false
		}
	}
	return targets.kind == Array
}

// dotted is true for parts of lower-case letters, digits, "-" and "_", with one dot between two of them.
func dotted(text string, most int) bool {
	if len(text) > most {
		return false
	}
	for part := range strings.SplitSeq(text, ".") {
		if part == "" || strings.ContainsFunc(part, func(c rune) bool {
			return (c < 'a' || c > 'z') && (c < '0' || c > '9') && c != '-' && c != '_'
		}) {
			return false
		}
	}
	return true
}

// plainText is true for 1 to most bytes of UTF-8 without a control character of ASCII.
func plainText(text string, most int) bool {
	return text != "" && len(text) <= most && utf8.ValidString(text) &&
		!strings.ContainsFunc(text, func(c rune) bool { return c < 0x20 || c == 0x7F })
}
