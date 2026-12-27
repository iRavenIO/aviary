package record

import (
	"cmp"
	"context"
	"errors"
	"fmt"
)

// A seal signs only what this writer checked or wrote (section 8.1 of the contract), also for a
// write after the end. So before each seal the records from the newest seal of these keys
// on are read back and checked, the sealed one included. With no such seal it is the whole chain.
//
// The check cannot see that somebody took seals away and rewrote what followed the one he left. The
// marks close this: the newest sealed head of each chain, kept outside the store. Their
// place is here. They are read before the transaction, as the keys are; newestSeal refuses a chain
// that does not hold its mark; and the new mark is written in batch.committed, so it is never ahead of
// the log.

// waiting is what this Writer wrote to an ended run while it had no keys.
type waiting struct {
	// below is the seq of the seal directly under it, 0 for none. -1: it is the end of the run, which is
	// sealed with everything since the newest seal, wherever that is.
	below int64
	// seq and head are the newest record of the run after it.
	seq  int64
	head Hash
}

const anySeal = -1

// problem is why a seal cannot be made, or "". An error beside it is one of the store, and ends the
// transaction.
type problem = string

// seal seals the head of a run and of the installation log at the interval and at the end. When that
// cannot be, the log says so.
func (b *batch) seal(row *RunRow) error {
	why, err := b.why, error(nil)
	if why == "" {
		why, err = b.sealRun(row, false)
	}
	if err != nil {
		return err
	}
	if why != "" {
		if err := b.noteInRun(row, why); err != nil {
			return err
		}
		if err := b.noteUnsealed(row.ID, why); err != nil {
			return err
		}
	}
	if b.why != "" {
		if !row.ended() {
			return nil
		}
		return b.wait(row.ID, anySeal)
	}
	if why, err = b.sealInstall(false); err != nil || why == "" {
		return err
	}
	return b.noteUnsealed("", why)
}

// noteInRun writes, once in a run, the record that says that a seal could not be made.
func (b *batch) noteInRun(row *RunRow, why problem) error {
	if row.Noted {
		return nil
	}
	row.Noted = true
	e := hostEvent(kindSystem, "Seal unavailable: "+why)
	e.Outcome, e.Attrs = outcomeError, SealUnavailableAttrs(clean(why))
	_, err := b.add(row.ID, e)
	return err
}

// noteUnsealed writes the entry seal-unavailable: once for a run, and once after each install seal for
// the installation log.
func (b *batch) noteUnsealed(run string, why problem) error {
	b.unsealed(run, why)
	after := int64(0)
	if run == "" {
		var err error
		if after, err = b.claimedSeal(""); err != nil {
			return err
		}
	}
	var failed error
	for entry := range values(b.tx.Entries(EntryQuery{Kind: entrySealUnavailable, Run: run, From: after + 1}), &failed) {
		if run != "" || entry.RunID == nil {
			return nil
		}
	}
	if failed != nil {
		return failed
	}
	return b.entry(entrySealUnavailable, run, b.now, Field("reason", TextValue(clean(why))))
}

// claimedSeal gives the seq that the newest seal claims, unchecked, or 0. It is for the time without
// keys only and never decides what is signed.
func (b *batch) claimedSeal(run string) (int64, error) {
	var failed error
	for signed := range values(b.tx.Seals(run, true), &failed) {
		if _, seq := claimOf(signed); seq != nil {
			return *seq, nil
		}
	}
	return 0, failed
}

// newestSeal gives the newest seal of a chain that the keys of this writer made, or none. One of other
// keys is passed over, also of keys that this sender had before: the check then begins further back. A
// seal that is broken, or of another chain, ends it.
func (b *batch) newestSeal(run string) (*Seal, problem, error) {
	scope := ScopeRun
	if run == "" {
		scope = ScopeInstall
	}
	var failed error
	for signed := range values(b.tx.Seals(run, true), &failed) {
		seal, err := OpenSeal(signed, b.Policy, b.keys)
		switch {
		case errors.Is(err, errPolicy):
			continue
		case err != nil:
			return nil, "history changed: a stored seal is damaged", nil
		case seal.Scope != scope || seal.RunID != run || seal.DeviceID != b.device:
			return nil, "history changed: a stored seal is of another run or sender", nil
		}
		return &seal, "", nil
	}
	return nil, "", failed
}

