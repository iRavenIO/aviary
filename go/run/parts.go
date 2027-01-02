package run

import (
	"context"
	"io"
	"strings"
	"time"
)

// Clock is where the driver gets the time from.
type Clock interface {
	Now() time.Time
	// After returns a channel that gets one value after d, and a function that gives the timer up.
	After(d time.Duration) (<-chan time.Time, func())
}

// SystemClock is the clock of the machine.
type SystemClock struct{}

// Now implements Clock.
func (SystemClock) Now() time.Time { return time.Now() }

// After implements Clock.
func (SystemClock) After(d time.Duration) (<-chan time.Time, func()) {
	t := time.NewTimer(d)
	return t.C, func() { t.Stop() }
}

// Every method of the interfaces below may be called while another one of the same part still runs: a
// Stop does not wait for the call it interrupts. A method returns soon after its context ends.

// Exit is how the program ended, as the machine reported it.
type Exit struct {
	// Status is the exit status, or 128 and the number of the signal.
	Status int
	Signal string
	Stdout StreamTotal
	Stderr StreamTotal
	// StdoutKept and StderrKept are how many of the first bytes were kept, where that is not all of them. The result is
	// not complete then.
	StdoutKept, StderrKept *int64
}

// NodeWall says whether the rule of the cluster (wall 3) also closes the way to the machine's own node. Most
// networks let a pod reach its own node whatever a rule says, so this does not stop a run.
type NodeWall struct {
	State NodeState
	// Reached names what else answered on that node, such as the API server of a cluster with one node.
	Reached []string
}

// NodeState is what is known of the way to the own node. Any value but these counts as NodeUnknown.
type NodeState string

// The values.
const (
	NodeCovered NodeState = "covered"
	NodeOpen    NodeState = "open"
	NodeUnknown NodeState = "unknown" // it did not answer, and nobody confirmed that somebody listens there
)

// The IDs of the records about the own node. A node of which nothing was known can answer later: that is a second record.
const (
	OwnNodeRecord        = "own-node"
	OwnNodeUnknownRecord = "own-node-unknown"
)

// Text gives what is not covered in plain words, and nothing when all is.
func (w NodeWall) Text() string {
	switch {
	case w.State == NodeOpen && len(w.Reached) > 0:
		return "Wall 3 does not cover the machine's own node. The machine reaches there: " + strings.Join(w.Reached, ", ") + "."
	case w.State == NodeOpen:
		return "Wall 3 does not cover the machine's own node."
	case w.State == NodeCovered:
		return ""
	}
	return "It is not known whether wall 3 covers the machine's own node."
}

// Record gives the record of it.
func (w NodeWall) Record() Record {
	id, state := OwnNodeRecord, w.State
	if state != NodeCovered && state != NodeOpen {
		id, state = OwnNodeUnknownRecord, NodeUnknown
	}
	return Record{ID: id, Kind: "system", Summary: w.Text(), Attrs: map[string]any{"note": "wall", "wall": "node", "state": string(state)}}
}

// Guest is the machine of the run.
type Guest interface {
	// Ready returns when the machine is linked to the keeper and its walls are proven.
	Ready(ctx context.Context) error
	// NodeWall says what is known of wall 3 and the machine's own node, from Ready on. It can get worse.
	NodeWall() NodeWall
	// Put gives an input to the machine, before Start.
	Put(ctx context.Context, name InputName, r io.Reader) error
	// Clone makes the machine clone the files of the run by itself, through the gateway.
	Clone(ctx context.Context, files FilesInput) error
	// Base keeps the files as they are now, for the changes of the result. It comes after every input and before
	// Start, and only when the changes were asked for.
	Base(ctx context.Context) error
	// Start starts the program. Without an error it runs.
	Start(ctx context.Context, p Program) error
	// Wait returns when the program has ended.
	Wait(ctx context.Context) (Exit, error)
	// Stop asks the program and everything else that runs in the machine for this run to end, kills what
	// is left after grace, and returns when no process of the run is left. Nothing starts after it.
	Stop(ctx context.Context, grace time.Duration) error
	// Cut closes the terminal and the execs, and lets them come back when cut is false.
	Cut(ctx context.Context, cut bool) error
	// Collect calls put once for each part of the result that was asked for.
	Collect(ctx context.Context, want ResultRequest, put func(PartName, io.Reader) error) error
	// Lost is closed when the machine is gone and will not come back.
	Lost() <-chan struct{}
	// Close gives the machine up. The guest program then ends everything in it.
	Close(ctx context.Context) error
}

