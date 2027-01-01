// Package record reads, writes and checks the records of an Aviary log, as docs/record-contract.md
// of the repository fixes them. A log is evidence, so the package follows the contract to the byte:
// it repairs nothing, and it refuses what the contract does not name.
//
// Reading JSON: [Parse] takes one value under the strict rules and refuses every other text.
// [ParsePlain] takes ordinary JSON, for attributes that a program hands in and for a blob with
// attrs_form "raw". [Value] is the tree of both, and [Value.Canonical] writes the canonical bytes.
// The package encoding/json must not read or write a log: it repairs invalid UTF-8, lets the last
// of two equal names win and ignores the case of names.
//
// Making a record: [Event.Make] gives the canonical bytes, the hash that the next record names, and
// the parts that had to move to a blob. [StartAttrs], [HeartbeatAttrs], [EndAttrs],
// [SealUnavailableAttrs] and [Loss] make the attributes of markers, notes and losses.
//
// Checking a log: [Log.Verify] takes the records, the seals, the installation log and the keys, and
// gives the [Verdict] of section 11 of the contract. [ReadExport] reads an export file, and
// [Export.Verify] checks it. The keys in a file are a claim of the file. [Export.Trusted] takes the run
// and the key ids that the caller knows from somewhere else, and is the question for a program that no
// person watches. [NewChain] checks the records alone, one by one, for a caller that cannot give them
// all at once. Its [Result] is no verdict. [Quote] is for a text of a stranger that a person will see.
//
// Signing: [Seal.Sign] and [OpenSeal] make and check a seal. [Sign] and [Open] do the same for every
// other thing that a key may sign. The [Prefix] is one of a closed list, and the caller chooses it from
// what it expects.
//
// A service that is no run logs its own acts with [ServiceEvent]. Its log is checked by the same functions, and
// [Export.TrustedService] is the question for it.
//
// Sending: [Envelope.Check] holds what was sent beside a body against the body.
//
// Writing a log: a [Writer] keeps the log of one sender in a [Store]. Each of its methods is one
// transaction. It gives each event its place in the chain, seals at an interval, at the end of a run and
// after a late record, and keeps the installation log. The store on SQLite is the module go/recordsqlite.
//
// No function panics on any input. Apart from a [Writer], nothing keeps state between calls or reads a
// clock, and a Writer takes its clock from its owner. A [Chain] belongs to one goroutine at a time.
//
// # What it does not do
//
// The marks are the newest sealed heads, kept outside the store. Without them a writer signs a
// history that somebody rewrote behind a seal that he took away.
package record