// sealRun seals the newest record of a run. whole: every record and every seal is checked first, and the
// head is sealed again when it is sealed already.
func (b *batch) sealRun(row *RunRow, whole bool) (problem, error) {
	if !row.ended() {
		// Who can write the disk could open an ended run again and have this writer sign what he added.
		if was, err := some(b.tx.Entries(EntryQuery{Kind: entryRunHead, Run: row.ID})); err != nil || was {
			return "history changed: the installation log says that the run has ended", err
		}
	}
	return b.sealAbove(row.ID, anySeal, whole)
}

// sealAbove seals a run whose newest valid seal is at the seq below.
func (b *batch) sealAbove(run string, below int64, whole bool) (problem, error) {
	from, why, err := b.newestSeal(run)
	if err != nil || why != "" {
		return why, err
	}
	at := int64(0)
	if from != nil {
		at = from.Seq
	}
	if below != anySeal && at != below {
		return "records stand between the newest seal and the ones that were just written", nil
	}
	seq, head, err := b.tx.Head(run)
	switch {
	case err != nil:
		return "", err
	case seq == 0 && from != nil:
		return "history changed: the sealed records are gone", nil
	case seq == 0, !whole && from != nil && from.Seq == seq && from.Head == head:
		return "", nil
	}
	sealed := map[int64]Hash{}
	if whole {
		if sealed, err = b.allSeals(run); err != nil {
			return "", err
		}
		from = nil
	}
	if why, err := b.checkRecords(run, from, sealed, seq, head); err != nil || why != "" {
		return why, err
	}
	return b.sign(Seal{Scope: ScopeRun, RunID: run, Seq: seq, Head: head})
}

// allSeals gives what every valid seal of a chain says.
func (b *batch) allSeals(run string) (map[int64]Hash, error) {
	out := map[int64]Hash{}
	var failed error
	for signed := range values(b.tx.Seals(run, false), &failed) {
		if seal, err := OpenSeal(signed, b.Policy, b.keys); err == nil {
			out[seal.Seq] = seal.Head
		}
	}
	return out, failed
}

// checkRecords reads the records from a seal on, or from the first one, up to the newest: bytes, hashes,
// numbers, links, and the members that every record has.
func (b *batch) checkRecords(run string, from *Seal, sealed map[int64]Hash, last int64, head Hash) (problem, error) {
	next, previous := int64(1), ""
	if from != nil {
		next = from.Seq
		sealed = map[int64]Hash{from.Seq: from.Head}
	}
	first := next
	rules := NewChain(Options{RunID: run, DeviceID: b.device})
	var failed error
	for stored := range values(b.tx.Records(run, next), &failed) {
		hash := HashOf(stored.Bytes)
		record, unread := Read(stored.Bytes)
		link, linked := record.Get("prev_hash").Text()
		want, wasSealed := sealed[stored.Seq]
		why := ""
		switch {
		case stored.Seq != next:
			why = "a record before it is missing"
		case stored.Hash != hash.String():
			why = "its bytes do not give the stored hash"
		case wasSealed && want != hash:
			why = "it is not the record that was sealed"
		case next == 1 && linked, next > first && link != previous:
			why = "its link is wrong"
		default:
			why = rules.wrong(record, unread, stored.sameSeq)
		}
		if why != "" {
			return fmt.Sprintf("history changed: record %d: %s", stored.Seq, why), nil
		}
		previous = hash.String()
		next++
	}
	if failed == nil && (next != last+1 || previous != head.String()) {
		return "history changed: the newest record is another one", nil
	}
	return "", failed
}

// sign makes a seal, checks it as a verifier would, and stores it.
func (b *batch) sign(seal Seal) (problem, error) {
	seal.DeviceID, seal.Ts, seal.Policy = b.device, b.now, b.Policy
	signed, err := seal.Sign(b.signers...)
	if err == nil {
		_, err = OpenSeal(signed, b.Policy, b.keys)
	}
	if err != nil {
		return "the keys made no valid seal: " + err.Error(), nil
	}
	return "", b.tx.AddSeal(seal.RunID, signed)
}

