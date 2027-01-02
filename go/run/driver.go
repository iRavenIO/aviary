package run

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Config is what a driver needs.
type Config struct {
	Clock   Clock
	Guest   Guest
	Gateway Gateway
	Store   Store
	Policy  Policy
	Limits  Limits
	// Request and Run are what createRun was given and what it answered.
	Request Request
	Run     Run
	// Notes gives what else the log must say right after the start marker. Nil is nothing.
	Notes func() []Record
	// Prepared is when the place had everything for the keeper ready, and Greeted when the machine first answered. Zero
	// and nil: nobody says so. They are for the times of the start in the log.
	Prepared time.Time
	Greeted  func() time.Time
	// Given says that the keeper takes the values of secrets and no client sends them: a secret with a source is
	// held from the start. Without it such a secret is refused.
	Given bool
	// GiveRoot lets the run's own program start as root. It is set only where the place grants it, and the driver
	// records the grant before it calls it. Nil is no root.
	GiveRoot func()
	// Restore puts the saved state that the request names into the machine, before the other inputs. Nil: the driver refuses
	// such a request.
	Restore func(ctx context.Context) error
	// Copy keeps the folder of the run the same as one of the person. It is called before the first program, which waits for
	// the files, and with last once its end is known, before the gateway closes. Nil is no such folder.
	Copy func(ctx context.Context, last bool) error
	// Keep saves the state of a run whose program was started, after its result. why is what the run ends for; the machine
	// is gone when it is MachineLost. Nil keeps none. What it gives back is a fault of the log alone.
	Keep func(ctx context.Context, why Cause) error
	// Agents says that the guest starts a coding agent by its name, and not only a command.
	Agents bool
}

// Driver takes one run of a command from preparing to its end. Drive does the work in one goroutine;
// every other method can be called from any goroutine at any time.
type Driver struct {
	cfg Config
	in  *intake

	stop     chan struct{} // closed by the first Stop
	extendMu sync.Mutex    // one Extend at a time

	mu        sync.Mutex
	run       Run
	stoppedBy *Actor
	ender     *Actor // for EndedBy
	most      int    // the longest limit a call can set; 0 before the policy is folded
	extend    func(minutes int) error
	calls     int // the most calls to a model, 0 for no limit
	holds     int // open streams and execs
	lastUse   time.Time
	changed   chan struct{} // closed and made anew at each change
	started   bool
	// These belong to Drive.
	marked     bool  // the start marker was tried, so the log can hold it
	opened     bool  // the opening of the program was tried
	launched   bool  // the program was asked to start
	exitLogged bool  // the closing of the program is in the log
	trouble    error // why the run did not start, for the keeper's own output
	exit       *Exit
	openedAt   time.Time
	// When the helpers were there, the walls were proven and the machine had its files.
	gatewayAt, provenAt, filesAt time.Time
	logUntil                     time.Time // the end of the time for the last records
}

// New makes a driver. It refuses what this driver cannot do yet, so that nothing is dropped in silence.
func New(cfg Config) (*Driver, error) {
	if cfg.Clock == nil || cfg.Guest == nil || cfg.Gateway == nil || cfg.Store == nil || cfg.Policy == nil {
		return nil, errors.New("run: a part of the driver is missing")
	}
	if cfg.Run.State != Preparing {
		return nil, refuse(WrongState, map[string]any{"state": string(cfg.Run.State)}, "A driver begins with a run that is being prepared.")
	}
	if err := drivable(cfg.Request, cfg.Given, cfg.Agents, cfg.Restore != nil); err != nil {
		return nil, err
	}
	if in := cfg.Request.Inputs; in != nil {
		if err := checkInputs(in, PlaceLimits{ArchiveBytes: cfg.Limits.ArchiveBytes}); err != nil {
			return nil, err
		}
	}
	return &Driver{
		cfg: cfg, in: newIntake(cfg.Request), run: cfg.Run,
		stop: make(chan struct{}), changed: make(chan struct{}), lastUse: cfg.Clock.Now(),
	}, nil
}

