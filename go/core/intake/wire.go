package intake

import (
	"cmp"
	"errors"
	"regexp"
	"slices"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/iRavenIO/aviary/go/core/runkey"
	"github.com/iRavenIO/aviary/go/record"
)

// The limits of the wire. Both ends know them, so a keeper never sends what the core would refuse.
const (
	// MaxBatch is the most bytes of a request with items. An item that does not fit alone cannot be sent:
	// the keeper writes a loss in its place.
	MaxBatch = 2 << 20
	// MaxItems is the most items of one request.
	MaxItems = 1000
	// MaxName is the most bytes of the name of a file.
	MaxName = 1024

	// MaxMarks is the most items of a batch that are no events, and MaxBeats the most heartbeats among them. A
	// heartbeat says that the run lives now, so a keeper has at most one that is not confirmed.
	MaxMarks = 8
	MaxBeats = 4

	maxAnswer = 8 << 20
	maxWhole  = 1<<53 - 1
	spoolSize = 32
)

// The kinds of an item. Each one becomes exactly one record of the run; an interrupt without a loss becomes
// none.
const (
	// ItemEvent is something that has happened. When it cannot be recorded, a loss stands in its place.
	ItemEvent = "event"
	// ItemStart is the start marker. A run has one, also when it gets a second keeper.
	ItemStart = "start"
	// ItemHeartbeat is sent at the interval of the start marker. The core seals every fifth one.
	ItemHeartbeat = "heartbeat"
	// ItemEnd is the end marker.
	ItemEnd = "end"
	// ItemInterrupt closes a run whose end nobody saw.
	ItemInterrupt = "interrupt"
	// ItemLoss says what the keeper lost.
	ItemLoss = "loss"
)

// Item is one thing for the log.
type Item struct {
	Kind string
	// Event is for ItemEvent. The core gives it its sender, run, number, link and id; they stay empty here.
	// Of a blob only Part and Name are sent: the core says itself whether it has the body.
	Event record.Event
	// Parent is the position of the item, from this keeper, whose record is the parent of the event. 0: none.
	Parent int64
	// Start and Actor are for ItemStart.
	Start record.Start
	Actor record.Actor
	// End is for ItemEnd.
	End record.End
	// Loss is for ItemLoss, and for ItemInterrupt when it is not nil.
	Loss *record.Loss
}

// Hello is what a keeper says first, and again after each break.
type Hello struct {
	// Spool names the keeper's spool: 32 lower-case hex digits, made by chance when the spool was made. A
	// keeper that finds its spool again keeps the name; one that made a new spool has a new name and needs a
	// new number.
	Spool string
	// Acknowledged is the newest position that a core confirmed to this keeper.
	Acknowledged int64
}

// The states of a run.
const (
	RunNew   = "new"
	RunLive  = "live"
	RunEnded = "ended"
)

// Welcome is the answer to a hello.
type Welcome struct {
	// Sender is the device id of the core's log.
	Sender string
	// State is new (no start marker yet), live or ended.
	State string
	// EndState and EndReason say how an ended run ended, as the log has it. The reason is empty when nobody gave one.
	EndState, EndReason string
	// Position is the newest one that the core has from this keeper. The keeper goes on with the next.
	Position int64
	Cut      string
	// Quota and Used are bytes of the run in the core's store.
	Quota, Used int64
}

// Why a run is cut off. The keeper then stops the traffic, the terminal and every exec, and goes on to send
// what its spool holds.
const (
	// CutQuota: the run reached its quota. It stays so until somebody raises the quota.
	CutQuota = "quota"
	// CutFull: the core's disk has no room. It ends when there is room again.
	CutFull = "full"
)

// Batch are items in the order of the keeper's spool, without a gap.
type Batch struct {
	Spool string
	// First is the position of the first item. The first item of a spool has the position 1.
	First int64
	Items []Item
}

// Taken is the acknowledgement.
type Taken struct {
	// Position is the newest item that the core has, durably. The keeper may forget all up to it.
	Position int64
	// Cut is not empty while the run has to be cut off.
	Cut string
}

