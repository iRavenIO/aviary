package record

import (
	"cmp"
	"maps"
	"slices"
	"strconv"
)

// heartbeatLimit is the least time, in microseconds, that may pass between two markers.
const heartbeatLimit = 150_000_000

// Beginning says where the records of a run begin whose first ones are gone, because the time to keep them was over. It
// has to come from somewhere that the caller trusts: what somebody took away at the front shows nowhere else.
type Beginning struct {
	// Seq is the one of the first record that is given. Up to 1 the run is whole.
	Seq int64
	// PrevHash is the hash of the record before it, which the first record must name.
	PrevHash Hash
	// HeartbeatSeconds is the interval that the start marker named, or 0 when nobody knows it: then the least one counts.
	HeartbeatSeconds int64
}

// from is the seq of the first record that must be there.
func (b *Beginning) from() int64 {
	if b == nil {
		return 1
	}
	return max(1, b.Seq)
}

// Options says what the records are held against.
type Options struct {
	// RunID is the run that every record must name.
	RunID string
	// Schema is the one that every record must have: Schema when it is empty, or SchemaService.
	Schema string
	// DeviceID is the sender that every record must name. Empty: the first one that a record names.
	DeviceID string
	// Database says that the records come from a database that keeps a hash beside each record. A
	// hash that is absent or wrong is then a fault. An export file has no such hash.
	Database bool
	// LiveAt is the time of the check, in microseconds, for a run that is live now. 0: the run has
	// ended. A file is always checked as an ended run, whatever its header says.
	LiveAt int64
	// Heads are the places in the run whose hash the Result gives, because a seal or an entry of the
	// installation log names them.
	Heads []int64
	// Begin is for a run whose first records are gone, and nil for a whole one.
	Begin *Beginning
}

// Stored is one record as it is stored.
type Stored struct {
	// Bytes of the record. Nil in a database: there are none.
	Bytes []byte
	// Hash is the stored hash in a database, or empty when there is none.
	Hash string
	// Link is the hash of the record before in a database that stores it in a column, or empty. It
	// only tells a run from before the chain from one whose bytes were taken away.
	Link string
	// Compare is for a database that keeps parts of the record in columns as well. It is called with
	// a record in which nothing else is wrong, and names the first column that differs, or "".
	Compare func(Record) string
}

// Result is what the records alone say. It is no verdict: the seals and the installation log are
// not in it.
type Result struct {
	// Faults of step 3 of section 11 of the contract: the records one by one.
	Faults Faults
	// Markers has the faults of step 8. They come after the steps of the seals and the heads.
	Markers Faults
	// Relayed is how many records of a service are the word of another system.
	Relayed int
	// Records is how many there were.
	Records int
	// Losses counts the loss records for each what. The name "" has those that do not say it.
	Losses map[string]int
	// FailClosedOff: the log says that the run could lose records unseen.
	FailClosedOff bool
	// ClosedByCore: an end marker says that the core wrote it on the word of the place, and no keeper.
	ClosedByCore bool
	// Legacy: the run was made before the chain existed. It has no bytes, no hash and no link, and
	// nothing in it was checked.
	Legacy bool
	// Sender is the device that the records were held against, or "" when none is known.
	Sender string
	// known: there is a sender, which can be an empty text that a record names.
	known bool
	// First and Last are the seq of the first and the last record.
	First, Last int64
	// Heads has the hash of the record at each place that Options.Heads names and that is there. It
	// is none for a record without bytes and for one whose stored hash is wrong.
	Heads map[int64]Hash
}

// Chain checks the records of one run. It keeps no record, so a long run costs no memory.
type Chain struct {
	options Options
	result  Result
	// chained: a record had bytes, a hash or a link, so the run is not legacy.
	chained bool
	// previous is the text that the next record must name, or "" when nothing can be right.
	previous string
	highest  int64
	wanted   map[int64]bool
	markers  markers
}

// NewChain begins the check of a run.
func NewChain(options Options) *Chain {
	options.Schema = cmp.Or(options.Schema, Schema)
	c := &Chain{
		options: options,
		result: Result{Losses: map[string]int{}, Heads: map[int64]Hash{}, Sender: options.DeviceID,
			known: options.DeviceID != ""},
		wanted:  make(map[int64]bool, len(options.Heads)),
		markers: markers{limit: heartbeatLimit},
	}
	for _, seq := range options.Heads {
		c.wanted[seq] = true
	}
	if from := options.Begin.from(); from > 1 {
		// Only a run with a chain can name the hash before its first record, so this one is never legacy.
		c.highest, c.markers.cut, c.chained = from-1, true, true
		if !options.Begin.PrevHash.IsZero() {
			c.previous = options.Begin.PrevHash.String()
		}
		c.markers.interval(options.Begin.HeartbeatSeconds)
	}
	return c
}

