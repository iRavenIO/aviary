package run

import (
	"context"
	"crypto/sha512"
	"errors"
	"fmt"
	"io"
	"strings"
	"sync"
	"time"
)

// reasons gives the reason of an end for its cause.
var reasons = map[Cause]EndReason{
	Exited: EndExited, Stopped: EndStopped, TimeLimit: EndTimeLimit, ModelCalls: EndModelCalls, ModelCeiling: EndModelCeiling, Idle: EndIdle, KeeperLost: EndKeeperLost,
	NotSupplied: EndNotSupplied, StartFailed: EndNotStarted, MachineLost: EndMachineLost,
}

// reason gives the reason of an end. A task that ended by itself with the status that its request names waits for a
// person. That is the program's own word, so it changes nothing else.
func (d *Driver) reason(why Cause) EndReason {
	paused := d.cfg.Request.PausedStatus
	if why == Exited && paused != 0 && d.exit != nil && d.exit.Signal == "" && d.exit.Status == paused {
		return EndPaused
	}
	return reasons[why]
}

// endedBy returns the actor of an end: who stopped the run, or Aviary for a rule of its own. A program
// that ended by itself has none.
func (d *Driver) endedBy(why Cause) *Actor {
	switch why {
	case Stopped:
		d.mu.Lock()
		defer d.mu.Unlock()
		return d.stoppedBy
	case Exited, StartFailed, MachineLost:
		return nil
	}
	return &Actor{Kind: "system", VouchedBy: d.cfg.Run.CreatedBy.VouchedBy}
}

// EndedBy says who ends the run, from the moment on in which the guest is told to stop. Nil: the program ended by
// itself, or the run goes on.
func (d *Driver) EndedBy() *Actor {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.ender
}

// abandon ends a run whose program never ran as far as anybody knows. The state changes last, when the
// machine and the gateway are closed.
func (d *Driver) abandon(ctx context.Context, why Cause, failure *Failure) (Run, error) {
	r, _ := d.Run()
	to, ok := Next(r.State, why)
	if !ok {
		panic(fmt.Sprintf("run: no move from %s on %s", r.State, why))
	}
	problems := []error{d.trouble}
	if d.launched && why != MachineLost {
		// The start was asked for and its answer never came, so the program can run.
		problems = append(problems, d.endProgram(ctx, 0))
	}
	problems = append(problems, d.closeGateway(ctx))
	if d.opened {
		problems = append(problems, d.insist(ctx, func(ctx context.Context) error { return d.recordExit(ctx, why, d.endedBy(why)) }))
	}
	if d.marked {
		problems = append(problems, d.recordEnd(ctx, why, to, failure))
	}
	problems = append(problems, d.closeRest(ctx))
	reason := why
	if to == Failed && why == KeeperLost {
		reason = StartFailed // the contract keeps keeper_lost for runs that were interrupted
	}
	d.settle(why, reason, failure)
	last, _ := d.Run()
	return last, errors.Join(problems...)
}