func drivable(r Request, given, agents, restores bool) error {
	switch {
	case r.Program.Kind != KindCommand && !agents:
		return notOffered("program.kind", "This driver runs commands only.")
	case r.Resumes != "" && !restores:
		return notOffered("resumes", "This driver does not go on from a saved state.")
	case r.Resumes != "" && r.Inputs != nil && r.Inputs.Files != nil:
		return notOffered("inputs.files", "A run that goes on takes its files from the saved state.")
	case r.copies() && (r.Resumes != "" || r.Inputs != nil && r.Inputs.Files != nil):
		return notOffered("line.channels", "A run with a live copy of a folder takes its files from there alone.")
	case !given && slices.ContainsFunc(r.Secrets, func(s SecretRequest) bool { return s.Source != nil }):
		return notOffered("secrets", "This driver takes no Kubernetes Secret. Send the value sealed.")
	case r.Inputs != nil && r.Inputs.Environment != nil && r.Inputs.Environment.KubernetesSecret != nil:
		return notOffered("inputs.environment", "This driver takes no Kubernetes Secret. Upload the text.")
	}
	return nil
}

// Run returns the run as it is now, and a channel that is closed at the next change.
func (d *Driver) Run() (Run, <-chan struct{}) {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.run, d.changed
}

// Supplied is true from the moment on in which everything that the request named is there.
func (d *Driver) Supplied() bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.in.complete()
}

// Stop ends the run. It wins over everything else that happens at the same time, it needs no log, and
// it is carried out also when ctx ends. It returns when the run is ending or has ended.
func (d *Driver) Stop(ctx context.Context, by Actor) Run {
	d.mu.Lock()
	if d.stoppedBy == nil && d.run.State != Ending && !d.run.State.Ended() {
		d.stoppedBy = &by
		close(d.stop)
	}
	d.mu.Unlock()
	for {
		r, changed := d.Run()
		if r.State == Ending || r.State.Ended() {
			return r
		}
		select {
		case <-changed:
		case <-ctx.Done():
			return r
		}
	}
}

// Extend sets the whole new limit in minutes, counted from the start.
func (d *Driver) Extend(ctx context.Context, by Actor, minutes int) (Run, error) {
	if minutes < 1 || minutes > maxMinutes {
		return Run{}, badMember("max_minutes", "the number is out of range")
	}
	d.extendMu.Lock()
	defer d.extendMu.Unlock()
	d.mu.Lock()
	r, most, allowed := d.run, d.most, d.extend
	err := d.needLocked(Starting, Running, StateCutOff)
	d.mu.Unlock()
	switch {
	case err != nil:
		return Run{}, err
	case most == 0:
		return Run{}, refuse(Unavailable, nil, "The policy is not folded yet.")
	case r.MaxMinutes != nil && *r.MaxMinutes == minutes:
		return r, nil
	case r.MaxMinutes == nil || minutes < *r.MaxMinutes:
		// No limit is the longest there is.
		return Run{}, refuse(LimitNotLonger, nil, "The new limit is shorter than the present one.")
	}
	rec := Record{
		Kind: "system", Outcome: "ok", Summary: "Time limit changed", Actor: &by,
		Attrs: map[string]any{"note": "control", "control": "extend", "value": strconv.Itoa(minutes)},
	}
	against := error(nil)
	if minutes > most {
		against = refuse(PolicyRefused, map[string]any{"key": "run.maxMinutes"}, "The policy does not allow a limit that long.")
	} else if allowed != nil {
		against = allowed(minutes)
	}
	if against != nil {
		rec.Outcome = "blocked"
		// The refusal stands also when it cannot be recorded: the log is cut off then, and the run with it.
		_ = d.record(ctx, rec)
		return Run{}, against
	}
	if err := d.record(ctx, rec); err != nil {
		return Run{}, refuse(LogUnavailable, nil, "The change could not be recorded, so it was not made.")
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if err := d.needLocked(Starting, Running, StateCutOff); err != nil {
		return Run{}, err
	}
	d.run.MaxMinutes = &minutes
	d.changedLocked()
	return d.run, nil
}

// maxMinutes is the longest limit the contract knows.
const maxMinutes = 1440

// Hold says that an exec or a stream is open, so the session is not idle until release is called.
func (d *Driver) Hold() (release func()) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.holds++
	return sync.OnceFunc(func() {
		d.mu.Lock()
		defer d.mu.Unlock()
		d.holds--
		d.lastUse = d.cfg.Clock.Now()
		d.changedLocked()
	})
}