// place notes where the record stands. The first one at a place is the one that a head names.
func (c *Chain) place(seq int64, hash Hash) {
	if c.result.Records == 1 {
		c.result.First = seq
	}
	c.result.Last = seq
	c.highest = max(c.highest, seq)
	if _, taken := c.result.Heads[seq]; !taken && c.wanted[seq] {
		c.result.Heads[seq] = hash
	}
}

// Add checks the next record, in the order of the source. It gives back what it read, for a caller
// that shows the record; the error says why a record cannot be read. The fault is in the Result
// either way. The bytes are not kept.
func (c *Chain) Add(stored Stored) (Record, error) {
	c.result.Records++
	position := c.options.Begin.from() + int64(c.result.Records) - 1
	if c.options.Database && stored.Bytes == nil {
		c.chained = c.chained || stored.Hash != "" || stored.Link != ""
		c.fault(FaultHash, position, "the record has no canonical bytes")
		c.previous = stored.Hash
		c.place(position, Hash{})
		return Record{}, errNoBytes
	}
	c.chained = true
	hash := HashOf(stored.Bytes)
	record, err := Read(stored.Bytes)

	seq, named := record.Get("seq").Whole()
	if !named || seq < 1 {
		seq = position
	}
	// The next record is held against the stored hash: a changed record is one fault, and the
	// record after it is not named for it.
	next := hash.String()
	if c.options.Database && stored.Hash != next {
		c.fault(FaultHash, seq, "the bytes do not give the stored hash")
		hash, next = Hash{}, stored.Hash
	}
	if seq != c.highest+1 {
		detail := "seq has a gap"
		if seq <= c.highest {
			detail = "seq repeats"
		}
		c.fault(FaultSeq, seq, detail)
	}
	c.place(seq, hash)

	link, linked := record.Get("prev_hash").Text()
	switch {
	case position == 1 && linked:
		c.fault(FaultLink, seq, "the first record names a previous one")
	case position > 1 && (!linked || c.previous == "" || link != c.previous):
		c.fault(FaultLink, seq, "prev_hash is not the previous record's hash")
	}
	c.previous = next

	if schema, ok := record.Get("schema").Text(); ok && schema != c.options.Schema && schema != SchemaMissing {
		c.sender(record)
		detail := "this version does not know the record's schema"
		if schema == Schema || schema == SchemaService {
			detail = "the record's schema is not the one of this log"
		}
		c.fault(FaultSchema, seq, detail)
		return record, err
	}
	if wrong := c.wrong(record, err, stored.Compare); wrong != "" {
		c.fault(FaultColumns, seq, wrong)
	}
	switch {
	case err != nil:
	case c.options.Schema == SchemaService:
		if record.Get("trust").is(TrustRelayed) {
			c.result.Relayed++
		}
	default:
		c.markers.add(record, seq, &c.result)
	}
	return record, err
}

func (c *Chain) fault(kind FaultKind, seq int64, detail string) {
	c.result.Faults.Add(kind, AtSeq(seq), detail)
}

// sender takes the first device that a record names when the options name none.
func (c *Chain) sender(record Record) {
	if device, ok := record.Get("device_id").Text(); ok && !c.result.known {
		c.result.Sender, c.result.known = device, true
	}
}

// wrong names the first thing that is wrong with a record, or "".
func (c *Chain) wrong(record Record, unread error, compare func(Record) string) string {
	if unread != nil {
		return "the record is not readable"
	}
	c.sender(record)
	switch {
	case !record.Get("schema").is(c.options.Schema):
		return "schema"
	case !record.Get("run_id").is(c.options.RunID):
		return "run_id"
	case record.Get("device_id").kind != Text:
		return "device_id"
	case !record.Get("device_id").is(c.result.Sender):
		return "device_id is not the sender's"
	}
	if seq, ok := record.Get("seq").Whole(); !ok || seq < 1 {
		return "seq"
	}
	if _, ok := record.Get("ts").Whole(); !ok {
		return "ts"
	}
	names := []string{"event_id", "kind", "origin", "trust", "outcome", "summary"}
	if c.options.Schema == SchemaService {
		names = names[:1]
	}
	for _, name := range names {
		if record.Get(name).kind != Text {
			return name
		}
	}
	if link := record.Get("prev_hash"); link.kind != Absent && link.kind != Text {
		return "prev_hash"
	}
	special := record.wrongEvent
	if c.options.Schema == SchemaService {
		special = record.wrongService
	}
	if name := special(); name != "" {
		return name
	}
	if compare != nil {
		return compare(record)
	}
	return ""
}