// end takes a run whose program ran through ending. The order: the program, the network, the result,
// the log, the machine. So nothing runs or passes while the result is collected, and the last records
// of the network stand before the end marker.
func (d *Driver) end(ctx context.Context, why Cause) (Run, error) {
	var problems []error
	ownEnd := d.exit != nil // the program ended before the run was ended
	lost := func() bool { return isClosed(d.cfg.Guest.Lost()) }
	if why != MachineLost {
		why = d.startEnding(why)
		if !lost() {
			by := d.endedBy(why)
			d.mu.Lock()
			d.ender = by
			d.mu.Unlock()
			grace := d.cfg.Limits.StopGrace
			if why == Exited {
				grace = 0 // what the program left behind must not change the files that are collected
			}
			problems = append(problems, d.endProgram(ctx, grace))
			if d.cfg.Copy != nil && !lost() {
				problems = append(problems, d.finish(ctx, d.cfg.Limits.Collect, func(ctx context.Context) error { return d.cfg.Copy(ctx, true) }))
			}
		}
	}
	problems = append(problems, d.closeGateway(ctx))

	result := Result{RunID: d.cfg.Run.ID, FromMachine: true, Parts: []ResultPart{}}
	if !lost() {
		parts, err := d.collect(ctx)
		if parts != nil {
			result.Parts = parts
		}
		result.Complete = err == nil && d.exit != nil && d.exit.StdoutKept == nil && d.exit.StderrKept == nil
		if err != nil {
			problems = append(problems, fmt.Errorf("collect: %w", err))
		}
	}
	if d.cfg.Keep != nil {
		end := why
		if lost() {
			end = MachineLost
		}
		if err := d.finish(ctx, d.cfg.Limits.Collect, func(ctx context.Context) error { return d.cfg.Keep(ctx, end) }); err != nil {
			problems = append(problems, fmt.Errorf("state: %w", err))
		}
	}
	result.CollectedAt = timeOf(d.cfg.Clock.Now())
	if d.exit != nil {
		status := d.exit.Status
		result.ExitStatus = &status
	}

	// The machine can be lost until here. Then there is no whole result, whatever the run was ended for.
	final := why
	last := CollectedCut
	switch {
	case lost():
		final, last = MachineLost, MachineLost
	case why == Exited:
		last = Collected
	}
	r, _ := d.Run()
	to, _ := Next(r.State, last)
	if !d.exitLogged {
		problems = append(problems, d.insist(ctx, func(ctx context.Context) error {
			if ownEnd {
				return d.recordExit(ctx, Exited, nil)
			}
			return d.recordExit(ctx, final, d.endedBy(final))
		}))
	}
	problems = append(problems, d.insist(ctx, func(ctx context.Context) error { return d.cfg.Store.SaveResult(ctx, result) }))
	var failure *Failure
	if to == Failed {
		failure = &Failure{Code: "machine_lost", Message: "The machine was lost. Work since the last collected result is gone."}
	}
	problems = append(problems, d.recordEnd(ctx, final, to, failure))
	problems = append(problems, d.closeRest(ctx))
	d.settle(last, final, failure)
	done, _ := d.Run()
	return done, errors.Join(problems...)
}

// startEnding moves to ending. A Stop that was taken until this moment is the reason, whatever why says:
// whoever asked was told so. From here on a Stop changes nothing any more.
func (d *Driver) startEnding(why Cause) Cause {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.stoppedBy != nil {
		why = Stopped
	}
	d.moveLocked(why, nil)
	return why
}

// settle makes the last move of a run.
func (d *Driver) settle(on, why Cause, failure *Failure) {
	d.move(on, func(r *Run) {
		r.EndedAt = r.StateSince
		r.End = &End{Reason: d.reason(why)}
		if d.exit != nil {
			status := d.exit.Status
			r.End.ExitStatus, r.End.Signal = &status, d.exit.Signal
		}
		if r.State == Failed {
			r.Failure = failure
		}
	})
}

// endProgram ends everything in the machine, and learns how the program ended if it can.
func (d *Driver) endProgram(ctx context.Context, grace time.Duration) error {
	err := d.finish(ctx, grace+d.cfg.Limits.KillWait, func(ctx context.Context) error { return d.cfg.Guest.Stop(ctx, grace) })
	if d.exit == nil {
		exits := make(chan Exit, 1)
		waited := d.finish(ctx, d.cfg.Limits.KillWait, func(ctx context.Context) error {
			e, err := d.cfg.Guest.Wait(ctx)
			if err == nil {
				exits <- e
			}
			return err
		})
		if waited == nil {
			e := <-exits
			d.exit = &e
		}
	}
	if err != nil && !isClosed(d.cfg.Guest.Lost()) {
		return fmt.Errorf("the end of the program: %w", err)
	}
	return nil
}

func (d *Driver) closeGateway(ctx context.Context) error {
	if err := d.finish(ctx, d.cfg.Limits.Records, d.cfg.Gateway.Close); err != nil {
		return fmt.Errorf("the last records of the gateway: %w", err)
	}
	return nil
}

