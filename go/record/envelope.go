package record

import "errors"

// StreamInstall is the name of the stream of an installation log.
const StreamInstall = "install"

// Envelope is what a keeper of logs needs to know of a record of any schema. It is a view of the
// hashed bytes: nothing is put around a record, and nothing new is hashed.
type Envelope struct {
	Schema string
	// Sender is the device, or "" for an installation entry that no seal reaches yet.
	Sender string
	Stream string
	// Sequence begins with 1.
	Sequence int64
	// Prev is the hash of the one before, as text, or "" for sequence 1.
	Prev string
}

var (
	// ErrUnknownSchema says that the schema is not in the list of this version.
	ErrUnknownSchema = errors.New("record: the schema is not known to this version")
	// ErrNoSender says that nothing proves yet whose installation entry this is. A keeper keeps it
	// apart and never files it under a sender that was only claimed.
	ErrNoSender = errors.New("record: no seal reaches the entry, so its sender is not known")
	errEnvelope = errors.New("record: the envelope is not what the body says")
)

// Check compares what was sent beside a body with what the body says, and gives the hash of the body.
// The schemas are a closed list. seal is only for an entry of the installation log: a seal that
// [OpenSeal] has checked and that names this entry, or nil. An entry below the sealed one is reached
// through its links: check them from the seal down, each with [Envelope.CheckBelow].
func (e Envelope) Check(body []byte, seal *Seal) (Hash, error) {
	switch e.Schema {
	case Schema, SchemaService:
		return e.checkRecord(body)
	case schemaInstall:
		hash, prev, err := e.checkEntry(body)
		switch {
		case err != nil:
			return Hash{}, err
		case seal == nil && e.Sender == "":
			return hash, ErrNoSender
		case seal == nil:
			return Hash{}, errEnvelope
		case seal.Scope != ScopeInstall || seal.DeviceID != e.Sender || seal.Seq != e.Sequence ||
			seal.Head != hash || prev != e.Prev:
			return Hash{}, errEnvelope
		}
		return hash, nil
	}
	return Hash{}, ErrUnknownSchema
}

// CheckBelow checks the entry of the installation log before e. e must be right already: its Prev is
// what proves the entry before it, and its Sender is the sender of both.
func (e Envelope) CheckBelow(body []byte) (Envelope, Hash, error) {
	below := Envelope{Schema: e.Schema, Sender: e.Sender, Stream: e.Stream, Sequence: e.Sequence - 1}
	if e.Schema != schemaInstall || HashOf(body).String() != e.Prev {
		return Envelope{}, Hash{}, errEnvelope
	}
	read := readInstallBody(body)
	if read.prev != nil {
		below.Prev = *read.prev
	}
	if below.Prev == noEntry {
		below.Prev = ""
	}
	hash, _, err := below.checkEntry(body)
	return below, hash, err
}

func (e Envelope) checkRecord(body []byte) (Hash, error) {
	record, err := Read(body)
	if err != nil {
		return Hash{}, err
	}
	var has [4]bool
	var in Envelope
	in.Schema, has[0] = record.Get("schema").Text()
	in.Sender, has[1] = record.Get("device_id").Text()
	in.Stream, has[2] = record.Get("run_id").Text()
	in.Sequence, has[3] = record.Get("seq").Whole()
	prev, linked := optionalText(record.Get("prev_hash"))
	if prev != nil {
		in.Prev = *prev
	}
	if has != [4]bool{true, true, true, true} || !linked || !IsRunID(in.Stream) || !uuid(in.Sender) ||
		!linkFits(in.Sequence, prev) || in != e {
		return Hash{}, errEnvelope
	}
	return HashOf(body), nil
}

// linkFits is true for a whole number from 1 with a hash before it, except for the first.
func linkFits(sequence int64, prev *string) bool {
	if sequence <= 1 {
		return sequence == 1 && prev == nil
	}
	if prev == nil {
		return false
	}
	_, ok := ParseHash(*prev)
	return ok
}

// checkEntry holds an entry against everything but its sender.
func (e Envelope) checkEntry(body []byte) (hash Hash, prev string, err error) {
	read := readInstallBody(body)
	// The first body may name the hash of nothing.
	if read.prev != nil && e.Sequence == 1 && *read.prev == noEntry {
		read.prev = nil
	}
	if read.prev != nil {
		prev = *read.prev
	}
	if !read.read || e.Stream != StreamInstall || !linkFits(e.Sequence, read.prev) || prev != e.Prev {
		return Hash{}, "", errEnvelope
	}
	return HashOf(body), prev, nil
}