// The kinds of files that a keeper gets and gives.
const (
	// FileUpload is what a client sent into the run. A keeper reads it.
	FileUpload = "upload"
	// FileState is what a later run needs to go on from this one. A keeper writes that of its own run, and reads that of the
	// run that its run goes on from.
	FileState = "state"
	// FileResult is what came out of the run. A keeper writes it.
	FileResult = "result"
)

// StateName is the name of the state that a later run reads.
const StateName = "state"

// A checkpoint is a [FileResult] that a keeper sends while the program runs: the changes until then, in the form of the
// part `changes`. Its name is checkpointPrefix and the time. A run has one at most: the next takes its place, and so does
// the part `changes` at the end. It never cuts a run off.
const (
	checkpointPrefix = "checkpoint/"
	checkpointForm   = "2006-01-02T15:04:05.000Z"
	// ChangesName is the name of the part `changes` of the result.
	ChangesName = "changes"
	// MaxCheckpoint is the most bytes that a checkpoint has.
	MaxCheckpoint = 256 << 20
)

// CheckpointName is the name of the checkpoint of this time.
func CheckpointName(at time.Time) string { return checkpointPrefix + at.UTC().Format(checkpointForm) }

// Checkpoint gives the time of a checkpoint. ok is false for every other file.
func (f File) Checkpoint() (at time.Time, ok bool) {
	said, is := strings.CutPrefix(f.Name, checkpointPrefix)
	if f.Kind != FileResult || !is {
		return at, false
	}
	at, err := time.Parse(checkpointForm, said)
	return at, err == nil && f.Name == CheckpointName(at)
}

// File is one file of a run in the core's store.
type File struct {
	Kind, Name string
	Size       int64
	// SHA384 is the digest of the content in hex.
	SHA384 string
	// By is who sent an upload, when the core knows it. A list does not say it.
	By record.Actor
}

// CheckName says whether a text can be the name of a file. It is a name and never a path: the core puts it
// into no path, and a reader that does has to check it himself.
func CheckName(name string) error {
	if name == "" || len(name) > MaxName || !utf8.ValidString(name) || strings.ContainsFunc(name, unicode.IsControl) {
		return &Fault{Code: CodeMalformed, Message: "the name of a file is 1 to 1024 bytes of UTF-8 without control characters"}
	}
	return nil
}

// KeyRequest asks for a signed statement about the run's keys.
type KeyRequest struct {
	Keys []runkey.Key
	// Seconds is how long the statement holds, up to a day.
	Seconds int64
}

// The codes of a refusal. After every one but unavailable and busy the same request would fail again.
const (
	// CodeUnavailable: nothing is known to be wrong with the request. Try again; what was written already is
	// recognised.
	CodeUnavailable = "unavailable"
	// CodeBusy: too many requests at one time.
	CodeBusy = "busy"
	// CodeOldKeeper: a keeper with a higher number has taken over. This one must stop.
	CodeOldKeeper = "old-keeper"
	// CodeOtherSpool: another spool already spoke under this number. A new spool needs a new number.
	CodeOtherSpool = "other-spool"
	// CodeStartExpired: the time after which the run must not start is over, and the core has never let it start. It never
	// will, so nothing of the run ran. Only this word promises that.
	CodeStartExpired = "start-expired"
	// CodeStartUnknown: the run must not start, and its work may have run already.
	CodeStartUnknown = "start-unknown"
	// CodeHello: the core does not know this keeper yet, or not any more. It says hello first.
	CodeHello = "hello"
	// CodeRestored: the core lost what it had confirmed, because its volume was restored. The run belongs to
	// the old sender and cannot go on.
	CodeRestored = "restored"
	// CodeGap: the batch begins behind the next position.
	CodeGap = "gap"
	// CodeCut: the run is cut off, and this cannot be stored.
	CodeCut = "cut"
	// CodeRefused: an item cannot be recorded. Position says how far the core came.
	CodeRefused = "refused"
	// CodeMalformed: the request does not have the form of the wire.
	CodeMalformed = "malformed"
	// CodeNotFound: there is no such file.
	CodeNotFound = "not-found"
	// CodeGone: the run was deleted.
	CodeGone = "gone"
)

