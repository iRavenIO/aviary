package record

import (
	"bytes"
	"errors"
)

// The schemas of a record, and of the line an export has in the place of a lost one.
const (
	Schema = "aviary-event/v1"
	// SchemaService is the schema of a service's record of its own acts: see [ServiceEvent].
	SchemaService = "odin-event/v1"
	SchemaMissing = "aviary-missing/v1"
)

// Record is a record that was read. Nothing but its JSON was judged: Chain finds a member that is
// missing or of the wrong type.
type Record struct{ members Value }

var (
	errRecordSize = errors.New("the record is longer than 32768 bytes")
	errRecordLine = errors.New("the record holds a line feed")
	errRecordKind = errors.New("the record is not a JSON object")
	errNoBytes    = errors.New("the record has no bytes")
)

// Read reads the stored bytes of one record. It refuses more than MaxRecord bytes, a line feed
// (section 10 of the contract) and everything that is not one strict JSON object. It does not ask
// for the canonical form: the hash is over the stored bytes, whatever their form.
func Read(stored []byte) (Record, error) {
	if len(stored) > MaxRecord {
		return Record{}, errRecordSize
	}
	if bytes.IndexByte(stored, '\n') >= 0 {
		return Record{}, errRecordLine
	}
	members, err := Parse(stored, MaxRecord)
	if err != nil {
		return Record{}, err
	}
	if members.kind != Object {
		return Record{}, errRecordKind
	}
	return Record{members: members}, nil
}

// Get gives a member of the record, or an Absent value. A member of the wrong type is as good as
// not there: ask the value for the type you need.
func (r Record) Get(name string) Value { return r.members.Get(name) }

// Attr gives a member of attrs, or an Absent value, also when attrs moved to a blob.
func (r Record) Attr(name string) Value { return r.members.Get("attrs").Get(name) }

// Members gives the whole record as an object.
func (r Record) Members() Value { return r.members }

// is compares a text by its bytes.
func (v Value) is(text string) bool { return v.kind == Text && v.text == text }

func (r Record) fromHost() bool { return r.Get("trust").is(trustHost) }

// marker gives the text of a marker, or "". A marker is a lifecycle record of the host itself, with
// the origin host.vm (section 6.2 of the contract).
func (r Record) marker() string {
	if !r.fromHost() || !r.Get("kind").is(kindLifecycle) || !r.Get("origin").is(originHostVM) {
		return ""
	}
	text, _ := r.Attr("marker").Text()
	return text
}
