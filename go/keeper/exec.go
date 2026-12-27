package keeper

import (
	"context"
	"crypto/sha512"
	"encoding/hex"
	"errors"
	"io"
	"maps"
	"slices"
	"strconv"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// Exec is a program that somebody runs beside the run's own, or a shell.
type Exec struct {
	Argv []string
	Dir  string // empty: the workspace
	// Terminal makes it a shell: input and output are those of a terminal of this size.
	Terminal *link.Size
	Input    io.Reader // nil: none
	// Output and Error get what the program writes. A shell has no Error.
	Output, Error io.Writer

	// Shell says that no program was named: it is recorded as a shell, without arguments.
	Shell bool
	// Environment is beside the one of the run and wins over it. It is not recorded.
	Environment map[string]string
	Limit       time.Duration // 0: none
	// Opened is called when the opening is recorded, and Started when the program runs.
	Opened  func(id string)
	Started func()
	// Ended is told how the program ended, in the words of the record contract, before Exec returns.
	Ended func(why string, exit run.Exit)
}

// process is the machine's side of one Exec.
type process struct {
	answer   chan error    // started, or why not
	exited   chan struct{} // closed with exit set
	exit     link.Exited
	answered bool
	input    chan *link.Stream
	streams  map[string]*output // those that the guest may still open
	out, err *output

	kill sync.Once
	over chan struct{} // closed when Aviary or somebody ends it
	why  string        // the reason in the words of the record contract
	by   *run.Actor
}

func (p *process) end(why string, by *run.Actor) {
	p.kill.Do(func() {
		p.why, p.by = why, by
		close(p.over)
	})
}

// The reasons of an end, section 7.1 of the record contract.
const (
	endExited     = "exited"
	endSignal     = "signal"
	endStopped    = "stopped"
	endTimeLimit  = "time-limit"
	endRunEnded   = "run-ended"
	endLost       = "lost"
	endNotStarted = "not-started"
)

// execs are the programs beside the run's own.
type execs struct {
	mu     sync.Mutex
	all    map[string]*process
	last   int
	closed string         // why no new one is taken: empty, cut or over
	active sync.WaitGroup // those whose closing is not recorded yet
}

var errNoExec = &run.Error{Code: run.WrongState, Message: "The run takes no program beside its own now."}

func (e *execs) begin(p *process) (string, error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.closed != "" {
		return "", errNoExec
	}
	e.last++
	id := "x" + strconv.Itoa(e.last)
	e.all[id] = p
	e.active.Add(1)
	return id, nil
}

func (e *execs) find(id string) *process {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.all[id]
}

// close ends all of them and takes no more until open.
func (e *execs) close(state, why string, by *run.Actor) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.closed != "over" {
		e.closed = state
	}
	for _, p := range e.all {
		p.end(why, by)
	}
}

func (e *execs) open() {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.closed == "cut" {
		e.closed = ""
	}
}

var errNotRecorded = &run.Error{Code: run.LogUnavailable, Message: "It could not be recorded, so it was not done."}

// Exec runs a program for somebody, and returns when it has ended and its closing is recorded. When ctx ends, it
// is killed. It does not start when its opening cannot be recorded.
func (k *Keeper) Exec(ctx context.Context, by run.Actor, e Exec) (run.Exit, error) {
	if r, _ := k.driver.Run(); r.State != run.Running {
		return run.Exit{}, &run.Error{Code: run.WrongState, Message: "The run takes no program beside its own now.", Details: map[string]any{"state": string(r.State)}}
	}
	if err := e.check(); err != nil {
		return run.Exit{}, err
	}
	m := k.machine
	nobody := func(error) {} // a caller who does not read has no part in the log
	p := &process{
		answer: make(chan error, 1), exited: make(chan struct{}), input: make(chan *link.Stream, 1), over: make(chan struct{}),
		streams: map[string]*output{}, out: newOutput(e.Output, nobody), err: newOutput(e.Error, nobody),
	}
	p.streams[link.OutputChannel.Name] = p.out
	act, word := "exec", "Exec"
	if e.Shell {
		act, word = "shell", "Shell"
	}
	if e.Terminal == nil {
		p.streams[link.ErrorChannel.Name] = p.err
	}
	id, err := m.execs.begin(p)
	if err != nil {
		return run.Exit{}, err
	}
	defer m.execs.active.Done()
	defer k.driver.Hold()()
	opened := time.Now()
	attrs := map[string]any{"act": act, "step": "opened", "id": id}
	if act == "exec" {
		attrs["argv"] = e.Argv
	}
	if e.Dir != "" {
		attrs["cwd"] = e.Dir
	}
	if err := k.store.Record(ctx, run.Record{Time: opened, Kind: "process", Outcome: outcomeOK, Summary: word + " opened", Actor: &by, Attrs: attrs}); err != nil {
		return run.Exit{}, errors.Join(errNotRecorded, err)
	}
	if e.Opened != nil {
		e.Opened(id)
	}
	if e.Limit > 0 {
		late := time.AfterFunc(e.Limit, func() { p.end(endTimeLimit, &run.Actor{Kind: "system", VouchedBy: "cluster"}) })
		defer late.Stop()
	}

	in := &counting{sum: sha512.New384()}
	why, who, failure := m.follow(ctx, id, p, e, in, by)
	exit := run.Exit{Stdout: p.out.total(), Stderr: p.err.total()}
	if why == endExited || why == endSignal {
		exit.Status, exit.Signal = statusOf(p.exit)
	}
	closed := closing(act, id, why, exit, time.Since(opened))
	closed["stdinBytes"] = in.n.Load()
	if n, digest := in.total(); n > 0 {
		closed["stdinBytes"], closed["stdinDigest"] = n, digest
	}
	outcome := outcomeOK
	if why == endLost || why == endNotStarted {
		outcome = outcomeError
	}
	s, err := savedOf(run.Record{Time: time.Now(), Kind: "process", Outcome: outcome, Summary: word + " closed", Actor: who, Attrs: closed})
	if err != nil {
		k.store.observe(s, err)
	} else {
		// The end of the run cannot stand in the log without it, also when the spool is full now.
		k.store.owe(closedID+id, s)
	}
	if e.Ended != nil {
		e.Ended(why, exit)
	}
	return exit, failure
}