// Fault is a refusal of the core.
type Fault struct {
	Code, Message string
	// Position is what the core has from this keeper, for a fault of a batch; else 0.
	Position int64
}

func (f *Fault) Error() string { return "intake: " + f.Code + ": " + f.Message }

// Is lets errors.Is compare the code alone.
func (f *Fault) Is(other error) bool {
	want, ok := other.(*Fault)
	return ok && want.Code == f.Code && want.Message == ""
}

// IsCode is true for a refusal with this code.
func IsCode(err error, code string) bool { return errors.Is(err, &Fault{Code: code}) }

func malformed(message string) error { return &Fault{Code: CodeMalformed, Message: message} }

// object reads an object member by member. Every member has to be known, so what one end does not
// understand is refused and not passed over.
type object struct {
	value record.Value
	asked []string
	bad   string
}

func (o *object) get(name string) record.Value {
	o.asked = append(o.asked, name)
	return o.value.Get(name)
}

func (o *object) fail(name string) {
	if o.bad == "" {
		o.bad = name
	}
}

func (o *object) text(name string, needed bool) string {
	value := o.get(name)
	text, ok := value.Text()
	if !ok && (needed || value.Kind() != record.Absent) {
		o.fail(name)
	}
	return text
}

func (o *object) whole(name string, needed bool) (int64, bool) {
	value := o.get(name)
	number, ok := value.Whole()
	if !ok && (needed || value.Kind() != record.Absent) || number < -maxWhole || number > maxWhole {
		o.fail(name)
	}
	return number, ok
}

func (o *object) flag(name string) bool {
	value := o.get(name)
	flag, ok := value.Bool()
	if !ok && value.Kind() != record.Absent {
		o.fail(name)
	}
	return flag
}

func (o *object) inner(name string) (*object, bool) {
	value := o.get(name)
	if value.Kind() == record.Absent {
		return nil, false
	}
	if value.Kind() != record.Object {
		o.fail(name)
	}
	return &object{value: value}, true
}

func (o *object) done() error {
	if o.value.Kind() != record.Object {
		return malformed("an object is missing")
	}
	for _, member := range o.value.Members() {
		if !slices.Contains(o.asked, member.Name) {
			o.fail(member.Name)
		}
	}
	if o.bad != "" {
		return malformed("the member " + record.Quote(o.bad) + " is missing, not known or not in its form")
	}
	return nil
}

func text(name, value string) record.Member { return record.Field(name, record.TextValue(value)) }
func whole(name string, value int64) record.Member {
	return record.Field(name, record.WholeValue(value))
}

// optional leaves an empty text out.
func optional(name, value string) record.Member {
	if value == "" {
		return record.Field(name, record.Value{})
	}
	return text(name, value)
}

func (h Hello) bytes() ([]byte, error) {
	return record.ObjectValue(text("spool", h.Spool), whole("acknowledged", h.Acknowledged)).Canonical()
}

func helloOf(value record.Value) (Hello, error) {
	o := object{value: value}
	h := Hello{Spool: o.text("spool", true)}
	h.Acknowledged, _ = o.whole("acknowledged", true)
	if err := o.done(); err != nil {
		return h, err
	}
	if !spool(h.Spool) || h.Acknowledged < 0 {
		return h, malformed("a hello has a spool of 32 hex digits and a position from 0")
	}
	return h, nil
}

func spool(name string) bool {
	return len(name) == spoolSize && !slices.ContainsFunc([]byte(name), func(c byte) bool {
		return (c < '0' || c > '9') && (c < 'a' || c > 'f')
	})
}

func (w Welcome) bytes() ([]byte, error) {
	return record.ObjectValue(text("sender", w.Sender), text("state", w.State), optional("end_state", w.EndState), optional("end_reason", w.EndReason), whole("position", w.Position),
		optional("cut", w.Cut), whole("quota", w.Quota), whole("used", w.Used)).Canonical()
}