// Standby says that the program stands still, or with nil that it goes on. It says whether that could be: only a run that is running
// stands still. The session is not idle meanwhile.
func (d *Driver) Standby(s *Standby) bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	if s != nil && d.run.State != Running || (s == nil) == (d.run.Standby == nil) {
		return false
	}
	d.run.Standby = s
	d.lastUse = d.cfg.Clock.Now()
	d.changedLocked()
	return true
}

// Touch says that a program wrote something, so the session is not idle now.
func (d *Driver) Touch() {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.lastUse = d.cfg.Clock.Now()
}

func (d *Driver) needLocked(states ...State) error {
	if slices.Contains(states, d.run.State) {
		return nil
	}
	return refuse(WrongState, map[string]any{"state": string(d.run.State)}, "The run is not in a state that allows this.")
}

func (d *Driver) changedLocked() {
	close(d.changed)
	d.changed = make(chan struct{})
}

// move changes the state. A move that is not in the table is a fault of this package: the keeper then
// ends, its link breaks, and the guest ends the program.
func (d *Driver) move(on Cause, also func(*Run)) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.moveLocked(on, also)
}

func (d *Driver) moveLocked(on Cause, also func(*Run)) {
	to, ok := Next(d.run.State, on)
	if !ok {
		panic(fmt.Sprintf("run: no move from %s on %s", d.run.State, on))
	}
	d.run.State, d.run.StateSince = to, timeOf(d.cfg.Clock.Now())
	d.run.WaitingFor, d.run.CutOff, d.run.Standby = nil, nil, nil
	if also != nil {
		also(&d.run)
	}
	d.changedLocked()
}

func (d *Driver) record(ctx context.Context, r Record) error {
	if r.Time.IsZero() {
		r.Time = d.cfg.Clock.Now()
	}
	return d.cfg.Store.Record(ctx, r)
}

func isClosed(c <-chan struct{}) bool {
	select {
	case <-c:
		return true
	default:
		return false
	}
}

// interrupted says what ends the run now, whatever else happens. The order decides between things that
// come at the same time: a Stop first, then what leaves the program without a machine or a guard.
func (d *Driver) interrupted(ctx context.Context) Cause {
	switch {
	case isClosed(d.stop):
		return Stopped
	case isClosed(d.cfg.Guest.Lost()):
		return MachineLost
	case isClosed(d.cfg.Gateway.Down()), ctx.Err() != nil:
		return KeeperLost
	}
	return ""
}

var errTime = errors.New("run: the time for it is over")

// attempt does op within limit. It returns a cause when something ends the run meanwhile, and does not
// wait for op then: no part of the keeper can hold back a Stop.
func (d *Driver) attempt(ctx context.Context, limit time.Duration, op func(context.Context) error) (Cause, error) {
	if c := d.interrupted(ctx); c != "" {
		return c, nil
	}
	opCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- op(opCtx) }()
	over, giveUp := d.cfg.Clock.After(limit)
	defer giveUp()
	var err error
	select {
	case err = <-done:
	case <-over:
		err = errTime
	case <-d.stop:
	case <-d.cfg.Guest.Lost():
	case <-d.cfg.Gateway.Down():
	case <-ctx.Done():
	}
	if c := d.interrupted(ctx); c != "" {
		return c, nil
	}
	return "", err
}

// finish does op within limit at the end of a run, when there is nothing left to interrupt.
func (d *Driver) finish(ctx context.Context, limit time.Duration, op func(context.Context) error) error {
	opCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- op(opCtx) }()
	over, giveUp := d.cfg.Clock.After(limit)
	defer giveUp()
	select {
	case err := <-done:
		return err
	case <-over:
		return errTime
	}
}

