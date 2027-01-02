package record

import "iter"

// Log is the log of one run with everything it is held against.
type Log struct {
	// RunID is the run. Empty together with WholeInstall: only the installation log is checked, and there
	// are no records. A file names its run itself, so an empty name there is a fault.
	RunID string
	// Schema is the one that every record must have: see [Options].
	Schema string
	// DeviceID is the sender. Empty: the first one that a record names.
	DeviceID string
	// Records in the order of the source. Nil: there are none. They are gone over once.
	Records iter.Seq[Stored]
	// Database says that the records come from a database: see [Options].
	Database bool
	// Seals of the run and of the installation log, as they are stored, oldest first.
	Seals   [][]byte
	Install []InstallEntry
	// WholeInstall says that Install is the whole installation log. In a file it is a part that
	// anybody can have written, so only what a seal reaches may be used.
	WholeInstall bool
	// Runs are the runs that exist, or nil when nobody knows.
	Runs map[string]bool
	// Keys that the caller has. With the keys of a file the verdict says only that the file fits
	// together.
	Keys   Keys
	Policy SealPolicy
	// LiveAt is the time of the check for a run that is live now, or 0. See [Options].
	LiveAt int64
	// Begin is for a run whose first records are gone, and nil for a whole one. Without it such a run has faults.
	Begin *Beginning
	// verify is nil but in a test.
	verify verifier
}

// Verdict is the whole answer of section 11 of the contract.
type Verdict struct {
	// Faults in the order of finding, each class once.
	Faults Faults
	// Warnings are no faults: the tail of a live run, and a deletion that no seal proves.
	Warnings Faults
	Records  int
	// From is the seq from which the records were checked. Above 1 the run is not whole: its first records are gone, and
	// nobody can say any more what was in them. Show it beside Passed.
	From int64
	// SignedBy has the ids of the keys that signed a valid seal. A key that only stands in a file is not
	// among them.
	SignedBy map[string]bool
	// SealedThrough is the seq of the last valid seal of the run, or nil.
	SealedThrough *int64
	// Relayed is how many records are the word of another system, up to the time in their seen_ts.
	Relayed int
	// Losses counts the loss records for each what.
	Losses map[string]int
	// Deleted: the run has no records, and the installation log says that it was deleted. Nobody can
	// say any more what was in it, so a program shows this in words and never as a plain "ok".
	Deleted       bool
	Legacy        bool
	FailClosedOff bool
	// ClosedByCore: the end of the run was written by the core on the word of the place.
	ClosedByCore bool
	// checked: it comes from Verify. The zero Verdict of a caller that lost an error must not pass.
	checked bool
}

// Passed is true when there is no fault. Who shows it has to look at Deleted, Unproven and Legacy too,
// and the keys have to be the sender's.
func (v Verdict) Passed() bool { return v.checked && len(v.Faults) == 0 }

// Unproven is true for a deleted run when no seal reaches the entry that says so.
func (v Verdict) Unproven() bool {
	for _, warning := range v.Warnings {
		if warning.Kind == FaultUnprovenDeletion {
			return v.Deleted
		}
	}
	return false
}

// checkedSeal is a seal after its signatures were checked: valid, or failed with the place it claims.
type checkedSeal struct {
	Seal
	failed  bool
	install bool
	claim   *int64
}

// verification is one check on its way.
type verification struct {
	log     Log
	verdict Verdict
	install *installLog
	chain   Result
	// heads are the valid seals of the run.
	heads []Seal
}