// Gateway is the way out of the machine: the three helpers.
type Gateway interface {
	// Open returns when every helper is there.
	Open(ctx context.Context) error
	// Start gives the helpers the rules. Before it nothing passes.
	Start(ctx context.Context, t Terms) error
	// Secret gives a sealed secret to the injector. It returns an Error with SecretUnreadable when the
	// value does not open.
	Secret(ctx context.Context, name string, s SealedSecret) error
	// Cut stops all traffic in both directions and closes what is open, and lets traffic pass again
	// when cut is false.
	Cut(ctx context.Context, cut bool) error
	// Down is closed when a helper is gone.
	Down() <-chan struct{}
	// Spent is closed when the program asks for one more call to a model than Terms.MaxModelCalls.
	Spent() <-chan struct{}
	// Ceiling is closed when a model gateway lets the run cost no more.
	Ceiling() <-chan struct{}
	// Close ends the helpers and returns when their last records are taken.
	Close(ctx context.Context) error
}

// Record is one thing for the log, in the words of the record contract. The writer of the log adds
// the rest of the envelope.
type Record struct {
	// ID is there for what is written once in a run: the start, the opening, the closing and the end. The driver
	// tries such a record again when its write takes too long, and the first try can still get through. The store
	// writes one record for each ID, and answers a second try only when the first one is over.
	ID      string
	Time    time.Time
	Kind    string
	Outcome string
	Summary string
	Actor   *Actor
	Attrs   map[string]any
}

// Store keeps what must outlive the run: its log, its result, and its inputs until the start.
type Store interface {
	// Record returns when r is safe. It must return within a bounded time of its own.
	Record(ctx context.Context, r Record) error
	// Health gives the reason when the log cannot be written any more, and an empty one when it can be
	// again. Nobody may read it, so the store never waits for a reader; the newest value is what counts.
	Health() <-chan CutReason

	// WriteInput keeps b at the position at. An input that is written again from 0 begins anew.
	WriteInput(ctx context.Context, name InputName, at int64, b []byte) error
	ReadInput(ctx context.Context, name InputName) (io.ReadCloser, error)
	// DropInputs throws away what is kept of every input.
	DropInputs(ctx context.Context) error

	SavePart(ctx context.Context, p PartName, r io.Reader) error
	SaveResult(ctx context.Context, r Result) error
}

// Terms are what a run is held to after its policy was folded.
type Terms struct {
	// MaxMinutes is the limit in force, nil for none.
	MaxMinutes *int
	// MostMinutes is the longest limit that a call can set, nil for the contract's own.
	MostMinutes *int
	// MaxModelCalls is how many calls to a model the run may make, 0 for no limit.
	MaxModelCalls int
	Policies      []PolicyRef
	// Unheld are the keys that a policy forces and that mean nothing in this place. The record says so, so that nobody
	// takes them for held.
	Unheld []string
	// Extend says whether a policy allows a new limit, which is at most MostMinutes. nil: every one.
	Extend func(minutes int) error
	// Settings are all keys of the policy contract that hold for this run.
	Settings map[string]any
}

// Policy folds the policies over a run.
type Policy interface {
	// Fold returns an Error with PolicyRefused, PolicyConflict or NotOffered when the run must not start.
	Fold(ctx context.Context, r Request) (Terms, error)
}

// Limits are the times and sizes of a run that the driver holds.
type Limits struct {
	Prepare   time.Duration // from the creation to the first word of the machine
	Supply    time.Duration // for the inputs and secrets, from waiting on
	Start     time.Duration // for each step of the start
	Files     time.Duration // for each step of the start that moves files: the clone, an input, the base
	StopGrace time.Duration // from the request to end to the kill
	KillWait  time.Duration // from the kill to giving the program up
	Cut       time.Duration // for cutting a run off
	Collect   time.Duration
	Records   time.Duration // for the last records of the gateway
	Close     time.Duration // for each other part at the end
	EndLog    time.Duration // for the last records and the result, when the log cannot be written
	RetryLog  time.Duration // between two tries to write
	Heartbeat time.Duration

	PartBytes    int64 // one part of an upload
	ArchiveBytes int64
	ResultBytes  int64 // all parts of a result
}

// DefaultLimits are the numbers of the contract, and for the rest what seems right until a run on a
// cluster says otherwise.
func DefaultLimits() Limits {
	return Limits{
		Prepare: 10 * time.Minute, Supply: 5 * time.Minute, Start: 10 * time.Minute, Files: 30 * time.Minute,
		StopGrace: 10 * time.Second, KillWait: 5 * time.Second, Cut: 5 * time.Second,
		Collect: 10 * time.Minute, Records: 2 * time.Minute, Close: 15 * time.Second, EndLog: time.Minute, RetryLog: 5 * time.Second,
		Heartbeat: time.Minute,
		PartBytes: 64 << 20, ArchiveBytes: 2 << 30, ResultBytes: 2 << 30,
	}
}

// KeeperGrace is how long a keeper may take to end after it was told to: the grace period of its pod. The files of the
// run come out of the machine in this time and go to the core with the last records. KeeperReserve is what is left
// of it for the message and the way out.
const (
	KeeperGrace   = 20 * time.Minute
	KeeperReserve = 15 * time.Second
)