// Drive takes the run to its end and returns it. ctx ends when the keeper is told to go: the run is then
// ended in order, as one whose keeper is lost. The error says what of the end could not be done or
// kept; the run is over all the same.
func (d *Driver) Drive(ctx context.Context) (Run, error) {
	d.mu.Lock()
	if d.started {
		d.mu.Unlock()
		return Run{}, errors.New("run: a driver drives once")
	}
	d.started = true
	d.mu.Unlock()

	why, failure := d.prepare(ctx)
	if why == "" {
		why, failure = d.begin(ctx)
	}
	last := context.WithoutCancel(ctx)
	if why != "" {
		return d.abandon(last, why, failure)
	}
	return d.end(last, d.attend(ctx))
}

// prepare takes the run through preparing and waiting.
func (d *Driver) prepare(ctx context.Context) (Cause, *Failure) {
	left := d.cfg.Limits.Prepare - d.cfg.Clock.Now().Sub(d.cfg.Run.CreatedAt.Time)
	why, err := d.attempt(ctx, max(left, 0), func(ctx context.Context) error {
		if err := d.cfg.Gateway.Open(ctx); err != nil {
			return err
		}
		d.gatewayAt = d.cfg.Clock.Now()
		err := d.cfg.Guest.Ready(ctx)
		d.provenAt = d.cfg.Clock.Now()
		return err
	})
	if why != "" || err != nil {
		return d.failed(why, err, "The machine did not get ready.")
	}

	d.mu.Lock()
	complete := d.in.complete()
	d.mu.Unlock()
	if complete {
		d.move(Ready, nil)
		return "", nil
	}
	d.move(ReadyLacking, func(r *Run) {
		r.WaitingFor = d.in.waitingFor(timeOf(r.StateSince.Add(d.cfg.Limits.Supply)))
	})
	over, giveUp := d.cfg.Clock.After(d.cfg.Limits.Supply)
	defer giveUp()
	for {
		d.mu.Lock()
		complete, changed := d.in.complete(), d.changed
		d.mu.Unlock()
		if c := d.interrupted(ctx); c != "" {
			return d.failed(c, nil, "")
		}
		if complete {
			d.move(Supplied, nil)
			return "", nil
		}
		select {
		case <-changed:
		case <-d.stop:
		case <-d.cfg.Guest.Lost():
		case <-d.cfg.Gateway.Down():
		case <-ctx.Done():
		case <-over:
			if c := d.interrupted(ctx); c != "" {
				return d.failed(c, nil, "")
			}
			message := "Files or secrets did not come in time."
			if len(d.cfg.Request.Secrets) == 0 {
				message = "The files did not arrive in time."
			}
			return NotSupplied, &Failure{Code: "not_supplied", Message: message}
		}
	}
}

// failed gives the failure that belongs to an end before the program ran.
func (d *Driver) failed(why Cause, err error, message string) (Cause, *Failure) {
	d.trouble = err
	switch why {
	case Stopped:
		return why, nil
	case MachineLost:
		return why, &Failure{Code: "machine_lost", Message: "The machine was lost before the program ran."}
	case KeeperLost:
		return why, &Failure{Code: "start_failed", Message: "A part of the keeper was lost before the program ran."}
	}
	var e *Error
	if errors.As(err, &e) && slices.Contains([]Code{PolicyRefused, PolicyConflict, NotOffered}, e.Code) {
		return StartFailed, &Failure{Code: e.Code, Message: e.Message, Details: e.Details}
	}
	// What the parts say can hold text of the program or of a file. It is in the error of Drive, and not
	// in the run, which others read.
	return StartFailed, &Failure{Code: "start_failed", Message: message}
}