// Verify checks a log by the nine steps of section 11.
func (l Log) Verify() Verdict {
	v := verification{log: l, install: newInstallLog(l.Install, l.WholeInstall)}
	verify := l.verify
	if verify == nil {
		verify = PublicKey.verify
	}
	v.verdict.SignedBy, v.verdict.From = map[string]bool{}, l.Begin.from()
	seals := make([]checkedSeal, len(l.Seals))
	for i, signed := range l.Seals {
		var signers []string
		seal, err := openSeal(signed, l.Policy, l.Keys, func(key PublicKey, message, signature []byte) bool {
			signers = append(signers, key.id)
			return verify(key, message, signature)
		})
		seals[i] = checkedSeal{Seal: seal, install: seal.Scope == ScopeInstall, claim: &seal.Seq}
		if err != nil {
			seals[i].failed = true
			seals[i].install, seals[i].claim = claimOf(signed)
			continue
		}
		// One wrong signature fails the seal, so here all of them are right.
		for _, id := range signers {
			v.verdict.SignedBy[id] = true
		}
	}
	// The records are read before the install seals are judged, because the sender can come from them.
	// Their faults still stand behind the ones of the installation log.
	v.readRecords(seals)
	for _, seal := range seals {
		if seal.install {
			v.installSeal(seal)
		}
	}
	bare := v.chain.Records == 0
	v.install.count(bare)
	v.verdict.Faults = v.install.faults
	if bare {
		v.verdict.Warnings.Merge(v.install.unproven(l.RunID))
		v.withoutRecords()
	}
	v.verdict.Faults.Merge(v.chain.Faults)
	for _, seal := range seals {
		if !seal.install {
			v.runSeal(seal)
		}
	}
	v.tail()
	v.verdict.Faults.Merge(v.install.vanished(l.RunID, bare, l.Runs))
	v.verdict.Faults.Merge(v.install.heads())
	v.ownHeads()
	if !v.chain.Legacy {
		v.verdict.Faults.Merge(v.chain.Markers)
		v.eventCount()
	}
	v.verdict.checked = true
	return v.verdict
}

func (v *verification) fault(kind FaultKind, place Place, detail string) {
	v.verdict.Faults.Add(kind, place, detail)
}

func (v *verification) readRecords(seals []checkedSeal) {
	options := Options{RunID: v.log.RunID, Schema: v.log.Schema, DeviceID: v.log.DeviceID,
		Database: v.log.Database, LiveAt: v.log.LiveAt, Begin: v.log.Begin}
	for _, seal := range seals {
		if !seal.failed && !seal.install {
			options.Heads = append(options.Heads, seal.Seq)
		}
	}
	for _, body := range v.install.bodies {
		if body.claim.form == claimHead {
			options.Heads = append(options.Heads, body.claim.seq)
		}
	}
	chain := NewChain(options)
	if v.log.Records != nil {
		for stored := range v.log.Records {
			_, _ = chain.Add(stored)
		}
	}
	v.chain = chain.Result()
	v.verdict.Records, v.verdict.Losses = v.chain.Records, v.chain.Losses
	v.verdict.Legacy, v.verdict.FailClosedOff = v.chain.Legacy, v.chain.FailClosedOff
	v.verdict.ClosedByCore, v.verdict.Relayed = v.chain.ClosedByCore, v.chain.Relayed
}

// foreign: a seal of another device proves nothing about this sender, whoever holds its keys.
func (v *verification) foreign(seal Seal) bool {
	return v.chain.known && seal.DeviceID != v.chain.Sender
}

func (v *verification) installSeal(seal checkedSeal) {
	switch {
	case seal.failed:
		v.install.faults.Add(FaultSeal, Place{Entry: seal.claim}, "a seal fails the policy")
	case v.foreign(seal.Seal):
		v.install.faults.Add(FaultSeal, AtEntry(seal.Seq), "a seal is of another device")
	default:
		v.install.seal(seal.Seal)
	}
}

// withoutRecords: only the installation log can explain why there are none. In a whole log a run that
// is gone is vanished, which a later step says.
func (v *verification) withoutRecords() {
	if v.log.RunID == "" && v.log.WholeInstall {
		return
	}
	v.verdict.Deleted = len(v.install.about(v.log.RunID, entryTombstone)) > 0
	if !v.verdict.Deleted && (!v.log.WholeInstall || len(v.install.about(v.log.RunID, entryRunHead)) == 0) {
		v.fault(FaultNoStart, Nowhere, "the run has no record")
	}
}

