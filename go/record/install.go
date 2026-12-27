package record

import (
	"errors"
	"slices"
	"strings"
)

// The kinds of entries that say something about a run.
const (
	entryRunHead         = "run-head"
	entryTombstone       = "tombstone"
	entrySealUnavailable = "seal-unavailable"
	entryKeyMade         = "key-made"
)

// noEntry is the hash that stands beside the first entry of an installation log.
var noEntry = Hash{}.String()

// InstallEntry is one entry of the installation log. Everything but the Body is a copy that stands
// beside it, and the verifier holds it against the body.
type InstallEntry struct {
	ID   int64
	Kind string
	// RunID is nil for an entry that is about no run.
	RunID *string
	Ts    int64
	Body  []byte
	// Hash of the body and of the entry before it, as text.
	Hash, Prev string
}

// MakeInstallEntry makes the entry that follows one with the hash prev; none for the first one. The
// members are the ones that the kind has beside kind, ts, run_id and prev_hash.
func MakeInstallEntry(id, ts int64, kind string, runID *string, prev Hash, members ...Member) (InstallEntry, error) {
	if (id == 1) != prev.IsZero() || id < 1 {
		return InstallEntry{}, errors.New("record: every entry but the first names the one before it")
	}
	all := append(slices.Clone(members), Field("kind", TextValue(kind)), Field("ts", WholeValue(ts)))
	if runID != nil {
		all = append(all, Field("run_id", TextValue(*runID)))
	}
	if id > 1 {
		all = append(all, Field("prev_hash", TextValue(prev.String())))
	}
	body, err := ObjectValue(all...).Canonical()
	if err != nil {
		return InstallEntry{}, err
	}
	if !readInstallBody(body).read {
		return InstallEntry{}, errors.New("record: a member does not belong into an entry")
	}
	return InstallEntry{ID: id, Kind: kind, RunID: runID, Ts: ts, Body: body,
		Hash: HashOf(body).String(), Prev: prev.String()}, nil
}

// claimForm says what an entry tells about the head of its run.
type claimForm int

const (
	claimNone claimForm = iota
	claimHead
	claimLegacy
	claimHalf
)

type headClaim struct {
	form claimForm
	head string
	seq  int64
}

// installBody is what the verifier needs of a body. The body itself is not kept as a tree.
type installBody struct {
	read  bool
	kind  string
	runID *string
	ts    int64
	// prev is nil for the first entry, and for the entries of the preview 0.5.4.
	prev  *string
	claim headClaim
	// events is what a run-head counts, or nil.
	events *int64
	hash   string
}

func optionalText(value Value) (text *string, ok bool) {
	if value.kind == Absent {
		return nil, true
	}
	got, ok := value.Text()
	return &got, ok
}

// readInstallBody reads a body by section 9 of the contract. A body with "schema" or "seq" is an
// event record: it has every other member that an entry needs.
func readInstallBody(data []byte) installBody {
	out := installBody{hash: HashOf(data).String()}
	body, err := Parse(data, MaxLine)
	if err != nil || body.kind != Object ||
		body.Get("schema").kind != Absent || body.Get("seq").kind != Absent {
		return out
	}
	var hasKind, hasTs, runs, links bool
	out.kind, hasKind = body.Get("kind").Text()
	out.ts, hasTs = body.Get("ts").Whole()
	out.runID, runs = optionalText(body.Get("run_id"))
	out.prev, links = optionalText(body.Get("prev_hash"))
	if !hasKind || !hasTs || !runs || !links {
		return out
	}
	if count := body.Get("eventCount"); out.kind == entryRunHead && count.kind != Absent {
		number, ok := count.Whole()
		if !ok {
			return out
		}
		out.events = &number
	}
	out.claim = claimIn(body)
	out.read = true
	return out
}

func claimIn(body Value) headClaim {
	head, seq, legacy := body.Get("chainHead"), body.Get("headSeq"), body.Get("legacy")
	if head.kind == Absent && seq.kind == Absent {
		if legacy.kind == Absent {
			return headClaim{form: claimNone}
		}
		if flag, ok := legacy.Bool(); ok && flag {
			return headClaim{form: claimLegacy}
		}
		return headClaim{form: claimHalf}
	}
	text, named := head.Text()
	number, whole := seq.Whole()
	if !named || !whole || legacy.kind != Absent {
		return headClaim{form: claimHalf}
	}
	return headClaim{form: claimHead, head: text, seq: number}
}

// installLog is the check of the installation log, steps 1 and 2 of section 11.
type installLog struct {
	entries []InstallEntry
	bodies  []installBody
	// whole: every entry is there. Otherwise it is what a file brought along.
	whole bool
	// right: the entry is right in itself: its hash, its copies and its link.
	right []bool
	// reached: a valid install seal reaches the entry.
	reached []bool
	// counts: the entry may be used. In a file anybody can write a line.
	counts []bool
	// placed has the first position for an id and a hash; last is the highest id.
	placed map[sealedPlace]int
	known  map[int64]bool
	last   int64
	faults Faults
	// wrong counts the faults of the chain.
	wrong int
}