// begin takes the run through starting. Each step is an attempt of its own, so that after a Stop no
// further step begins.
func (d *Driver) begin(ctx context.Context) (Cause, *Failure) {
	var terms Terms
	r := d.cfg.Request
	why, err := d.attempt(ctx, d.cfg.Limits.Start, func(ctx context.Context) error {
		t, err := d.cfg.Policy.Fold(ctx, r)
		if err != nil {
			return err
		}
		terms = t
		return d.accept(t)
	})
	if why != "" || err != nil {
		return d.failed(why, err, "The policy could not be read.")
	}
	type step struct {
		message string
		tried   *bool // set before the step, because a step that is given up can still have done its work
		limit   time.Duration
		do      func(context.Context) error
	}
	each, files := d.cfg.Limits.Start, d.cfg.Limits.Files
	// All records come before what they are about: what cannot be recorded does not happen. The start marker comes even
	// before the gateway has its rules and lets anything pass, because what passes has its own records.
	steps := []step{
		{"The start could not be recorded.", &d.marked, each, func(ctx context.Context) error {
			return errors.Join(d.recordStart(ctx, terms), d.recordPolicies(ctx, terms))
		}},
		{"The gateway did not start.", nil, each, func(ctx context.Context) error { return d.cfg.Gateway.Start(ctx, terms) }},
		{"The start could not be recorded.", nil, each, d.recordNotes},
	}
	const inputs = "The inputs could not be given to the machine."
	if in := r.Inputs; in != nil && in.Files != nil && in.Files.Kind == KindGit {
		steps = append(steps, step{inputs, nil, files, func(ctx context.Context) error { return d.cfg.Guest.Clone(ctx, *in.Files) }})
	}
	if r.Resumes != "" {
		steps = append(steps, step{"The saved state could not be given to the machine.", nil, files, d.cfg.Restore})
	}
	for _, p := range d.in.pieces {
		steps = append(steps, step{inputs, nil, files, func(ctx context.Context) error { return d.giveInput(ctx, p.name) }})
	}
	steps = append(steps, step{inputs, nil, each, d.cfg.Store.DropInputs})
	if d.cfg.Copy != nil {
		steps = append(steps, step{"The folder on the Mac did not come.", nil, files, func(ctx context.Context) error { return d.cfg.Copy(ctx, false) }})
	}
	if *Wanted(r).Changes {
		steps = append(steps, step{"The files could not be kept for a comparison.", nil, files, d.cfg.Guest.Base})
	}
	// Only when the terms say so too: a policy that keeps the user of the run is stronger than the grant.
	if d.cfg.GiveRoot != nil && terms.Settings["run.guest.user"] == "root" {
		steps = append(steps, step{"Root could not be given in this run.", nil, each, d.giveRoot})
	}
	steps = append(steps,
		step{"The start could not be recorded.", &d.opened, each, func(ctx context.Context) error {
			d.filesAt = d.cfg.Clock.Now()
			return d.recordOpened(ctx)
		}},
		step{"The program did not start.", &d.launched, each, func(ctx context.Context) error { return d.cfg.Guest.Start(ctx, r.Program) }},
	)
	d.openedAt = d.cfg.Clock.Now()
	for _, s := range steps {
		if s.tried != nil {
			*s.tried = true
		}
		why, err := d.attempt(ctx, s.limit, s.do)
		if why != "" || err != nil {
			return d.failed(why, err, s.message)
		}
	}
	d.move(Started, func(r *Run) {
		r.StartedAt, r.Policies = r.StateSince, append([]PolicyRef{}, terms.Policies...)
		d.lastUse = r.StartedAt.Time
	})
	// The program runs, so a fault here ends nothing. One of the log shows itself.
	_, _ = d.attempt(ctx, each, d.recordStages)
	return "", nil
}

const digestForm = "^sha384:[0-9a-f]{96}$"