// runSeal is step 4 for one seal.
func (v *verification) runSeal(seal checkedSeal) {
	switch {
	case seal.failed:
		v.fault(FaultSeal, Place{Seq: seal.claim}, "a seal fails the policy")
		return
	case seal.RunID != v.log.RunID:
		v.fault(FaultSeal, AtSeq(seal.Seq), "a seal names another run")
		return
	case v.foreign(seal.Seal):
		v.fault(FaultSeal, AtSeq(seal.Seq), "a seal is of another device")
		return
	case !v.verdict.Deleted && v.gone(seal.Seq, seal.Head.String()):
		return
	case !v.verdict.Deleted && !v.at(seal.Seq, seal.Head.String()):
		// A deleted run keeps its seals: step 7 holds them against the tombstone.
		v.fault(FaultSeal, AtSeq(seal.Seq), "the seal's head is not the record at its seq")
		return
	}
	if v.verdict.SealedThrough == nil || *v.verdict.SealedThrough < seal.Seq {
		v.verdict.SealedThrough = &seal.Seq
	}
	v.heads = append(v.heads, seal.Seal)
}

// gone is true for a head before the beginning, whose record is not there to be hashed. Of the last one of them the hash
// is known, and a head that differs from it is not passed over.
func (v *verification) gone(seq int64, head string) bool {
	before := v.verdict.From - 1
	return seq < before || (before > 0 && seq == before && head == v.log.Begin.PrevHash.String())
}

// at is true when the record at seq has this hash.
func (v *verification) at(seq int64, head string) bool {
	hash, ok := v.chain.Heads[seq]
	return ok && !hash.IsZero() && hash.String() == head
}

// tail is the end of step 4: records after the last valid seal.
func (v *verification) tail() {
	through := v.verdict.From - 1
	if v.verdict.SealedThrough != nil {
		through = *v.verdict.SealedThrough
	}
	if v.chain.Records == 0 || v.chain.Legacy || through >= v.chain.Last {
		return
	}
	place := AtSeq(through + 1)
	switch {
	case len(v.install.about(v.log.RunID, entrySealUnavailable)) > 0:
		v.fault(FaultSealUnavailable, place, "a seal could not be made for this run; `aviary log reseal` makes one")
	case v.log.LiveAt > 0:
		v.verdict.Warnings.Add(FaultUnsealedTail, place, "records after the last seal")
	default:
		v.fault(FaultUnsealedTail, place, "records after the last seal")
	}
}

// ownHeads is step 7: what the installation log says of the head of this run, against the records and
// the kept seals.
func (v *verification) ownHeads() {
	var head, tombstone *headClaim
	var legacy []string
	for i, entry := range v.install.entries {
		own := entry.RunID != nil && *entry.RunID == v.log.RunID
		if !own || !v.install.counts[i] || (entry.Kind != entryRunHead && entry.Kind != entryTombstone) {
			continue
		}
		claim := v.install.bodies[i].claim
		switch claim.form {
		case claimLegacy:
			legacy = append(legacy, entry.Kind)
		case claimHead:
			if entry.Kind == entryRunHead {
				head = &claim
			} else {
				tombstone = &claim
			}
			if v.chain.Records > 0 && !v.gone(claim.seq, claim.head) && !v.at(claim.seq, claim.head) {
				v.fault(FaultChainHead, AtSeq(claim.seq), "the "+entry.Kind+" entry's head is not the event at its headSeq: the event was changed or removed")
			}
		case claimNone, claimHalf:
		}
	}
	for _, kind := range legacy {
		if v.chain.Records > 0 && !v.chain.Legacy {
			v.fault(FaultChainHead, Nowhere, "the "+kind+" entry says legacy, but the run has chained events")
		}
	}
	for _, seal := range v.heads {
		text := seal.Head.String()
		switch {
		case tombstone != nil && (seal.Seq > tombstone.seq || (seal.Seq == tombstone.seq && text != tombstone.head)):
			v.fault(FaultChainHead, AtSeq(seal.Seq), "the tombstone's head disagrees with a seal of the run")
		case tombstone == nil && head != nil && seal.Seq == head.seq && text != head.head:
			v.fault(FaultChainHead, AtSeq(seal.Seq), "the run-head entry's head disagrees with a seal of the run")
		}
	}
}

// eventCount is step 9.
func (v *verification) eventCount() {
	if v.chain.Records == 0 {
		return
	}
	for _, i := range v.install.about(v.log.RunID, entryRunHead) {
		if events := v.install.bodies[i].events; events != nil && v.verdict.From-1+int64(v.chain.Records) < *events {
			v.fault(FaultSeq, AtSeq(v.chain.Last), "fewer records than the run-head counts: records were removed after the end")
		}
	}
}