// sealInstall seals the newest entry of the installation log, after it named the keys there.
func (b *batch) sealInstall(whole bool) (problem, error) {
	from, why, err := b.newestSeal("")
	if err != nil || why != "" {
		return why, err
	}
	if err := b.nameKeys(); err != nil {
		return "", err
	}
	last, there, err := b.tx.LastEntry()
	switch {
	case err != nil:
		return "", err
	case from != nil && (!there || last.ID < from.Seq):
		return "history changed: the sealed entries are gone", nil
	case !there, !whole && from != nil && from.Seq == last.ID && from.Head.String() == last.Hash:
		return "", nil
	}
	sealed := map[int64]Hash{}
	if whole {
		if sealed, err = b.allSeals(""); err != nil {
			return "", err
		}
		from = nil
	}
	if why, err := b.checkEntries(from, sealed, last); err != nil || why != "" {
		return why, err
	}
	head, ok := ParseHash(last.Hash)
	if !ok {
		return "history changed: the newest entry has no hash", nil
	}
	return b.sign(Seal{Scope: ScopeInstall, Seq: last.ID, Head: head})
}

// checkEntries does for the installation log what checkRecords does for a run.
func (b *batch) checkEntries(from *Seal, sealed map[int64]Hash, last InstallEntry) (problem, error) {
	next, previous := int64(1), noEntry
	if from != nil {
		next, previous = from.Seq, ""
		sealed = map[int64]Hash{from.Seq: from.Head}
	}
	var failed error
	for entry := range values(b.tx.Entries(EntryQuery{From: next}), &failed) {
		body := readInstallBody(entry.Body)
		want, wasSealed := sealed[entry.ID]
		why := ""
		switch {
		case entry.ID != next:
			why = "an entry before it is missing"
		case !body.read || body.hash != entry.Hash:
			why = "its body does not give the stored hash"
		case wasSealed && want.String() != entry.Hash:
			why = "it is not the entry that was sealed"
		case body.kind != entry.Kind || body.ts != entry.Ts || !sameText(body.runID, entry.RunID):
			why = "a column differs from its body"
		case (body.prev == nil) != (entry.ID == 1), body.prev != nil && *body.prev != entry.Prev,
			previous != "" && entry.Prev != previous:
			why = "its link is wrong"
		}
		if why != "" {
			return fmt.Sprintf("history changed: entry %d of the installation log: %s", entry.ID, why), nil
		}
		previous = entry.Hash
		next++
	}
	if failed == nil && (next != last.ID+1 || previous != last.Hash) {
		return "history changed: the newest entry is another one", nil
	}
	return "", failed
}

// nameKeys writes the entry key-made for each key that signs here for the first time.
func (b *batch) nameKeys() error {
	named := map[string]bool{}
	var failed error
	for entry := range values(b.tx.Entries(EntryQuery{Kind: entryKeyMade}), &failed) {
		body, _ := Parse(entry.Body, MaxLine)
		id, _ := body.Get("key_id").Text()
		named[id] = true
	}
	if failed != nil {
		return failed
	}
	for _, signer := range b.signers {
		key := signer.Public()
		if named[key.id] {
			continue
		}
		named[key.id] = true
		if err := b.entry(entryKeyMade, "", b.now, Field("alg", TextValue(key.alg)), Field("key_id", TextValue(key.id)),
			Field("public_key", base64Value(key.raw))); err != nil {
			return err
		}
	}
	return nil
}

// late seals what this transaction wrote to a run that had ended: the records from first on. It needs a
// valid seal directly below them. When something else stands between, nobody here knows who wrote it: the
// records stay, there is no seal and no note, and a verifier says unsealed-tail until a person asks for
// [Writer.Reseal].
func (b *batch) late(run string, first int64) error {
	seq, _, err := b.tx.Head(run)
	if err != nil || seq < first {
		return err
	}
	below, mine, err := b.belowMine(run, first)
	if err != nil {
		return err
	}
	if b.why == "" {
		why, err := b.sealAbove(run, below, false)
		if err != nil {
			return err
		}
		if why != "" {
			b.unsealed(run, why)
			return nil
		}
		b.forget(run)
		return b.nameKeys()
	}
	if !mine {
		// Over a tail of somebody else a note would take the place of unsealed-tail in the verdict.
		b.unsealed(run, b.why)
		return nil
	}
	if err := b.noteUnsealed(run, b.why); err != nil {
		return err
	}
	return b.wait(run, below)
}