type sealedPlace struct {
	id   int64
	head string
}

func newInstallLog(entries []InstallEntry, whole bool) *installLog {
	log := &installLog{entries: entries, whole: whole,
		bodies: make([]installBody, len(entries)), right: make([]bool, len(entries)),
		reached: make([]bool, len(entries)), counts: make([]bool, len(entries)),
		placed: map[sealedPlace]int{}, known: map[int64]bool{}}
	for i, entry := range entries {
		log.bodies[i] = readInstallBody(entry.Body)
		log.known[entry.ID] = true
		log.last = max(log.last, entry.ID)
		at := sealedPlace{entry.ID, log.bodies[i].hash}
		if _, taken := log.placed[at]; !taken && entry.Hash == at.head {
			log.placed[at] = i
		}
	}
	log.chain()
	return log
}

func (l *installLog) fault(id int64, detail string) {
	l.wrong++
	l.faults.Add(FaultInstallLog, AtEntry(id), detail)
}

// chain is step 1.
func (l *installLog) chain() {
	linked := false
	for i, entry := range l.entries {
		before := l.wrong
		if l.whole && entry.ID != int64(i)+1 {
			l.fault(int64(i)+1, "an entry is missing")
			return
		}
		l.link(i)
		linked = l.inside(i, linked)
		l.right[i] = l.wrong == before
	}
}

// link holds the hash beside an entry against the entry before it.
func (l *installLog) link(i int) {
	entry := l.entries[i]
	if i == 0 {
		if l.whole && entry.Prev != noEntry {
			l.fault(entry.ID, "prev_hash breaks the chain")
		}
		return
	}
	previous := l.entries[i-1]
	switch {
	case entry.ID <= previous.ID:
		l.fault(entry.ID, "ids out of order")
	case entry.ID == previous.ID+1 && entry.Prev != previous.Hash:
		l.fault(entry.ID, "prev_hash breaks the chain")
	}
}

// inside holds an entry against its body. linked: an entry before it had its link in the body.
func (l *installLog) inside(i int, linked bool) bool {
	entry, body := l.entries[i], l.bodies[i]
	switch {
	case !body.read:
		l.fault(entry.ID, "the body is not an entry")
	case body.hash != entry.Hash:
		l.fault(entry.ID, "the body does not give the hash")
	case body.kind != entry.Kind || body.ts != entry.Ts || !sameText(body.runID, entry.RunID):
		l.fault(entry.ID, "a column differs from the body")
	case body.prev != nil:
		if *body.prev != entry.Prev {
			l.fault(entry.ID, "the body's prev_hash differs")
		}
		return true
	case linked:
		l.fault(entry.ID, "an entry has no prev_hash")
	}
	return linked
}

func sameText(a, b *string) bool {
	if a == nil || b == nil {
		return a == b
	}
	return *a == *b
}

// seal is step 2 for a seal whose signatures are valid and whose device is the sender.
func (l *installLog) seal(s Seal) {
	if !l.known[s.Seq] {
		if l.whole && s.Seq > l.last {
			l.fault(s.Seq, "the log ends before a sealed entry")
		}
		return
	}
	at, ok := l.placed[sealedPlace{s.Seq, s.Head.String()}]
	if !ok {
		l.faults.Add(FaultSeal, AtEntry(s.Seq), "the seal's head is not the entry")
		return
	}
	// Down from the sealed entry, as long as each entry is right and its own body, which the seal
	// covers by now, names the hash of the one with the next lower id. What stands beside a body is
	// not enough: nothing covers it.
	for l.right[at] && !l.reached[at] {
		l.reached[at] = true
		if at == 0 || l.entries[at-1].ID != l.entries[at].ID-1 ||
			l.bodies[at].prev == nil || *l.bodies[at].prev != l.bodies[at-1].hash {
			return
		}
		at--
	}
}

// count decides which entries may be used, when every seal was seen. bare: the run has no records.
func (l *installLog) count(bare bool) {
	if l.whole {
		for i := range l.counts {
			l.counts[i] = true
		}
		return
	}
	copy(l.counts, l.reached)
	if bare {
		l.oldTombstones()
	}
}

// oldTombstones lets a tombstone of the preview 0.5.4 count, which wrote no link into a body, so that
// no seal reaches below the newest entry of that form. From there down every entry has to be of that
// form, right in itself, with no id left out and with a fitting link beside it. Somebody who has such
// a log can make this, so it counts with a warning. In any other log only the first body has no link,
// and nothing comes in here.
func (l *installLog) oldTombstones() {
	for from := range l.entries {
		if !l.reached[from] {
			continue
		}
		for at := from; at > 0 && l.entries[at].ID > 1 && l.bodies[at].prev == nil; at-- {
			below := at - 1
			if l.entries[below].ID != l.entries[at].ID-1 || !l.right[below] || l.reached[below] ||
				l.bodies[below].prev != nil || l.entries[at].Prev != l.bodies[below].hash {
				break
			}
			if l.entries[below].Kind == entryTombstone {
				l.counts[below] = true
			}
		}
	}
}