func welcomeOf(value record.Value) (Welcome, error) {
	o := object{value: value}
	w := Welcome{Sender: o.text("sender", true), State: o.text("state", true), EndState: o.text("end_state", false),
		EndReason: o.text("end_reason", false), Cut: o.text("cut", false)}
	w.Position, _ = o.whole("position", true)
	w.Quota, _ = o.whole("quota", true)
	w.Used, _ = o.whole("used", true)
	return w, o.done()
}

func (t Taken) bytes() ([]byte, error) {
	return record.ObjectValue(whole("position", t.Position), optional("cut", t.Cut)).Canonical()
}

func takenOf(value record.Value) (Taken, error) {
	o := object{value: value}
	t := Taken{Cut: o.text("cut", false)}
	t.Position, _ = o.whole("position", true)
	return t, o.done()
}

func (f *Fault) bytes() ([]byte, error) {
	return record.ObjectValue(text("code", f.Code), text("message", f.Message), whole("position", f.Position)).Canonical()
}

func faultOf(value record.Value) (*Fault, error) {
	o := object{value: value}
	f := &Fault{Code: o.text("code", true), Message: o.text("message", true)}
	f.Position, _ = o.whole("position", true)
	return f, o.done()
}

func (b Batch) bytes() ([]byte, error) {
	items := make([]record.Value, 0, len(b.Items))
	for _, item := range b.Items {
		value, err := item.value()
		if err != nil {
			return nil, err
		}
		items = append(items, value)
	}
	return record.ObjectValue(text("spool", b.Spool), whole("first", b.First),
		record.Field("items", record.ArrayValue(items...))).Canonical()
}

func batchOf(value record.Value) (Batch, error) {
	o := object{value: value}
	b := Batch{Spool: o.text("spool", true)}
	b.First, _ = o.whole("first", true)
	items := o.get("items")
	if err := o.done(); err != nil {
		return b, err
	}
	count := len(items.Items())
	if !spool(b.Spool) || b.First < 1 || items.Kind() != record.Array || count == 0 || count > MaxItems {
		return b, malformed("a batch has a spool, a position from 1 and 1 to 1000 items")
	}
	b.Items = make([]Item, 0, count)
	for _, value := range items.Items() {
		item, err := itemOf(value)
		if err != nil {
			return b, err
		}
		b.Items = append(b.Items, item)
	}
	return b, nil
}

// Size is how many bytes an item takes in a batch, for a keeper that fills one.
func (i Item) Size() (int, error) {
	value, err := i.value()
	if err != nil {
		return 0, err
	}
	bytes, err := value.Canonical()
	return len(bytes) + 1, err
}

func (i Item) value() (record.Value, error) {
	members := []record.Member{text("type", i.Kind)}
	switch i.Kind {
	case ItemEvent:
		event, err := eventMembers(i.Event)
		if err != nil {
			return record.Value{}, err
		}
		if members = append(members, event...); i.Parent != 0 {
			members = append(members, whole("parent", i.Parent))
		}
	case ItemStart:
		members = append(members, whole("heartbeat", i.Start.HeartbeatSeconds), actorMember(&i.Actor))
		if p := i.Start.Policy; p != nil {
			members = append(members, record.Field("policy", record.ObjectValue(text("id", p.ID), text("version", p.Version),
				text("source", p.Source), text("sha384", p.SHA384))))
		} else if i.Start.NoPolicy {
			members = append(members, record.Field("no_policy", record.BoolValue(true)))
		}
	case ItemHeartbeat:
	case ItemEnd:
		members = append(members, text("state", i.End.State), optional("summary", i.End.Summary), actorMember(i.End.Actor),
			optional("failure", i.End.Failure), optional("failure_text", i.End.FailureText))
		reason := i.End.Reason
		if i.End.TimeLimit {
			reason = cmp.Or(reason, "time_limit")
		}
		members = append(members, optional("reason", reason))
	case ItemLoss, ItemInterrupt:
		if i.Loss != nil {
			members = append(members, record.Field("loss", record.ObjectValue(text("what", i.Loss.What), whole("count", i.Loss.Count),
				whole("from", i.Loss.FromTs), whole("to", i.Loss.ToTs), text("reason", i.Loss.Reason))))
		} else if i.Kind == ItemLoss {
			return record.Value{}, malformed("a loss says what was lost")
		}
	default:
		return record.Value{}, malformed("no such type of an item: " + record.Quote(i.Kind))
	}
	return record.ObjectValue(members...), nil
}