// belowMine gives the seq of the seal under which only records of this Writer stand up to first. mine is
// false when there is no such seal.
func (b *batch) belowMine(run string, first int64) (below int64, mine bool, err error) {
	if known, ok := b.waiting[run]; ok && known.seq == first-1 {
		same, err := b.holds(run, known)
		if err != nil || same {
			return known.below, same, err
		}
	}
	// Without keys nothing can be checked, and nothing is signed either.
	claimed, err := b.claimedSeal(run)
	return first - 1, claimed == first-1, err
}

// holds is true when the record is still the one that this Writer left.
func (b *batch) holds(run string, left waiting) (bool, error) {
	var failed error
	for stored := range values(b.tx.Records(run, left.seq), &failed) {
		return stored.Seq == left.seq && stored.Hash == left.head.String(), nil
	}
	return false, failed
}

func (b *batch) wait(run string, below int64) error {
	seq, head, err := b.tx.Head(run)
	b.committed = append(b.committed, func() { b.waiting[run] = waiting{below: below, seq: seq, head: head} })
	return err
}

func (b *batch) forget(run string) {
	b.committed = append(b.committed, func() { delete(b.waiting, run) })
}

// SealWaiting seals what this Writer wrote to ended runs while it had no keys. The owner calls it when
// the keys are there. A run to which somebody else wrote meanwhile is left alone. After a new start of
// the program nobody knows any more what was its own: then [Writer.Reseal] is the way.
func (w *Writer) SealWaiting(ctx context.Context) error {
	return w.update(ctx, func(b *batch) error {
		if b.why != "" {
			return fmt.Errorf("%w: %s", ErrNotSealed, b.why)
		}
		for run, left := range b.waiting {
			if err := b.sealLeft(run, left); err != nil {
				return err
			}
		}
		why, err := b.sealInstall(false)
		if err != nil || why == "" {
			return err
		}
		return b.noteUnsealed("", why)
	})
}

func (b *batch) sealLeft(run string, left waiting) error {
	b.forget(run)
	seq, head, err := b.tx.Head(run)
	if err != nil {
		return err
	}
	why := "somebody else wrote to the run"
	if seq == left.seq && head == left.head {
		if why, err = b.sealAbove(run, left.below, false); err != nil {
			return err
		}
	}
	if why != "" {
		b.unsealed(run, why)
	}
	return nil
}

// Seal seals the present head of a run and of the installation log, before the log is sent away. It
// signs a run that has ended only when this Writer wrote what is not sealed yet. An [ErrNotSealed] error
// says why there is no seal.
func (w *Writer) Seal(ctx context.Context, run string) error {
	return w.sealNow(ctx, run, false, false)
}

// Reseal checks the whole chain of a run, of the installation log and every seal of these keys, and seals
// both heads again. It signs what stands there, whoever wrote it. So it is for a person who looked at the
// run first, and never for a program.
func (w *Writer) Reseal(ctx context.Context, run string) error {
	return w.sealNow(ctx, run, true, true)
}

// sealNow: asked says that a person wants the seal.
func (w *Writer) sealNow(ctx context.Context, run string, asked, whole bool) error {
	var why, installWhy problem
	err := w.update(ctx, func(b *batch) error {
		row, there, err := b.tx.Run(run)
		if err == nil && !there {
			// Of a deleted run the installation log is left.
			there, err = some(b.tx.Entries(EntryQuery{Kind: entryTombstone, Run: run}))
		}
		if err != nil || !there {
			return cmp.Or(err, ErrNoRun)
		}
		if why = b.why; why != "" {
			return nil
		}
		switch {
		case row.ID == "":
		case asked || !row.ended():
			why, err = b.sealRun(&row, whole)
		default:
			why, err = b.sealEnded(run)
		}
		if err != nil {
			return err
		}
		if why == "" {
			b.forget(run)
		}
		installWhy, err = b.sealInstall(whole)
		return err
	})
	if err != nil {
		return err
	}
	if why = cmp.Or(why, installWhy); why != "" {
		return fmt.Errorf("%w: %s", ErrNotSealed, why)
	}
	return nil
}

// sealEnded seals an ended run when only this Writer wrote behind its newest seal.
func (b *batch) sealEnded(run string) (problem, error) {
	seq, _, err := b.tx.Head(run)
	if err != nil {
		return "", err
	}
	below, _, err := b.belowMine(run, seq+1)
	if err != nil {
		return "", err
	}
	return b.sealAbove(run, below, false)
}