func (d *Driver) closeRest(ctx context.Context) error {
	var problems []error
	if err := d.finish(ctx, d.cfg.Limits.Close, d.cfg.Store.DropInputs); err != nil {
		problems = append(problems, fmt.Errorf("the inputs: %w", err))
	}
	if err := d.finish(ctx, d.cfg.Limits.Close, d.cfg.Guest.Close); err != nil && !isClosed(d.cfg.Guest.Lost()) {
		problems = append(problems, fmt.Errorf("the machine: %w", err))
	}
	return errors.Join(problems...)
}

// insist tries op again until the time for the last records is over. That time is one for all of them.
func (d *Driver) insist(ctx context.Context, op func(context.Context) error) error {
	if d.logUntil.IsZero() {
		d.logUntil = d.cfg.Clock.Now().Add(d.cfg.Limits.EndLog)
	}
	for {
		err := d.finish(ctx, d.cfg.Limits.RetryLog, op)
		if err == nil {
			return nil
		}
		if !d.cfg.Clock.Now().Add(d.cfg.Limits.RetryLog).Before(d.logUntil) {
			return fmt.Errorf("the end of the log: %w", err)
		}
		wait, _ := d.cfg.Clock.After(d.cfg.Limits.RetryLog)
		<-wait
	}
}

// recordExit writes the closing of the program.
func (d *Driver) recordExit(ctx context.Context, why Cause, by *Actor) error {
	attrs := map[string]any{"act": "exec", "step": "closed", "id": mainExec, "bodies": "policy-off"} // no policy keeps bodies yet
	outcome := "ok"
	now := d.cfg.Clock.Now()
	switch why {
	case Exited:
		attrs["reason"] = "exited"
		if d.exit.Signal != "" {
			attrs["reason"], attrs["signal"] = "signal", d.exit.Signal
			attrs["fromGuest"] = []string{"reason", "signal"}
		} else {
			attrs["exit"] = d.exit.Status
			attrs["fromGuest"] = []string{"exit", "reason"}
		}
	case StartFailed:
		attrs["reason"], outcome = "not-started", "error"
	case MachineLost:
		attrs["reason"], outcome = "lost", "error"
	default:
		attrs["reason"] = "run-ended"
	}
	attrs["durationMs"] = now.Sub(d.openedAt).Milliseconds()
	if d.exit != nil {
		for name, t := range map[string]StreamTotal{"stdout": d.exit.Stdout, "stderr": d.exit.Stderr} {
			attrs[name+"Bytes"] = t.Bytes
			if t.Digest != "" {
				attrs[name+"Digest"] = t.Digest
			}
		}
	}
	if d.exit != nil {
		// Beside the whole count and the digest over all of it: what is stored is only the beginning.
		for name, kept := range map[string]*int64{"stdoutKept": d.exit.StdoutKept, "stderrKept": d.exit.StderrKept} {
			if kept != nil {
				attrs[name], attrs["cut"] = *kept, true
			}
		}
	}
	return d.record(ctx, Record{ID: "closed", Time: now, Kind: "process", Outcome: outcome, Summary: "Exec closed", Actor: by, Attrs: attrs})
}

// recordEnd writes the end marker.
func (d *Driver) recordEnd(ctx context.Context, why Cause, to State, failure *Failure) error {
	reason, text := d.reason(why), endText(why)
	if reason == EndPaused {
		text = "Run ended: its program waits for a person"
	}
	if to == Failed && why == KeeperLost {
		reason = EndNotStarted // as in abandon
	}
	// The record contract has the reasons of the run API with a hyphen.
	attrs := map[string]any{"marker": "end", "state": string(to), "reason": strings.ReplaceAll(string(reason), "_", "-")}
	by := d.endedBy(why)
	if why == ModelCalls {
		attrs["modelCallLimit"] = d.calls
	}
	if failure != nil { // the place shows only a general word for it, and only for as long as it has the run
		attrs["failure"], attrs["failureText"] = string(failure.Code), failure.Message
	}
	return d.insist(ctx, func(ctx context.Context) error {
		return d.record(ctx, Record{ID: "end", Kind: "lifecycle", Outcome: "ok", Summary: text, Actor: by, Attrs: attrs})
	})
}