func itemOf(value record.Value) (Item, error) {
	o := object{value: value}
	i := Item{Kind: o.text("type", true)}
	var err error
	switch i.Kind {
	case ItemEvent:
		if i.Event, err = eventOf(&o); err != nil {
			return i, err
		}
		if i.Parent, _ = o.whole("parent", false); i.Parent < 0 {
			o.fail("parent")
		}
	case ItemStart:
		i.Start.HeartbeatSeconds, _ = o.whole("heartbeat", true)
		i.Start.NoPolicy = o.flag("no_policy")
		if p, there := o.inner("policy"); there {
			i.Start.Policy = &record.Policy{ID: p.text("id", true), Version: p.text("version", true),
				Source: p.text("source", true), SHA384: p.text("sha384", true)}
			if err = p.done(); err != nil {
				return i, err
			}
		}
		actor, err := actorOf(&o)
		if err != nil {
			return i, err
		}
		if actor == nil || i.Start.NoPolicy && i.Start.Policy != nil {
			return i, malformed("a start names its actor, and a policy or none")
		}
		i.Actor = *actor
	case ItemHeartbeat:
	case ItemEnd:
		i.End = record.End{State: o.text("state", true), Summary: o.text("summary", false), Reason: o.text("reason", false),
			Failure: o.text("failure", false), FailureText: o.text("failure_text", false)}
		if i.End.Reason != "" && !record.IsEndReason(i.End.Reason) {
			return i, malformed("a run cannot end for this reason")
		}
		if e := i.End; (e.Failure == "") != (e.FailureText == "") || e.Failure != "" && (e.State != "failed" || !failureForm.MatchString(e.Failure) || len(e.FailureText) > maxFailureText) {
			return i, malformed("only a run that failed says why, with a code and a sentence")
		}
		if i.End.Actor, err = actorOf(&o); err != nil {
			return i, err
		}
	case ItemLoss, ItemInterrupt:
		l, there := o.inner("loss")
		if there {
			i.Loss = &record.Loss{What: l.text("what", true), Reason: l.text("reason", true)}
			i.Loss.Count, _ = l.whole("count", true)
			i.Loss.FromTs, _ = l.whole("from", true)
			i.Loss.ToTs, _ = l.whole("to", true)
			if err = l.done(); err != nil {
				return i, err
			}
		} else if i.Kind == ItemLoss {
			o.fail("loss")
		}
	default:
		return i, malformed("no such type of an item")
	}
	return i, o.done()
}

func actorMember(a *record.Actor) record.Member {
	if a == nil {
		return record.Field("actor", record.Value{})
	}
	return record.Field("actor", record.ObjectValue(text("kind", a.Kind), optional("id", a.ID),
		text("vouched_by", a.VouchedBy), optional("voucher_id", a.VoucherID)))
}

// failureForm is a code of the run API.
var failureForm = regexp.MustCompile(`^[a-z][a-z_]{0,63}$`)

const maxFailureText = 2048

func actorOf(o *object) (*record.Actor, error) {
	a, there := o.inner("actor")
	if !there {
		return nil, nil
	}
	actor := &record.Actor{Kind: a.text("kind", true), ID: a.text("id", false),
		VouchedBy: a.text("vouched_by", true), VoucherID: a.text("voucher_id", false)}
	return actor, a.done()
}