func (e Exec) check() error {
	bad := func(s string) bool { return !utf8.ValidString(s) }
	if len(e.Argv) == 0 || slices.ContainsFunc(e.Argv, bad) || bad(e.Dir) {
		return &run.Error{Code: run.InvalidRequest, Message: "A program needs its arguments, in UTF-8."}
	}
	return nil
}

// closing gives the attributes of a closing. What only the guest program said is named in fromGuest.
func closing(act, id, why string, exit run.Exit, lasted time.Duration) map[string]any {
	attrs := map[string]any{
		"act": act, "step": "closed", "id": id, "reason": why, "durationMs": lasted.Milliseconds(),
		"bodies": "policy-off", "stdoutBytes": exit.Stdout.Bytes,
	}
	switch why {
	case endExited:
		attrs["exit"], attrs["fromGuest"] = exit.Status, []string{"exit", "reason"}
	case endSignal:
		attrs["signal"], attrs["fromGuest"] = exit.Signal, []string{"reason", "signal"}
	}
	if exit.Stdout.Bytes > 0 && exit.Stdout.Digest != "" {
		attrs["stdoutDigest"] = exit.Stdout.Digest
	}
	if act == "exec" {
		attrs["stderrBytes"] = exit.Stderr.Bytes
		if exit.Stderr.Bytes > 0 && exit.Stderr.Digest != "" {
			attrs["stderrDigest"] = exit.Stderr.Digest
		}
	}
	return attrs
}

// follow starts the program and waits for its end. It gives the reason, who caused it, and a fault for the caller.
func (m *machine) follow(ctx context.Context, id string, p *process, e Exec, in *counting, by run.Actor) (string, *run.Actor, error) {
	msg := link.Start{ID: id, Argv: e.Argv, Dir: e.Dir, Input: e.Input != nil || e.Terminal != nil, Terminal: e.Terminal}
	if msg.Dir == "" {
		msg.Dir = DefaultDir
	}
	env := m.environment()
	maps.Copy(env, e.Environment)
	for _, name := range slices.Sorted(maps.Keys(env)) {
		msg.Env = append(msg.Env, name+"="+env[name])
	}
	if err := m.send(msg); err != nil {
		return endLost, nil, err
	}
	stop := func() {
		if m.send(link.Signal{ID: id, Signal: "SIGKILL"}) != nil {
			return
		}
		select {
		case <-p.exited:
		case <-m.lost:
		case <-time.After(drainWait):
		}
	}
	ended := func() (string, *run.Actor, error) {
		return p.why, p.by, &run.Error{Code: run.WrongState, Message: "The program was ended by Aviary."}
	}
	select {
	case err := <-p.answer:
		if err != nil {
			return endNotStarted, nil, err
		}
	case <-m.lost:
		return endLost, nil, ErrGuest
	case <-p.over:
		stop()
		return ended()
	case <-ctx.Done():
		stop()
		return endStopped, &by, ctx.Err()
	}
	if e.Started != nil {
		e.Started()
	}
	if msg.Input {
		go m.feed(ctx, p, e.Input, in)
	}
	select {
	case <-p.exited:
		p.drain(m.lost)
		if p.exit.Signal != 0 {
			return endSignal, nil, nil
		}
		return endExited, nil, nil
	case <-m.lost:
		return endLost, nil, ErrGuest
	case <-p.over:
		stop()
		return ended()
	case <-ctx.Done():
		stop()
		return endStopped, &by, ctx.Err()
	}
}

// drain gives the last output a short time.
func (p *process) drain(lost <-chan struct{}) {
	late := time.After(drainWait)
	for _, o := range p.streams {
		select {
		case <-o.ended:
		case <-lost:
			return
		case <-late:
			return
		}
	}
}

// feed gives the input to the program and counts what went.
func (m *machine) feed(ctx context.Context, p *process, from io.Reader, in *counting) {
	var s *link.Stream
	select {
	case s = <-p.input:
	case <-p.exited:
		return
	case <-m.lost:
		return
	case <-ctx.Done():
		return
	}
	if from != nil {
		_, _ = io.Copy(io.MultiWriter(s, in), from)
	}
	_ = s.CloseWrite()
	if c, ok := from.(io.Closer); ok {
		_ = c.Close() // the program takes no more
	}
}

// counting measures an input. The reader may still give more while the closing is written: total holds it.
type counting struct {
	mu  sync.Mutex
	sum interface {
		Sum([]byte) []byte
		io.Writer
	}
	n      atomic.Int64
	closed bool
}

func (c *counting) Write(b []byte) (int, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.closed {
		return 0, io.ErrClosedPipe
	}
	c.n.Add(int64(len(b)))
	return c.sum.Write(b)
}

func (c *counting) total() (int64, string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.closed = true
	return c.n.Load(), "sha384:" + hex.EncodeToString(c.sum.Sum(nil))
}

func statusOf(e link.Exited) (int, string) {
	if e.Signal != 0 {
		return 128 + e.Signal, signalName(e.Signal)
	}
	return e.Status, ""
}