// endText says for a person why the run ended.
func endText(why Cause) string {
	if t := map[Cause]string{
		Stopped: "somebody stopped it", TimeLimit: "its time was over", ModelCalls: "it made all the model calls that it may", ModelCeiling: "the model gateway lets it cost no more", Idle: "nobody used it",
		KeeperLost: "a part of its keeper was lost", MachineLost: "its machine was lost",
		StartFailed: "its program did not start", NotSupplied: "files or secrets did not come in time",
	}[why]; t != "" {
		return "Run ended: " + t
	}
	return "Run ended"
}

var (
	errPart     = errors.New("run: the machine sent a part that was not asked for")
	errTooLarge = errors.New("run: the result is larger than its limit")
)

// Wanted is the result that a request asks for. Whoever gives files, or goes on with those of an earlier run, gets the
// changes, unless he says no.
func Wanted(r Request) ResultRequest {
	want := ResultRequest{Changes: new(bool)}
	if r.Results != nil {
		want.Outputs = r.Results.Outputs
	}
	if r.Results != nil && r.Results.Changes != nil {
		*want.Changes = *r.Results.Changes
	} else {
		*want.Changes = r.Inputs != nil && r.Inputs.Files != nil || r.Resumes != "" || r.copies()
	}
	return want
}

// collect takes the result out of the machine. What it returns is what is stored, also with an error.
func (d *Driver) collect(ctx context.Context) ([]ResultPart, error) {
	want := Wanted(d.cfg.Request)
	if !*want.Changes && len(want.Outputs) == 0 {
		return nil, nil
	}
	allowed := map[PartName]bool{PartPatch: *want.Changes, PartChanges: *want.Changes, PartOutputs: len(want.Outputs) > 0}
	var (
		mu    sync.Mutex
		over  bool
		parts []ResultPart
		left  = d.cfg.Limits.ResultBytes
	)
	put := func(name PartName, r io.Reader) error {
		mu.Lock()
		ok := allowed[name] && !over
		delete(allowed, name) // each part comes once
		budget := left
		mu.Unlock()
		if !ok {
			return errPart
		}
		m := &meter{r: r, left: budget}
		if err := d.cfg.Store.SavePart(ctx, name, m); err != nil {
			return err
		}
		// A store that stopped reading early did not keep the whole part.
		if !m.ended {
			return errors.New("run: a part of the result was not read to its end")
		}
		mu.Lock()
		defer mu.Unlock()
		if over {
			return errPart
		}
		if left -= m.n; left < 0 { // two parts at the same time
			return errTooLarge
		}
		parts = append(parts, ResultPart{Part: name, Bytes: m.n, Digest: digestText(m.sum.Sum(nil))})
		return nil
	}
	err := d.finish(ctx, d.cfg.Limits.Collect, func(ctx context.Context) error { return d.cfg.Guest.Collect(ctx, want, put) })
	mu.Lock()
	defer mu.Unlock()
	over = true
	return parts, err
}

// meter counts and hashes what goes through it, and refuses more than left bytes.
type meter struct {
	r     io.Reader
	left  int64
	n     int64
	ended bool
	sum   interface {
		io.Writer
		Sum([]byte) []byte
	}
}

func (m *meter) Read(b []byte) (int, error) {
	if m.sum == nil {
		m.sum = sha512.New384()
	}
	n, err := m.r.Read(b)
	if int64(n) > m.left {
		return 0, errTooLarge
	}
	m.left -= int64(n)
	m.n += int64(n)
	_, _ = m.sum.Write(b[:n])
	m.ended = err == io.EOF
	return n, err
}
