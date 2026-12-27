package record

// FaultKind is a class of faults of section 11 of the contract.
type FaultKind string

// The classes a verifier reports. Chain finds the ones up to HeartbeatGap and SealUnavailable of a
// system record. The others need the seals or the installation log.
const (
	FaultHash             FaultKind = "hash"
	FaultLink             FaultKind = "link"
	FaultSeq              FaultKind = "seq"
	FaultColumns          FaultKind = "columns"
	FaultSchema           FaultKind = "schema"
	FaultNoStart          FaultKind = "no-start"
	FaultNotEnded         FaultKind = "not-ended"
	FaultHeartbeatGap     FaultKind = "heartbeat-gap"
	FaultSealUnavailable  FaultKind = "seal-unavailable"
	FaultSeal             FaultKind = "seal"
	FaultUnsealedTail     FaultKind = "unsealed-tail"
	FaultVanished         FaultKind = "vanished"
	FaultInstallLog       FaultKind = "install-log"
	FaultUnprovenDeletion FaultKind = "unproven-deletion"
	FaultChainHead        FaultKind = "chain-head"
)

// Place is where a fault is: a seq in the run, an entry of the installation log, both, or neither.
// A nil pointer means that the fault has no place of that sort; a seq or an id of 0 is one that a
// damaged seal claims.
type Place struct{ Seq, Entry *int64 }

// Nowhere is the place of a fault that has none.
var Nowhere = Place{}

// AtSeq is a place in the run.
func AtSeq(seq int64) Place { return Place{Seq: &seq} }

// AtEntry is a place in the installation log.
func AtEntry(id int64) Place { return Place{Entry: &id} }

// Fault is one class of faults with the first place found and how often it was found.
type Fault struct {
	Kind FaultKind
	Place
	Count int
	// Detail explains the first one to a person. Programs do not compare it.
	Detail string
}

// Faults is a list in the order of finding, with each class once.
type Faults []Fault

// Add reports a fault. A class that is there already keeps its first place and is counted.
func (f *Faults) Add(kind FaultKind, place Place, detail string) {
	f.Merge(Faults{{Kind: kind, Place: place, Count: 1, Detail: detail}})
}

// Merge reports the faults of a later step.
func (f *Faults) Merge(later Faults) {
next:
	for _, fault := range later {
		for i := range *f {
			if (*f)[i].Kind == fault.Kind {
				(*f)[i].Count += fault.Count
				continue next
			}
		}
		*f = append(*f, fault)
	}
}