// wrongEvent names what a loss or a marker of a run has wrong, or "".
func (r Record) wrongEvent() string {
	if r.Get("kind").is(kindLoss) && !r.fromHost() {
		return "trust of a loss"
	}
	if marker := r.Attr("marker"); marker.kind == Text && r.fromHost() &&
		r.Get("kind").is(kindLifecycle) && !r.Get("origin").is(originHostVM) {
		return "origin of a marker"
	}
	if r.marker() == "start" {
		if beat := r.Attr("heartbeatSeconds"); beat.kind != Absent && !validHeartbeat(beat) {
			return "heartbeatSeconds"
		}
	}
	return ""
}

// Result gives what was found so far. More records may be added after it. A run with no record gives
// no fault here: only the installation log can say whether that is right.
func (c *Chain) Result() Result {
	out := c.result
	out.Faults, out.Heads = slices.Clone(out.Faults), maps.Clone(out.Heads)
	out.Losses = maps.Clone(out.Losses)
	if out.Records == 0 {
		return out
	}
	if !c.chained {
		out.Legacy, out.Faults = true, nil
		return out
	}
	if c.options.Schema == SchemaService {
		return out
	}
	out.ClosedByCore = c.markers.byCore
	out.Markers = c.markers.end(out.First, out.Last, c.options.LiveAt)
	return out
}

// gapDetail names a limit in microseconds, which is a whole number of half seconds.
func gapDetail(limit int64) string {
	return "more than " + strconv.FormatFloat(float64(limit)/1e6, 'f', -1, 64) + " s since the last marker"
}

// The attribute of an end marker that the core wrote on the word of the place.
const (
	closedBy = "closedBy"
	byCore   = "core"
)

// markers is step 8: it reads the records of the host as they pass.
type markers struct {
	byCore                  bool
	faults                  Faults
	started, ended, running bool
	// limit in microseconds, from the interval of the last start marker.
	limit int64
	// cut: the first records are gone, and the start marker with them.
	cut bool
	// last is the marker from which the time counts, or nil: before the first one, after an end
	// marker, and while the Mac sleeps.
	last *mark
}

type mark struct{ seq, ts int64 }

func (m *markers) interval(seconds int64) {
	if seconds >= minHeartbeat && seconds <= maxHeartbeat {
		m.limit = max(heartbeatLimit, seconds*2_500_000)
	}
}

func (m *markers) add(record Record, seq int64, result *Result) {
	if ts, ok := record.Get("ts").Whole(); ok && m.cut && result.Records == 1 {
		m.last = &mark{seq: seq, ts: ts} // of a run that was cut the time counts from the first record
	}
	if !record.fromHost() {
		return
	}
	kind := record.Get("kind")
	if kind.is(kindLoss) {
		what, _ := record.Attr("what").Text()
		result.Losses[what]++
	}
	if missing, _ := record.Attr("sealUnavailable").Bool(); missing && kind.is(kindSystem) {
		m.faults.Add(FaultSealUnavailable, AtSeq(seq), "a seal could not be made")
	}
	if !kind.is(kindLifecycle) {
		return
	}
	if closed, ok := record.Attr("failClosed").Bool(); ok && !closed {
		result.FailClosedOff = true
	}
	if state := record.Attr("state"); state.is("running") || state.is("paused") {
		m.running = true
	}
	ts, ok := record.Get("ts").Whole()
	marker := record.marker()
	if !ok || !slices.Contains([]string{"start", "heartbeat", "sleep", "wake", "end"}, marker) {
		return
	}
	if m.last != nil && ts-m.last.ts > m.limit {
		m.faults.Add(FaultHeartbeatGap, AtSeq(seq), gapDetail(m.limit))
	}
	m.last = &mark{seq: seq, ts: ts}
	switch marker {
	case "start":
		m.started, m.running = true, true
		m.limit = heartbeatLimit
		if beat := record.Attr("heartbeatSeconds"); validHeartbeat(beat) {
			seconds, _ := beat.Whole()
			m.interval(seconds)
		}
	case "heartbeat":
		m.running = true
	case "sleep":
		m.last = nil
	case "end":
		m.ended, m.last = true, nil
		by := record.Attr(closedBy)
		m.byCore = m.byCore || by.kind == Text && by.text == byCore
	}
}

func (m *markers) end(first, last, liveAt int64) Faults {
	faults := slices.Clone(m.faults)
	if m.running && !m.started && !m.cut {
		faults.Add(FaultNoStart, AtSeq(first), "no start marker")
	}
	if liveAt <= 0 {
		if !m.ended {
			faults.Add(FaultNotEnded, AtSeq(last), "no end marker")
		}
	} else if m.last != nil && m.last.ts < liveAt-m.limit {
		faults.Add(FaultHeartbeatGap, AtSeq(m.last.seq), gapDetail(m.limit))
	}
	return faults
}