// about goes over the entries of a kind that count and are about the run.
func (l *installLog) about(run, kind string) []int {
	var out []int
	for i, entry := range l.entries {
		if l.counts[i] && entry.Kind == kind && entry.RunID != nil && *entry.RunID == run {
			out = append(out, i)
		}
	}
	return out
}

// unproven names every deletion that the log tells and no seal reaches: of this run, or of every run
// when run is empty.
func (l *installLog) unproven(run string) Faults {
	var warnings Faults
	proven := map[string]bool{}
	newest := int64(0)
	for i, entry := range l.entries {
		if l.reached[i] {
			newest = max(newest, entry.ID)
			if entry.Kind == entryTombstone && entry.RunID != nil {
				proven[*entry.RunID] = true
			}
		}
	}
	for i, entry := range l.entries {
		if entry.Kind != entryTombstone || !l.counts[i] || l.reached[i] {
			continue
		}
		name := ""
		if entry.RunID != nil {
			name = *entry.RunID
		}
		if (run != "" && name != run) || (entry.RunID != nil && proven[name]) {
			continue
		}
		why := "no seal reaches the entry that says so"
		if entry.ID > newest {
			why = "no seal covers that yet; the next seal of the installation log does"
		}
		warnings.Add(FaultUnprovenDeletion, AtEntry(entry.ID),
			"the log says that the run "+Quote(name)+" was deleted, and "+why)
	}
	return warnings
}

// vanished is step 5. A run-head counts here without a seal: it can only accuse. A tombstone excuses,
// so it has to count. existing is nil when nobody knows which runs there are.
func (l *installLog) vanished(run string, bare bool, existing map[string]bool) Faults {
	var faults Faults
	deleted := map[string]bool{}
	for i, entry := range l.entries {
		if l.counts[i] && entry.Kind == entryTombstone && entry.RunID != nil {
			deleted[*entry.RunID] = true
		}
	}
	for _, entry := range l.entries {
		if entry.Kind != entryRunHead || entry.RunID == nil || deleted[*entry.RunID] {
			continue
		}
		if (bare && *entry.RunID == run) || (existing != nil && !existing[*entry.RunID]) {
			faults.Add(FaultVanished, AtEntry(entry.ID), "the run is gone with no tombstone")
		}
	}
	return faults
}

// runHeads is what the entries of one run say of its head: the last claim of each kind.
type runHeads struct {
	head, tombstone         *headClaim
	tombstoneID             int64
	oldHead, oldTombstoneID *int64
}

// heads is step 6: run-head against tombstone, for every run in the log.
func (l *installLog) heads() Faults {
	var faults Faults
	runs := map[string]*runHeads{}
	half := map[string][]InstallEntry{}
	var names []string
	for i, entry := range l.entries {
		if !l.counts[i] || entry.RunID == nil || (entry.Kind != entryRunHead && entry.Kind != entryTombstone) {
			continue
		}
		run := runs[*entry.RunID]
		if run == nil {
			run = &runHeads{}
			runs[*entry.RunID] = run
			names = append(names, *entry.RunID)
		}
		claim := l.bodies[i].claim
		head := entry.Kind == entryRunHead
		switch {
		case claim.form == claimHalf:
			half[*entry.RunID] = append(half[*entry.RunID], entry)
		case claim.form == claimLegacy && head:
			run.oldHead = &entry.ID
		case claim.form == claimLegacy:
			run.oldTombstoneID = &entry.ID
		case claim.form == claimHead && head:
			run.head = &claim
		case claim.form == claimHead:
			run.tombstone, run.tombstoneID = &claim, entry.ID
		}
	}
	slices.SortFunc(names, strings.Compare)
	for _, name := range names {
		for _, entry := range half[name] {
			faults.Add(FaultChainHead, AtEntry(entry.ID), "the "+entry.Kind+" entry has a half-filled chain head")
		}
		runs[name].agree(&faults)
	}
	return faults
}

func (r *runHeads) agree(faults *Faults) {
	switch {
	case r.tombstone != nil && r.head != nil:
		place := Place{Seq: &r.tombstone.seq, Entry: &r.tombstoneID}
		if r.tombstone.seq < r.head.seq {
			faults.Add(FaultChainHead, place, "the tombstone's head is older than the run-head entry's")
		} else if r.tombstone.seq == r.head.seq && r.tombstone.head != r.head.head {
			faults.Add(FaultChainHead, place, "the tombstone and the run-head entry give different heads")
		}
	case r.tombstone != nil && r.oldHead != nil:
		faults.Add(FaultChainHead, AtEntry(*r.oldHead), "the tombstone has a head, but the run-head entry says legacy")
	case r.tombstone == nil && r.oldTombstoneID != nil && r.head != nil:
		faults.Add(FaultChainHead, AtEntry(*r.oldTombstoneID), "the tombstone says legacy, but the run-head entry has a head")
	}
}