// eventMembers writes an event. The attributes go as a text of JSON inside a text: they can hold what a
// program sent and the strict rules refuse, and everything around them is read strictly.
func eventMembers(e record.Event) ([]record.Member, error) {
	if e.DeviceID != "" || e.RunID != "" || e.EventID != "" || e.Seq != 0 || !e.Prev.IsZero() || e.ParentSeq != nil {
		return nil, malformed("the core gives an event its sender, run, id, number, link and parent")
	}
	members := []record.Member{text("kind", e.Kind), text("origin", e.Origin), text("trust", e.Trust),
		text("outcome", e.Outcome), text("summary", e.Summary), whole("ts", e.Ts), actorMember(e.Actor)}
	if e.EndTs != nil {
		members = append(members, whole("end_ts", *e.EndTs))
	}
	if e.ToolUseID != nil {
		members = append(members, text("tool_use_id", *e.ToolUseID))
	}
	if kind := e.Attrs.Kind(); kind != record.Absent {
		attrs, err := e.Attrs.Plain()
		if err != nil {
			return nil, err
		}
		members = append(members, text("attrs", string(attrs)))
	}
	if e.Blobs != nil {
		blobs := make([]record.Value, 0, len(e.Blobs))
		for _, blob := range e.Blobs {
			blobs = append(blobs, record.ObjectValue(text("part", blob.Part), text("sha256", blob.Name)))
		}
		members = append(members, record.Field("blobs", record.ArrayValue(blobs...)))
	}
	return members, nil
}

func eventOf(o *object) (record.Event, error) {
	e := record.Event{Kind: o.text("kind", true), Origin: o.text("origin", true), Trust: o.text("trust", true),
		Outcome: o.text("outcome", true), Summary: o.text("summary", true)}
	e.Ts, _ = o.whole("ts", true)
	if end, there := o.whole("end_ts", false); there {
		e.EndTs = &end
	}
	if id := o.get("tool_use_id"); id.Kind() != record.Absent {
		value, ok := id.Text()
		if !ok {
			o.fail("tool_use_id")
		}
		e.ToolUseID = &value
	}
	var err error
	if e.Actor, err = actorOf(o); err != nil {
		return e, err
	}
	if attrs := o.get("attrs"); attrs.Kind() != record.Absent {
		content, ok := attrs.Text()
		if !ok {
			o.fail("attrs")
		} else if e.Attrs, err = record.ParsePlain([]byte(content), MaxBatch); err != nil {
			return e, malformed("attrs is not a text of JSON")
		}
	}
	if blobs := o.get("blobs"); blobs.Kind() != record.Absent {
		if blobs.Kind() != record.Array {
			o.fail("blobs")
		}
		e.Blobs = []record.Blob{}
		for _, item := range blobs.Items() {
			b := object{value: item}
			e.Blobs = append(e.Blobs, record.Blob{Part: b.text("part", true), Name: b.text("sha256", true)})
			if err := b.done(); err != nil {
				return e, err
			}
		}
	}
	return e, nil
}

func (r KeyRequest) bytes() ([]byte, error) {
	return record.ObjectValue(record.Field("keys", runkey.KeyValues(r.Keys)), whole("seconds", r.Seconds)).Canonical()
}

func keyRequestOf(value record.Value) (KeyRequest, error) {
	o := object{value: value}
	keys, err := runkey.KeysOf(o.get("keys"))
	if err != nil {
		return KeyRequest{}, malformed("the keys do not have their form")
	}
	r := KeyRequest{Keys: keys}
	r.Seconds, _ = o.whole("seconds", true)
	return r, o.done()
}

func (f File) value() record.Value {
	return record.ObjectValue(text("kind", f.Kind), text("name", f.Name), whole("size", f.Size), text("sha384", f.SHA384))
}

func fileOf(value record.Value) (File, error) {
	o := object{value: value}
	f := File{Kind: o.text("kind", true), Name: o.text("name", true), SHA384: o.text("sha384", true)}
	f.Size, _ = o.whole("size", true)
	return f, o.done()
}

func filesOf(value record.Value) ([]File, error) {
	o := object{value: value}
	list := o.get("files")
	if err := o.done(); err != nil {
		return nil, err
	}
	files := make([]File, 0, len(list.Items()))
	for _, item := range list.Items() {
		file, err := fileOf(item)
		if err != nil {
			return nil, err
		}
		files = append(files, file)
	}
	return files, nil
}
