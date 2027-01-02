package keeper

import (
	"bytes"
	"context"
	"errors"
	"io"
	"strings"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/run"
)

const (
	// keptOutput is `limits.output_buffer_bytes`: what the keeper keeps of each output for who attaches or is slow.
	keptOutput = 256 << 10
	// keptEnded is how long that of an exec that has ended is kept, and lastEnded how many ended ones are known at most.
	keptEnded = 10 * time.Minute
	lastEnded = 64
)

// live is a program that clients can look at: an exec, a shell, or the run's own program.
type live struct {
	owner           run.Actor
	takes, terminal bool // it has an open input, or a terminal

	touch func() // is told of each output: a session is not idle then
	// starting is called before the program starts. Only the run's own program has one.
	starting func(context.Context) error
	// sent is called after input with a whole line. Only the run's own program has one.
	sent func()

	gate chan struct{} // held by the one who gives input
	in   *io.PipeWriter
	from *io.PipeReader // what the program reads; closed when it takes no more

	mu       sync.Mutex
	about    run.Exec
	out      [3]tail       // by the number of the stream; 0 is not used
	given    int64         // bytes of input that the program got
	unsent   bool          // a line of the terminal is half written
	attached bool          // the owner had a stream
	dropped  bool          // nobody can find it any more, so nothing of it is kept
	changed  chan struct{} // closed with each change
	done     bool
}

// tail is the newest part of an output. from and to are positions.
type tail struct {
	b        []byte
	from, to int64
}

func (t *tail) add(b []byte) {
	t.b, t.to = append(t.b, b...), t.to+int64(len(b))
	if len(t.b) > 2*keptOutput { // so that not every write moves all of it
		t.cut()
	}
}

// cut leaves what is kept for sure.
func (t *tail) cut() {
	if over := len(t.b) - keptOutput; over > 0 {
		t.b, t.from = append([]byte(nil), t.b[over:]...), t.from+int64(over)
	}
}

func newLive(about run.Exec, owner run.Actor, takes, terminal bool) *live {
	l := &live{about: about, owner: owner, takes: takes, terminal: terminal, gate: make(chan struct{}, 1), changed: make(chan struct{})}
	l.from, l.in = io.Pipe()
	return l
}

func (l *live) id() string { return l.exec().ID }

// change runs f under the lock and wakes who looks.
func (l *live) change(f func()) {
	l.mu.Lock()
	defer l.mu.Unlock()
	f()
	close(l.changed)
	l.changed = make(chan struct{})
}

// liveOutput is the writer for one stream. It never fails and never waits for a client.
type liveOutput struct {
	l *live
	n int
}

func (o liveOutput) Write(b []byte) (int, error) {
	o.l.change(func() {
		if !o.l.dropped {
			o.l.out[o.n].add(b)
		}
	})
	if o.l.touch != nil {
		o.l.touch()
	}
	return len(b), nil
}

// finish says once how the program ended.
func (l *live) finish(why string, exit run.Exit) {
	l.mu.Lock()
	done := l.done
	l.mu.Unlock()
	if done {
		return
	}
	end := run.ExecEnd{Reason: strings.ReplaceAll(why, "-", "_"), Stdout: &exit.Stdout}
	if !l.terminal {
		end.Stderr = &exit.Stderr
	}
	switch why {
	case endExited:
		end.ExitStatus = &exit.Status
	case endSignal:
		end.Signal = exit.Signal
	}
	l.change(func() {
		l.done, l.about.State, l.about.ClosedAt, l.about.End = true, "closed", run.Time{Time: time.Now().UTC().Truncate(time.Millisecond)}, &end
	})
}

func (l *live) exec() run.Exec {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.about
}

func (l *live) over() bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.done
}

// forget gives back what is kept of the output.
func (l *live) forget() {
	l.change(func() {
		for i := range l.out {
			l.out[i].b, l.out[i].from = nil, l.out[i].to
		}
	})
}

// drop gives back all that can be large, also what the guest still sends. The machine keeps its small entry of the
// program, since a late message about it is no fault.
func (l *live) drop() {
	l.forget()
	l.change(func() { l.about.Argv, l.dropped = nil, true })
}

var errNoInput = errors.New("keeper: the program takes no input any more")

// give hands input to the program, after that of everybody who came before, and returns when the program has it.
func (l *live) give(ctx context.Context, b []byte, last bool) error {
	select {
	case l.gate <- struct{}{}:
		defer func() { <-l.gate }()
	case <-ctx.Done():
		return ctx.Err()
	}
	if last {
		return l.in.Close()
	}
	if l.terminal && changesLine(b) { // before the program has it, so that a control sees no moment between
		end := b[len(b)-1]
		l.change(func() { l.unsent = end != '\r' && end != '\n' })
	}
	if l.sent != nil && bytes.ContainsAny(b, "\r\n") {
		l.sent()
	}
	if _, err := l.in.Write(b); err != nil {
		return errNoInput
	}
	l.change(func() { l.given += int64(len(b)) })
	return nil
}

// typed hands the program keys that no person typed. keys is asked when nobody else can type and no line is half written.
func (l *live) typed(ctx context.Context, keys func() ([][]byte, error)) error {
	select {
	case l.gate <- struct{}{}:
		defer func() { <-l.gate }()
	case <-ctx.Done():
		return later("Somebody is typing into the terminal.")
	}
	l.mu.Lock()
	unsent := l.unsent
	l.mu.Unlock()
	if unsent {
		return later("A line in the terminal is half written. Send or delete it first.")
	}
	all, err := keys()
	if err != nil {
		return err
	}
	for i, b := range all {
		if i > 0 {
			time.Sleep(keyWait)
		}
		if _, err := l.in.Write(b); err != nil {
			return later("The program takes no keys any more.")
		}
	}
	return nil
}
