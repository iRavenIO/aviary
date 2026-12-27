package record

import (
	"context"
	"iter"
)

// Store is where a [Writer] keeps a log. It knows nothing of the rules of a log: the Writer has them.
// What a store must give is in the comments here, and a log is only as good as they are true. The
// store on SQLite is the module go/recordsqlite.
type Store interface {
	// Update calls f once, in one write transaction. From the first call of f until the end no other
	// writer changes the log, in this process or in another. When f or the store fails, nothing that f
	// wrote is kept. When Update returns nil, all of it is durable: it is there after a loss of power.
	//
	// After an error of the storage itself at the very end nobody knows whether the transaction was
	// kept. It is then there as a whole or not at all.
	Update(ctx context.Context, f func(Tx) error) error
	// View calls f with one state of the log. What a writer does meanwhile does not show in it.
	View(ctx context.Context, f func(Reader) error) error
}

// Reader reads a log. A sequence with an error ends with it. Only one sequence is gone over at a time,
// and nothing else is asked meanwhile.
type Reader interface {
	// Sender is the device id of the log, or "".
	Sender() (string, error)
	// Run gives the row of a run. False: there is no such run.
	Run(id string) (RunRow, bool, error)
	Runs() iter.Seq2[RunRow, error]
	// Head gives the seq and the stored hash of the newest record of a run, or 0.
	Head(run string) (int64, Hash, error)
	// Records gives the records of a run from a seq on, in the order of seq.
	Records(run string, from int64) iter.Seq2[StoredRecord, error]
	// LastEntry gives the newest entry of the installation log. False: the log is empty.
	LastEntry() (InstallEntry, bool, error)
	// Entries gives entries of the installation log in the order of their ids.
	Entries(EntryQuery) iter.Seq2[InstallEntry, error]
	// Seals gives the seals of a run, or with "" the ones of the installation log, in the order in which
	// they were stored or the other way round. The seals of a deleted run are still there.
	Seals(run string, newestFirst bool) iter.Seq2[[]byte, error]
	// SealsBetween gives the seals of a run that claim a seq above after and up to last, the lowest first. It costs no more
	// than what it gives. It is for somebody who reads along: what a seal claims is checked with [Reader.Seals].
	SealsBetween(run string, after, last int64) iter.Seq2[[]byte, error]
}

// Tx is a [Reader] that writes as well. It sees what it wrote. A record, an entry and a seal are only
// ever added: a store refuses to change one.
type Tx interface {
	Reader
	SetSender(device string) error
	// PutRun adds the row of a run or takes the place of the one that is there.
	PutRun(RunRow) error
	// AddRecord adds the record that follows the newest one. A store refuses every other seq.
	AddRecord(run string, seq int64, record []byte, hash Hash) error
	// AddEntry adds the entry that follows the newest one. A store refuses every other id.
	AddEntry(InstallEntry) error
	AddSeal(run string, signed []byte) error
	// DeleteRun takes away the row of a run and its records, and leaves its seals: they are held against
	// the tombstone. The tombstone is in the installation log before.
	DeleteRun(run string) error
}

// StoredRecord is a record with the seq that stands beside it.
type StoredRecord struct {
	Seq int64
	Stored
}

// sameSeq is the comparison of the one column that a store has beside the bytes and the hash.
func (s StoredRecord) sameSeq(r Record) string {
	if seq, _ := r.Get("seq").Whole(); seq != s.Seq {
		return "seq"
	}
	return ""
}

// EntryQuery says which entries are asked for. The zero one asks for all.
type EntryQuery struct {
	// From is the lowest id.
	From int64
	// Kind and Run ask for one kind and for one run. Empty: every one.
	Kind, Run string
}

// RunRow is what a [Writer] has to know about a run beside its records. It is a help and no evidence:
// no verdict looks at it.
type RunRow struct {
	ID string
	// Started: the start marker is written. StartedAt is its time.
	Started   bool
	StartedAt int64
	// State is empty while the run is not ended, and then completed, failed or interrupted.
	State   string
	EndedAt int64
	// Beats counts the heartbeats since the last seal at the interval.
	Beats int64
	// Noted: the run has the record that says that a seal could not be made. It has it once.
	Noted bool
}

func (r RunRow) ended() bool { return r.State != "" }

// values goes over a sequence up to its first error, which it keeps.
func values[T any](from iter.Seq2[T, error], failed *error) iter.Seq[T] {
	return func(yield func(T) bool) {
		for value, err := range from {
			if err != nil {
				*failed = err
				return
			}
			if !yield(value) {
				return
			}
		}
	}
}

// some is true when the sequence has a value.
func some[T any](from iter.Seq2[T, error]) (bool, error) {
	for _, err := range from {
		return err == nil, err
	}
	return false, nil
}