// accept puts the limit of the policy in force.
func (d *Driver) accept(t Terms) error {
	bad := func(n *int) bool { return n != nil && (*n < 1 || *n > maxMinutes) }
	if bad(t.MaxMinutes) || bad(t.MostMinutes) {
		return errors.New("run: the policy gives a time limit that the contract does not know")
	}
	if slices.ContainsFunc(t.Policies, func(p PolicyRef) bool { return !matches(digestForm, p.SHA384) }) {
		return errors.New("run: the digest of a policy does not have its form")
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	d.run.MaxMinutes, d.most, d.extend = t.MaxMinutes, maxMinutes, t.Extend
	d.calls = t.MaxModelCalls
	if t.MostMinutes != nil {
		d.most = *t.MostMinutes
	}
	d.changedLocked()
	return nil
}

func (d *Driver) giveInput(ctx context.Context, name InputName) error {
	r, err := d.cfg.Store.ReadInput(ctx, name)
	if err != nil {
		return err
	}
	defer func() { _ = r.Close() }()
	return d.cfg.Guest.Put(ctx, name, r)
}

// recordStart writes the start marker.
func (d *Driver) recordStart(ctx context.Context, t Terms) error {
	attrs := map[string]any{
		"marker": "start", "state": "running", "clock": "host-realtime",
		"heartbeatSeconds": int64(d.cfg.Limits.Heartbeat / time.Second),
	}
	switch len(t.Policies) {
	case 0:
		attrs["policy"] = "none"
	case 1:
		p := t.Policies[0]
		attrs["policy"] = map[string]any{
			"id": p.ID, "version": p.Version, "source": p.Source, "sha384": strings.TrimPrefix(p.SHA384, "sha384:"),
		}
		// The attribute has room for one policy. With more it is absent, and each has a record of its own: recordPolicies.
	}
	by := d.cfg.Run.CreatedBy
	if l := d.cfg.Run.Level; l != "" && l != "vm" {
		attrs["level"] = l // it shares a kernel with the node
	}
	return d.record(ctx, Record{
		ID: "start", Time: d.openedAt, Kind: "lifecycle", Outcome: "ok", Summary: "Run started", Actor: &by, Attrs: attrs,
	})
}

// recordPolicies names each policy when the start marker cannot, and what of them means nothing here.
func (d *Driver) recordPolicies(ctx context.Context, t Terms) error {
	if len(t.Policies) > 1 {
		for i, p := range t.Policies {
			if err := d.record(ctx, Record{
				ID: "policy-" + strconv.Itoa(i+1), Kind: "system", Outcome: "ok", Summary: "Policy of the run",
				Attrs: map[string]any{"note": "policy", "policy": "active", "id": p.ID, "version": p.Version, "source": p.Source, "sha384": strings.TrimPrefix(p.SHA384, "sha384:")},
			}); err != nil {
				return err
			}
		}
	}
	if len(t.Unheld) == 0 {
		return nil
	}
	return d.record(ctx, Record{
		ID: "policy-unheld", Kind: "system", Outcome: "ok", Summary: "Keys of the policy that mean nothing on a cluster",
		Attrs: map[string]any{"note": "policy", "policy": "without-meaning", "keys": t.Unheld},
	})
}

// recordNotes says what belongs to the start: the notes, and that wall 3 does not cover the machine's own node, if it
// does not.
func (d *Driver) recordNotes(ctx context.Context) error {
	if d.cfg.Notes != nil {
		for _, r := range d.cfg.Notes() {
			if err := d.record(ctx, r); err != nil {
				return err
			}
		}
	}
	if w := d.cfg.Guest.NodeWall(); w.Text() != "" {
		return d.record(ctx, w.Record())
	}
	return nil
}

// RootText says what root means in a run on a cluster.
const RootText = "Root in this machine: the program can change every file in it, so the tunnel and the filter of the pod do not count any more. " +
	"The guest program gives up the right to change the network before the program starts, and takes no count of what the pod's filter stops. " +
	"Only the cluster's rule around the machine holds, and attempts that it stops may not be recorded."

// giveRoot records the grant and only then lets the program start as root. The own node is looked at again: nothing
// but the walls inside the machine close the way there where the cluster's rule does not.
func (d *Driver) giveRoot(ctx context.Context) error {
	if text := d.cfg.Guest.NodeWall().Text(); text != "" {
		return refuse(NotOffered, map[string]any{"member": "root", "wall": "node", "reason": text},
			"No root in this run: only the pod's own filter closes the way to the machine's node, and root can undo it. %s", text)
	}
	by := d.cfg.Run.CreatedBy
	if err := d.record(ctx, Record{
		ID: "root", Kind: "system", Outcome: "ok", Summary: "Root was granted in the machine of this run. " + RootText, Actor: &by,
		Attrs: map[string]any{"note": "root", "answer": "allow", "grantedBy": "ClusterPolicy"},
	}); err != nil {
		return err
	}
	d.cfg.GiveRoot()
	return nil
}

// GrantRoot answers whether the program may become root. Root undoes the pod's own filter (wall 2), so it is refused
// for good where the cluster's rule does not close the way to the machine's own node. A program that already runs gets
// none: root is given at the start only (giveRoot), since a cluster has no way yet to ask a person during a run.
func (d *Driver) GrantRoot() error {
	d.mu.Lock()
	err := d.needLocked(Running)
	d.mu.Unlock()
	if err != nil {
		return err
	}
	if text := d.cfg.Guest.NodeWall().Text(); text != "" {
		return refuse(NotOffered, map[string]any{"member": "root", "wall": "node", "reason": text},
			"No root in this run: only the pod's own filter closes the way to the machine's node, and root can undo it. %s", text)
	}
	return refuse(NotOffered, map[string]any{"member": "root", "reason": "It is not built yet."}, "This keeper gives no root yet.")
}

// recordStages says how long each stage of the start took, in milliseconds. Each goes from the end of the one before it, so
// together they are the whole time from the creation of the run to its program. A stage whose end nobody saw is part of
// the next one. Two clocks are in it, that of the cluster and that of the keeper's node, and the first has whole seconds.
func (d *Driver) recordStages(ctx context.Context) error {
	var greeted time.Time
	if d.cfg.Greeted != nil {
		greeted = d.cfg.Greeted()
	}
	last, list, whole := d.cfg.Run.CreatedAt.Time, []map[string]any{}, int64(0)
	for _, s := range []struct {
		name string
		end  time.Time
	}{
		{"namespace", d.cfg.Prepared}, {"gateway", d.gatewayAt}, {"machine", greeted}, {"proof", d.provenAt}, {"files", d.filesAt},
		{"program", d.run.StartedAt.Time},
	} {
		if s.end.IsZero() {
			continue
		}
		took := max(s.end.Sub(last), 0)
		last = last.Add(took)
		list, whole = append(list, map[string]any{"stage": s.name, "ms": took.Milliseconds()}), whole+took.Milliseconds()
	}
	return d.record(ctx, Record{ID: "stages", Kind: "system", Outcome: "ok", Summary: "The stages of the start",
		Attrs: map[string]any{"note": "stages", "stages": list, "ms": whole}})
}

// recordOpened writes the opening of the program.
func (d *Driver) recordOpened(ctx context.Context) error {
	p := d.cfg.Request.Program
	attrs := map[string]any{"act": "exec", "step": "opened", "id": mainExec, "argv": p.Argv}
	if p.Cwd != "" {
		attrs["cwd"] = p.Cwd
	}
	by := d.cfg.Run.CreatedBy
	return d.record(ctx, Record{
		ID: "opened", Time: d.openedAt, Kind: "process", Outcome: "ok", Summary: "Exec opened", Actor: &by, Attrs: attrs,
	})
}

// mainExec is the id of the run's own program.
const mainExec = "main"

// attend watches the run while its program runs, and returns why it must end.
func (d *Driver) attend(ctx context.Context) Cause {
	waitCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	type ended struct {
		exit Exit
		err  error
	}
	exits := make(chan ended, 1)
	go func() {
		e, err := d.cfg.Guest.Wait(waitCtx)
		exits <- ended{e, err}
	}()
	var (
		sick     CutReason // what the store says of the log
		unsure   bool      // the last record did not get through
		nextBeat = d.cfg.Clock.Now().Add(d.cfg.Limits.Heartbeat)
	)
	for {
		if c := d.interrupted(ctx); c != "" {
			return c
		}
		// Whatever changed: first the cut follows the log, before anything else is done.
		reason := sick
		if reason == "" && unsure {
			reason = CutLogUnavailable
		}
		if c := d.follow(ctx, reason); c != "" {
			return c
		}

		now := d.cfg.Clock.Now()
		d.mu.Lock()
		changed := d.changed
		limit, idle := d.deadlinesLocked(now)
		d.mu.Unlock()
		if !limit.IsZero() && !now.Before(limit) {
			return TimeLimit
		}
		if isClosed(d.cfg.Gateway.Spent()) {
			return ModelCalls
		}
		if isClosed(d.cfg.Gateway.Ceiling()) {
			return ModelCeiling
		}
		if !idle.IsZero() && !now.Before(idle) {
			return Idle
		}
		if !now.Before(nextBeat) {
			why, err := d.attempt(ctx, d.cfg.Limits.Cut, func(ctx context.Context) error {
				return d.record(ctx, Record{
					Kind: "lifecycle", Outcome: "ok", Summary: "Heartbeat", Attrs: map[string]any{"marker": "heartbeat"},
				})
			})
			if why != "" {
				return why
			}
			unsure = err != nil
			nextBeat = d.cfg.Clock.Now().Add(d.cfg.Limits.Heartbeat)
			if unsure {
				nextBeat = d.cfg.Clock.Now().Add(d.cfg.Limits.RetryLog)
			}
			continue
		}

		next := nextBeat
		for _, t := range []time.Time{limit, idle} {
			if !t.IsZero() && t.Before(next) {
				next = t
			}
		}
		wake, giveUp := d.cfg.Clock.After(next.Sub(now))
		select {
		case <-wake:
		case <-changed:
		case <-d.stop:
		case <-d.cfg.Guest.Lost():
		case <-d.cfg.Gateway.Down():
		case <-d.cfg.Gateway.Spent():
		case <-d.cfg.Gateway.Ceiling():
		case <-ctx.Done():
		case sick = <-d.cfg.Store.Health():
		case e := <-exits:
			exits = nil
			if c := d.interrupted(ctx); c != "" {
				if e.err == nil {
					d.exit = &e.exit
				}
				giveUp()
				return c
			}
			if e.err != nil {
				// The machine answers and does not know its program any more: nothing says what runs there.
				giveUp()
				return KeeperLost
			}
			d.exit = &e.exit
			if d.cfg.Request.Life == LifeTask {
				giveUp()
				return Exited
			}
			d.Touch()
			why, err := d.attempt(ctx, d.cfg.Limits.Cut, func(ctx context.Context) error { return d.recordExit(ctx, Exited, nil) })
			if why != "" {
				giveUp()
				return why
			}
			d.exitLogged = err == nil // otherwise the end writes it
			if err != nil {
				unsure, nextBeat = true, d.cfg.Clock.Now().Add(d.cfg.Limits.RetryLog)
			}
		}
		giveUp()
	}
}

// deadlinesLocked returns when the run is out of time and when it is idle, zero for never.
func (d *Driver) deadlinesLocked(now time.Time) (limit, idle time.Time) {
	if d.run.MaxMinutes != nil {
		limit = d.run.StartedAt.Add(time.Duration(*d.run.MaxMinutes) * time.Minute)
	}
	if d.cfg.Request.Life == LifeSession && d.run.IdleMinutes > 0 && d.holds == 0 && d.run.Standby == nil {
		idle = d.lastUse.Add(time.Duration(d.run.IdleMinutes) * time.Minute)
	}
	return limit, idle
}

// follow cuts the run off when reason is set and lets it go on when it is not. A run that cannot be cut
// off ends: without a log nothing may pass.
func (d *Driver) follow(ctx context.Context, reason CutReason) Cause {
	r, _ := d.Run()
	was := r.State == StateCutOff
	if want := reason != ""; want == was {
		if was && r.CutOff.Reason != reason {
			d.mu.Lock()
			d.run.CutOff = &CutOff{Reason: reason}
			d.changedLocked()
			d.mu.Unlock()
		}
		return ""
	}
	cut := !was
	why, err := d.attempt(ctx, d.cfg.Limits.Cut, func(ctx context.Context) error {
		// The network first, in both directions of the change: it is what leaves the machine.
		both := make(chan error, 1)
		go func() { both <- d.cfg.Guest.Cut(ctx, cut) }()
		err := d.cfg.Gateway.Cut(ctx, cut)
		return errors.Join(err, <-both)
	})
	switch {
	case why != "":
		return why
	case err != nil:
		return KeeperLost
	case cut:
		d.move(LogLost, func(r *Run) { r.CutOff = &CutOff{Reason: reason} })
	default:
		d.move(LogBack, nil)
	}
	return ""
}
