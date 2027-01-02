package run

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"slices"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
	"time"
)

// world is a guest, a gateway, a store and a policy that a test can break. It notes the order of what
// is asked of it.
type world struct {
	mu   sync.Mutex
	did  []string
	fail map[string]error  // a step that gives an error
	hang map[string]bool   // a step that waits for its context, and then a while longer
	at   map[string]func() // called when a step begins
	logs []Record

	exits       chan Exit
	stopped     chan struct{}
	stopOnce    sync.Once
	ignoresStop bool
	lost, down  chan struct{}
	spent       chan struct{}
	dear        chan struct{}
	health      chan CutReason
	terms       Terms
	inputs      map[InputName][]byte
	given       map[InputName][]byte
	parts       map[PartName]string // what the machine sends
	saved       map[PartName]string
	result      *Result
	node        NodeWall
}

func newWorld() *world {
	return &world{
		fail: map[string]error{}, hang: map[string]bool{}, at: map[string]func(){},
		exits: make(chan Exit, 1), stopped: make(chan struct{}), lost: make(chan struct{}), down: make(chan struct{}), spent: make(chan struct{}), dear: make(chan struct{}),
		health: make(chan CutReason, 1), inputs: map[InputName][]byte{}, given: map[InputName][]byte{},
		saved: map[PartName]string{}, node: NodeWall{State: NodeCovered},
	}
}

func (w *world) step(ctx context.Context, name string) error {
	w.mu.Lock()
	w.did = append(w.did, name)
	err, hang, at := w.fail[name], w.hang[name], w.at[name]
	w.mu.Unlock()
	if at != nil {
		at()
	}
	if hang {
		<-ctx.Done()
		time.Sleep(time.Second)
		return ctx.Err()
	}
	return err
}

func (w *world) set(f func()) { w.mu.Lock(); defer w.mu.Unlock(); f() }

func (w *world) steps() string {
	w.mu.Lock()
	defer w.mu.Unlock()
	return strings.Join(w.did, " ")
}

type fakeGuest struct{ *world }

func (g fakeGuest) Ready(ctx context.Context) error { return g.step(ctx, "ready") }
func (g fakeGuest) Put(ctx context.Context, n InputName, r io.Reader) error {
	b, err := io.ReadAll(r)
	g.set(func() { g.given[n] = b })
	return errors.Join(err, g.step(ctx, "put"))
}
func (g fakeGuest) Clone(ctx context.Context, _ FilesInput) error { return g.step(ctx, "clone") }
func (g fakeGuest) Base(ctx context.Context) error                { return g.step(ctx, "base") }
func (g fakeGuest) Start(ctx context.Context, _ Program) error    { return g.step(ctx, "start") }
func (g fakeGuest) Wait(ctx context.Context) (Exit, error) {
	select {
	case e := <-g.exits:
		return e, g.fail["wait"]
	case <-g.stopped:
		return Exit{Status: 143, Signal: "SIGTERM"}, nil
	case <-ctx.Done():
		return Exit{}, ctx.Err()
	}
}
func (g fakeGuest) Stop(ctx context.Context, grace time.Duration) error {
	err := g.step(ctx, "stop:"+grace.String())
	if g.ignoresStop {
		time.Sleep(grace)
	}
	if err == nil {
		g.stopOnce.Do(func() { close(g.stopped) })
	}
	return err
}
func (g fakeGuest) Cut(ctx context.Context, cut bool) error {
	return g.step(ctx, fmt.Sprint("guest-cut:", cut))
}
func (g fakeGuest) Collect(ctx context.Context, _ ResultRequest, put func(PartName, io.Reader) error) error {
	if err := g.step(ctx, "collect"); err != nil {
		return err
	}
	for _, n := range []PartName{PartPatch, PartChanges, PartOutputs} {
		if text, ok := g.parts[n]; ok {
			if err := put(n, strings.NewReader(text)); err != nil {
				return err
			}
		}
	}
	return nil
}
func (g fakeGuest) NodeWall() NodeWall              { return g.node }
func (g fakeGuest) Lost() <-chan struct{}           { return g.lost }
func (g fakeGuest) Close(ctx context.Context) error { return g.step(ctx, "guest-close") }

type fakeGateway struct{ *world }

func (g fakeGateway) Open(ctx context.Context) error           { return g.step(ctx, "open") }
func (g fakeGateway) Start(ctx context.Context, _ Terms) error { return g.step(ctx, "gateway-start") }
func (g fakeGateway) Secret(ctx context.Context, _ string, _ SealedSecret) error {
	return g.step(ctx, "secret")
}
func (g fakeGateway) Cut(ctx context.Context, cut bool) error {
	return g.step(ctx, fmt.Sprint("cut:", cut))
}
func (g fakeGateway) Down() <-chan struct{}           { return g.down }
func (g fakeGateway) Spent() <-chan struct{}          { return g.spent }
func (g fakeGateway) Ceiling() <-chan struct{}        { return g.dear }
func (g fakeGateway) Close(ctx context.Context) error { return g.step(ctx, "gateway-close") }

type fakeStore struct{ *world }

func (s fakeStore) Record(ctx context.Context, r Record) error {
	name := r.Kind
	for _, k := range []string{"note", "marker", "step", "control"} {
		if v, ok := r.Attrs[k].(string); ok {
			name = v
		}
	}
	if err := s.step(ctx, "log:"+name); err != nil {
		return err
	}
	s.set(func() { s.logs = append(s.logs, r) })
	return nil
}
func (s fakeStore) Health() <-chan CutReason { return s.health }
func (s fakeStore) WriteInput(_ context.Context, n InputName, at int64, b []byte) error {
	s.set(func() { s.inputs[n] = append(s.inputs[n][:at:at], b...) })
	return nil
}
func (s fakeStore) ReadInput(_ context.Context, n InputName) (io.ReadCloser, error) {
	return io.NopCloser(bytes.NewReader(s.inputs[n])), nil
}
func (s fakeStore) DropInputs(context.Context) error { s.set(func() { clear(s.inputs) }); return nil }
func (s fakeStore) SavePart(_ context.Context, n PartName, r io.Reader) error {
	b, err := io.ReadAll(r)
	if err == nil {
		s.set(func() { s.saved[n] = string(b) })
	}
	return err
}
func (s fakeStore) SaveResult(ctx context.Context, r Result) error {
	s.set(func() { s.result = &r })
	return s.step(ctx, "save")
}

type fakePolicy struct{ *world }

func (p fakePolicy) Fold(ctx context.Context, _ Request) (Terms, error) {
	return p.terms, p.step(ctx, "fold")
}

type driven struct {
	t *testing.T
	*world
	d    *Driver
	kill context.CancelFunc // the keeper is told to go
	done chan struct{}
	run  Run
	err  error
}

var asker = Actor{Kind: "person", ID: "ann", VouchedBy: "cluster"}

// drive begins a run of body in the present bubble.
func drive(t *testing.T, w *world, body string) *driven {
	t.Helper()
	return driveWith(t, w, body, func(*Config) {})
}

// driveWith is drive with a driver that change made.
func driveWith(t *testing.T, w *world, body string, change func(*Config)) *driven {
	t.Helper()
	req, _, err := ParseRequest([]byte(body))
	if err != nil {
		t.Fatal(err)
	}
	place := testPlace()
	now := timeOf(time.Now())
	cfg := Config{
		Clock: SystemClock{}, Guest: fakeGuest{w}, Gateway: fakeGateway{w}, Store: fakeStore{w}, Policy: fakePolicy{w},
		Limits: DefaultLimits(), Request: req,
		Run: Run{
			ID: "run_01ARYZ6S410000000000000000", State: Preparing, StateSince: now, CreatedAt: now, CreatedBy: asker,
			Program: req.Program, Interaction: req.Interaction, Life: req.Life, Level: "vm", IdleMinutes: idleMinutes(req, place),
		},
	}
	change(&cfg)
	d, err := New(cfg)
	if err != nil {
		t.Fatal(err)
	}
	// A step that was given up lives on for a second.
	t.Cleanup(func() { time.Sleep(2 * time.Second) })
	ctx, kill := context.WithCancel(t.Context())
	r := &driven{t: t, world: w, d: d, kill: kill, done: make(chan struct{})}
	go func() {
		defer close(r.done)
		r.run, r.err = d.Drive(ctx)
	}()
	synctest.Wait()
	return r
}

// ends waits for the end and compares it.
func (r *driven) ends(s State, why EndReason) Run {
	r.t.Helper()
	<-r.done
	if r.run.State != s || r.run.End == nil || r.run.End.Reason != why {
		r.t.Errorf("the run is %s (%+v), not %s for %s\nerror: %v\nsteps: %s", r.run.State, r.run.End, s, why, r.err, r.steps())
	}
	// The end marker names the same end, for whoever only reads the log. The contract has a reason for the time alone.
	said := map[EndReason]string{
		EndExited: "Run ended", EndPaused: "Run ended: its program waits for a person", EndStopped: "Run ended: somebody stopped it", EndTimeLimit: "Run ended: its time was over",
		EndModelCalls:   "Run ended: it made all the model calls that it may",
		EndModelCeiling: "Run ended: the model gateway lets it cost no more",
		EndIdle:         "Run ended: nobody used it", EndKeeperLost: "Run ended: a part of its keeper was lost",
		EndMachineLost: "Run ended: its machine was lost", EndNotStarted: "Run ended: its program did not start",
		EndNotSupplied: "Run ended: files or secrets did not come in time",
	}[why]
	r.mu.Lock()
	for _, l := range r.logs {
		if l.ID == "end" && (l.Summary != said || l.Attrs["state"] != string(s) || (l.Attrs["reason"] == "time-limit") != (why == EndTimeLimit)) {
			r.t.Errorf("the end marker of %s: %q %v", why, l.Summary, l.Attrs)
		}
	}
	r.mu.Unlock()
	// What the API would answer fits the contract.
	b := mustJSON(r.t, r.run)
	v, err := parseStrict(b)
	if err != nil {
		r.t.Fatal(err)
	}
	if bad := validate("Run", v); bad != nil {
		r.t.Errorf("%s: %s in %s", bad.member, bad.why, b)
	}
	return r.run
}

func (r *driven) is(s State) {
	r.t.Helper()
	synctest.Wait()
	if now, _ := r.d.Run(); now.State != s {
		r.t.Fatalf("the run is %s, not %s\nsteps: %s", now.State, s, r.steps())
	}
}

const wholeStart = "open ready fold log:start gateway-start log:opened start log:stages"

// The start is in the log before a clone uses the network, the program comes after all files are there, and the base is
// taken only for somebody who wants the changes.
func TestTheOrderOfTheFiles(t *testing.T) {
	const clone = `"inputs":{"files":{"kind":"git","url":"https://example.com/r"}}`
	for body, want := range map[string]string{
		clone + `,"results":{"changes":true}`:  "open ready fold log:start gateway-start clone base log:opened start log:stages",
		clone:                                  "open ready fold log:start gateway-start clone base log:opened start log:stages",
		clone + `,"results":{"changes":false}`: "open ready fold log:start gateway-start clone log:opened start log:stages",
		`"results":{"changes":true}`:           "open ready fold log:start gateway-start base log:opened start log:stages",
	} {
		synctest.Test(t, func(t *testing.T) {
			w := newWorld()
			r := drive(t, w, with(body))
			r.is(Running)
			if got := r.steps(); got != want {
				t.Errorf("%s: %s", body, got)
			}
			w.exits <- Exit{}
			r.ends(Completed, EndExited)
		})
	}
}

// A clone may take longer than another step, and not for ever.
func TestAStepOfFilesHasALimitOfItsOwn(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		w := newWorld()
		w.hang["clone"] = true
		began := time.Now()
		r := drive(t, w, with(`"inputs":{"files":{"kind":"git","url":"https://example.com/r"}}`))
		r.ends(Failed, EndNotStarted)
		if took := time.Since(began); took < DefaultLimits().Files || took > DefaultLimits().Files+time.Minute || strings.Contains(r.steps(), " start") {
			t.Errorf("after %s: %s", took, r.steps())
		}
	})
}

func TestACommandRunsToItsEnd(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		w := newWorld()
		w.parts = map[PartName]string{PartOutputs: "tar"}
		r := drive(t, w, with(`"results":{"outputs":["/a"]}`))
		r.is(Running)
		w.exits <- Exit{Status: 3, Stdout: StreamTotal{Bytes: 5, Digest: DigestOf([]byte("hello"))}}
		run := r.ends(Completed, EndExited)
		if *run.End.ExitStatus != 3 || r.err != nil {
			t.Errorf("%+v %v", run.End, r.err)
		}
		want := wholeStart + " stop:0s gateway-close collect log:closed save log:end guest-close"
		if got := r.steps(); got != want {
			t.Errorf("the order was\n%s\nnot\n%s", got, want)
		}
		if !w.result.Complete || len(w.result.Parts) != 1 || w.result.Parts[0].Digest != DigestOf([]byte("tar")) || w.saved[PartOutputs] != "tar" {
			t.Errorf("result %+v", w.result)
		}
		if end := w.logs[len(w.logs)-1]; end.Attrs["state"] != "completed" || end.Actor != nil {
			t.Errorf("end marker %+v", end)
		}
	})
}

// The program's own word for a pause counts only when it ended by itself with just that status.
func TestAProgramThatWaitsForAPerson(t *testing.T) {
	for name, c := range map[string]struct {
		exit   Exit
		stop   bool
		state  State
		reason EndReason
	}{
		"the named status": {Exit{Status: 75}, false, Completed, EndPaused},
		"another status":   {Exit{Status: 1}, false, Completed, EndExited},
		"a signal":         {Exit{Signal: "SIGKILL"}, false, Completed, EndExited},
		"after a stop":     {Exit{Status: 75}, true, Interrupted, EndStopped},
	} {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				w := newWorld()
				r := drive(t, w, with(`"paused_status":75`))
				r.is(Running)
				if c.stop {
					r.d.mu.Lock()
					r.d.stoppedBy = &asker
					r.d.mu.Unlock()
				}
				w.exits <- c.exit
				r.ends(c.state, c.reason)
			})
		})
	}
}

// A Stop ends the run in every state, whatever hangs there.
func TestStopAlwaysWins(t *testing.T) {
	upload := with(`"inputs":{"environment":{"bytes":1,"digest":"` + DigestOf([]byte("a")) + `"}}`)
	for step, c := range map[string]struct {
		body  string
		state State // where the step hangs
	}{
		"open": {plainBody, Preparing}, "ready": {plainBody, Preparing}, "": {upload, Waiting},
		"fold": {plainBody, Starting}, "gateway-start": {plainBody, Starting}, "log:start": {plainBody, Starting},
		"start": {plainBody, Starting}, "running": {plainBody, Running},
	} {
		t.Run(string(c.state)+" "+step, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				w := newWorld()
				w.hang[step] = true
				r := drive(t, w, c.body)
				r.is(c.state)
				asked := time.Now()
				got := r.d.Stop(t.Context(), asker)
				if got.State != Interrupted && got.State != Ending {
					t.Errorf("Stop came back in the state %s", got.State)
				}
				if took := time.Since(asked); took > time.Second {
					t.Errorf("Stop took %s", took)
				}
				r.ends(Interrupted, EndStopped)
				if c.state != Running && strings.Contains(r.steps()+" ", "log:opened") && step != "start" {
					t.Errorf("the start went on after the Stop: %s", r.steps())
				}
				marked := strings.Contains(r.steps(), "log:start")
				if ended := strings.Contains(r.steps(), "log:end"); ended != marked {
					t.Errorf("start marker %v, end marker %v", marked, ended)
				}
				if step == "start" && !strings.Contains(r.steps(), "stop:") {
					t.Error("the program could be running and was not ended")
				}
			})
		})
	}
}

func TestStopWinsOverWhatComesAtTheSameTime(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		for range 50 { // a select chooses by chance
			w := newWorld()
			r := drive(t, w, plainBody)
			r.is(Running)
			w.exits <- Exit{Status: 0}
			w.health <- CutLogUnavailable
			go r.d.Stop(context.Background(), asker)
			<-r.done
			// The program can have been seen first. It must never be that the Stop was taken and lost.
			if r.run.State == Interrupted != (r.d.stoppedBy != nil) {
				t.Fatalf("%s, and the Stop was taken: %v", r.run.State, r.d.stoppedBy != nil)
			}
		}
	})
}

// A Stop that is taken after the driver saw the program end, and before the run is ending, still counts.
func TestStopInTheLastMoment(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		w := newWorld()
		r := drive(t, w, plainBody)
		r.is(Running)
		r.d.mu.Lock()
		r.d.stoppedBy = &asker // the first half of Stop: the driver did not see the channel yet
		r.d.mu.Unlock()
		w.exits <- Exit{}
		r.ends(Interrupted, EndStopped)
	})
}

func TestStopWithoutALog(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		w := newWorld()
		r := drive(t, w, plainBody)
		r.is(Running)
		w.set(func() {
			for _, k := range []string{"log:heartbeat", "log:end", "log:closed", "save"} {
				w.fail[k] = errors.New("full")
			}
		})
		w.health <- CutLogUnavailable
		r.is(StateCutOff)
		asked := time.Now()
		r.d.Stop(t.Context(), asker)
		r.ends(Interrupted, EndStopped)
		if r.err == nil {
			t.Error("nothing says that the end is not in the log")
		}
		if took := time.Since(asked); took > 2*time.Minute {
			t.Errorf("the end took %s", took)
		}
	})
}

func TestStopTwiceAndAfterTheEnd(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		w := newWorld()
		w.ignoresStop = true
		r := drive(t, w, plainBody)
		r.is(Running)
		first := time.Now()
		r.d.Stop(t.Context(), asker)
		r.d.Stop(t.Context(), Actor{Kind: "person", ID: "bob", VouchedBy: "cluster"})
		r.ends(Interrupted, EndStopped)
		if took := time.Since(first); took < 10*time.Second || took > 16*time.Second {
			t.Errorf("the program had %s to end", took)
		}
		if end := w.logs[len(w.logs)-1]; end.Actor == nil || end.Actor.ID != "ann" {
			t.Errorf("the end names %+v", end.Actor)
		}
		n := len(w.logs)
		if got := r.d.Stop(t.Context(), asker); got.State != Interrupted || len(w.logs) != n {
			t.Error("a Stop after the end changed something")
		}
	})
}

func TestTheLogComesFirst(t *testing.T) {
	for _, step := range []string{"log:start", "log:opened"} {
		synctest.Test(t, func(t *testing.T) {
			w := newWorld()
			w.fail[step] = errors.New("full")
			r := drive(t, w, plainBody)
			r.ends(Failed, EndNotStarted)
			if strings.Contains(r.steps(), " start") {
				t.Errorf("%s failed and the program started", step)
			}
		})
	}
}

func TestCutOffAndBack(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		w := newWorld()
		r := drive(t, w, plainBody)
		r.is(Running)
		w.health <- CutBodyQuota
		r.is(StateCutOff)
		if run, _ := r.d.Run(); run.CutOff.Reason != CutBodyQuota {
			t.Errorf("%+v", run.CutOff)
		}
		w.health <- ""
		r.is(Running)
		if !strings.Contains(r.steps(), "cut:true") || !strings.Contains(r.steps(), "guest-cut:false") {
			t.Error(r.steps())
		}
		// A heartbeat that does not get through says the same as the store.
		w.set(func() { w.fail["log:heartbeat"] = errors.New("full") })
		time.Sleep(61 * time.Second)
		r.is(StateCutOff)
		w.set(func() { delete(w.fail, "log:heartbeat") })
		time.Sleep(6 * time.Second)
		r.is(Running)
		w.exits <- Exit{}
		r.ends(Completed, EndExited)
	})
}

// What cannot be cut off, or has lost a guard, ends.
func TestFailClosed(t *testing.T) {
	for name, c := range map[string]struct {
		do  func(*world, *driven)
		s   State
		why EndReason
	}{
		"a helper dies":      {func(w *world, _ *driven) { close(w.down) }, Interrupted, EndKeeperLost},
		"the keeper must go": {func(_ *world, r *driven) { r.kill() }, Interrupted, EndKeeperLost},
		"the cut fails": {func(w *world, _ *driven) {
			w.set(func() { w.fail["cut:true"] = errors.New("no") })
			w.health <- CutBodyQuota
		}, Interrupted, EndKeeperLost},
		"the guest's cut fails": {func(w *world, _ *driven) {
			w.set(func() { w.fail["guest-cut:true"] = errors.New("no") })
			w.health <- CutBodyQuota
		}, Interrupted, EndKeeperLost},
		"the cut hangs":          {func(w *world, _ *driven) { w.set(func() { w.hang["cut:true"] = true }); w.health <- CutBodyQuota }, Interrupted, EndKeeperLost},
		"the program is unknown": {func(w *world, _ *driven) { w.fail["wait"] = errors.New("no"); w.exits <- Exit{} }, Interrupted, EndKeeperLost},
		"the machine is lost":    {func(w *world, _ *driven) { close(w.lost) }, Failed, EndMachineLost},
	} {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				w := newWorld()
				r := drive(t, w, plainBody)
				r.is(Running)
				begun := time.Now()
				c.do(w, r)
				r.ends(c.s, c.why)
				if took := time.Since(begun); took > 10*time.Second {
					t.Errorf("it took %s", took)
				}
				if !strings.Contains(r.steps(), "gateway-close") || !strings.Contains(r.steps(), "log:end") {
					t.Error(r.steps())
				}
				if c.why != EndMachineLost && !strings.Contains(r.steps(), "stop:") {
					t.Error("the program was not ended")
				}
			})
		})
	}
}

// The program goes on until it asks for one call too many; then the run ends as it does at its time limit.
func TestTheCeilingOfAModelGatewayEndsARun(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		w := newWorld()
		r := drive(t, w, plainBody)
		r.is(Running)
		close(w.dear)
		r.ends(Interrupted, EndModelCeiling)
	})
}

func TestTheLimitOfModelCallsEndsTheRun(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		w := newWorld()
		w.terms.MaxModelCalls = 3
		r := drive(t, w, plainBody)
		r.is(Running)
		close(w.spent)
		r.ends(Interrupted, EndModelCalls)
		if !strings.Contains(r.steps(), "stop:") {
			t.Error("the program was not ended")
		}
		r.mu.Lock()
		defer r.mu.Unlock()
		for _, l := range r.logs {
			if l.ID == "end" && (l.Attrs["reason"] != "model-call-limit" || l.Attrs["modelCallLimit"] != 3) {
				t.Errorf("%v", l.Attrs)
			}
		}
	})
}

func TestLostBeforeTheStart(t *testing.T) {
	upload := with(`"inputs":{"environment":{"bytes":1,"digest":"` + DigestOf([]byte("a")) + `"}}`)
	for name, c := range map[string]struct {
		body, hang string
		lose       func(*world)
		s          State
		why        EndReason
	}{
		"helper, preparing":  {plainBody, "ready", func(w *world) { close(w.down) }, Failed, EndNotStarted},
		"machine, preparing": {plainBody, "ready", func(w *world) { close(w.lost) }, Failed, EndMachineLost},
		"helper, waiting":    {upload, "", func(w *world) { close(w.down) }, Interrupted, EndKeeperLost},
		"machine, waiting":   {upload, "", func(w *world) { close(w.lost) }, Failed, EndMachineLost},
		"helper, starting":   {plainBody, "start", func(w *world) { close(w.down) }, Interrupted, EndKeeperLost},
		"machine, starting":  {plainBody, "start", func(w *world) { close(w.lost) }, Failed, EndMachineLost},
	} {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				w := newWorld()
				w.hang[c.hang] = true
				r := drive(t, w, c.body)
				c.lose(w)
				r.ends(c.s, c.why)
			})
		})
	}
}

func TestMachineLostWhileTheResultIsCollected(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		w := newWorld()
		w.at["collect"] = func() { close(w.lost) }
		r := drive(t, w, with(`"results":{"outputs":["/a"]}`))
		w.exits <- Exit{}
		r.ends(Failed, EndMachineLost)
	})
}

func TestTimes(t *testing.T) {
	minutes := func(n int) *int { return &n }
	upload := with(`"inputs":{"environment":{"bytes":1,"digest":"` + DigestOf([]byte("a")) + `"}}`)
	session := strings.Replace(plainBody, `"task"`, `"session","idle_minutes":7`, 1)
	for name, c := range map[string]struct {
		body, hang string
		terms      Terms
		s          State
		why        EndReason
		after      time.Duration
	}{
		"to prepare": {plainBody, "ready", Terms{}, Failed, EndNotStarted, 10 * time.Minute},
		"to supply":  {upload, "", Terms{}, Failed, EndNotSupplied, 5 * time.Minute},
		"to run":     {plainBody, "", Terms{MaxMinutes: minutes(30)}, Interrupted, EndTimeLimit, 30 * time.Minute},
		"idle":       {session, "", Terms{MaxMinutes: minutes(30)}, Interrupted, EndIdle, 7 * time.Minute},
	} {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				w := newWorld()
				w.terms, w.hang[c.hang] = c.terms, true
				begun := time.Now()
				r := drive(t, w, c.body)
				run := r.ends(c.s, c.why)
				if took := time.Since(begun); took < c.after || took > c.after+5*time.Second {
					t.Errorf("it took %s", took)
				}
				if c.why == EndTimeLimit && w.logs[len(w.logs)-1].Attrs["reason"] != "time-limit" {
					t.Error("the end marker does not name the limit")
				}
				if c.why == EndNotSupplied && run.Failure.Code != "not_supplied" {
					t.Errorf("%+v", run.Failure)
				}
			})
		})
	}
}

func TestASessionIsNotIdleWhileItIsUsed(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		w := newWorld()
		r := drive(t, w, strings.Replace(plainBody, `"task"`, `"session","idle_minutes":7`, 1))
		w.exits <- Exit{Status: 1}
		r.is(Running) // a session goes on after its command
		release := r.d.Hold()
		time.Sleep(20 * time.Minute)
		r.is(Running)
		release()
		release()
		time.Sleep(5 * time.Minute)
		r.d.Touch()
		time.Sleep(5 * time.Minute)
		r.is(Running)
		run := r.ends(Interrupted, EndIdle)
		if run.End.ExitStatus == nil || *run.End.ExitStatus != 1 {
			t.Errorf("%+v", run.End)
		}
		if n := strings.Count(r.steps(), "log:closed"); n != 1 {
			t.Errorf("the end of the program is in the log %d times", n)
		}
	})
}

func TestExtend(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		w := newWorld()
		limit, most := 10, 60
		w.terms = Terms{MaxMinutes: &limit, MostMinutes: &most}
		r := drive(t, w, plainBody)
		for _, c := range []struct {
			minutes int
			code    Code
		}{{0, InvalidRequest}, {1441, InvalidRequest}, {9, LimitNotLonger}, {61, PolicyRefused}} {
			if _, err := r.d.Extend(t.Context(), asker, c.minutes); !errors.Is(err, &Error{Code: c.code}) {
				t.Errorf("%d: %v", c.minutes, err)
			}
		}
		if last := w.logs[len(w.logs)-1]; last.Outcome != "blocked" || last.Actor.ID != "ann" {
			t.Errorf("the refusal is not in the log: %+v", last)
		}
		n := len(w.logs)
		if _, err := r.d.Extend(t.Context(), asker, 10); err != nil || len(w.logs) != n {
			t.Errorf("the limit in force: %v", err)
		}
		w.set(func() { w.fail["log:extend"] = errors.New("full") })
		if _, err := r.d.Extend(t.Context(), asker, 20); !errors.Is(err, &Error{Code: LogUnavailable}) {
			t.Error(err)
		}
		if run, _ := r.d.Run(); *run.MaxMinutes != 10 {
			t.Error("a change that was not recorded was made")
		}
		w.set(func() { delete(w.fail, "log:extend") })
		time.Sleep(9 * time.Minute)
		if run, err := r.d.Extend(t.Context(), asker, 20); err != nil || *run.MaxMinutes != 20 {
			t.Error(err)
		}
		time.Sleep(9 * time.Minute)
		r.is(Running)
		run := r.ends(Interrupted, EndTimeLimit)
		if ran := run.EndedAt.Sub(run.StartedAt.Time); ran < 20*time.Minute || ran > 21*time.Minute {
			t.Errorf("it ran %s", ran)
		}
		if _, err := r.d.Extend(t.Context(), asker, 30); !errors.Is(err, &Error{Code: WrongState}) {
			t.Error(err)
		}
	})
}

func TestInputs(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		w := newWorld()
		content := []byte("0123456789")
		r := drive(t, w, with(`"inputs":{"files":{"kind":"archive","bytes":10,"digest":"`+DigestOf(content)+`"}},
			"secrets":[{"name":"a","use":{"hosts":["example.com"],"header":"x"}}]`))
		r.is(Waiting)
		put := func(at int64, b string, want Code) {
			t.Helper()
			_, err := r.d.PutInput(t.Context(), InputFiles, at, []byte(b))
			if (want == "") != (err == nil) || want != "" && !errors.Is(err, &Error{Code: want}) {
				t.Errorf("%q at %d: %v, not %q", b, at, err, want)
			}
		}
		put(1, "1", WrongPosition)
		put(0, "", InvalidRequest)
		put(0, "01234567890", TooLarge)
		put(0, "01234", "")
		put(0, "01234", WrongPosition)
		put(5, "5678X", DigestMismatch)
		if s, err := r.d.Input(InputFiles); err != nil || s.ReceivedBytes != 0 || s.State != "missing" {
			t.Errorf("after a wrong digest: %+v %v", s, err)
		}
		put(0, "01234", "")
		put(5, "56789", "")
		put(5, "56789", "") // the answer was lost
		put(0, "X", WrongPosition)
		if _, err := r.d.PutInput(t.Context(), InputPrompt, 0, content); !errors.Is(err, &Error{Code: NotFound}) {
			t.Error(err)
		}
		r.is(Waiting)
		if _, err := r.d.PutSecret(t.Context(), "b", SealedSecret{}); !errors.Is(err, &Error{Code: NotFound}) {
			t.Error(err)
		}
		w.set(func() { w.fail["secret"] = &Error{Code: SecretUnreadable} })
		if _, err := r.d.PutSecret(t.Context(), "a", SealedSecret{}); !errors.Is(err, &Error{Code: SecretUnreadable}) {
			t.Error(err)
		}
		r.is(Waiting)
		w.set(func() { delete(w.fail, "secret") })
		if _, err := r.d.PutSecret(t.Context(), "a", SealedSecret{}); err != nil {
			t.Error(err)
		}
		r.is(Running)
		if string(w.given[InputFiles]) != string(content) || len(w.inputs) != 0 {
			t.Errorf("the machine got %q, kept is %v", w.given[InputFiles], w.inputs)
		}
		put(0, "X", WrongState)
		if _, err := r.d.PutSecret(t.Context(), "a", SealedSecret{}); !errors.Is(err, &Error{Code: WrongState}) {
			t.Error(err)
		}
		w.exits <- Exit{}
		r.ends(Completed, EndExited)
	})
}

func TestResultsAreLimited(t *testing.T) {
	for name, c := range map[string]struct {
		parts    map[PartName]string
		complete bool
		saved    int
	}{
		"in bounds":     {map[PartName]string{PartOutputs: "12345"}, true, 1},
		"too large":     {map[PartName]string{PartOutputs: "1234567"}, false, 0},
		"nobody asked":  {map[PartName]string{PartPatch: "1", PartOutputs: "1"}, false, 0},
		"an empty part": {map[PartName]string{PartOutputs: ""}, true, 1},
	} {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				w := newWorld()
				w.parts = c.parts
				r := drive(t, w, with(`"results":{"outputs":["/a"]}`))
				r.d.cfg.Limits.ResultBytes = 6
				w.exits <- Exit{}
				r.ends(Completed, EndExited)
				if w.result.Complete != c.complete || len(w.result.Parts) != c.saved || len(w.saved) != c.saved {
					t.Errorf("%+v %v", w.result, w.saved)
				}
				if c.complete != (r.err == nil) {
					t.Errorf("error %v", r.err)
				}
			})
		})
	}
}

func TestPolicyRefusal(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		w := newWorld()
		w.fail["fold"] = &Error{Code: PolicyRefused, Message: "No.", Details: map[string]any{"key": "run.image"}}
		run := drive(t, w, plainBody).ends(Failed, EndNotStarted)
		if run.Failure.Code != PolicyRefused || run.Failure.Details["key"] != "run.image" {
			t.Errorf("%+v", run.Failure)
		}
		w = newWorld()
		w.fail["start"] = errors.New("a word of the program")
		r := drive(t, w, plainBody)
		run = r.ends(Failed, EndNotStarted)
		if strings.Contains(run.Failure.Message, "word") || !strings.Contains(r.err.Error(), "word") {
			t.Errorf("%+v %v", run.Failure, r.err)
		}
		i := slices.IndexFunc(w.logs, func(r Record) bool { return r.Attrs["step"] == "closed" })
		if i < 0 || w.logs[i].Attrs["reason"] != "not-started" {
			t.Errorf("%+v", w.logs)
		}
		tooLong := maxMinutes + 1
		w = newWorld()
		w.terms.MaxMinutes = &tooLong
		drive(t, w, plainBody).ends(Failed, EndNotStarted)
	})
}

func TestNewRefusesWhatItCannotDo(t *testing.T) {
	d := DigestOf(nil)
	for name, body := range map[string]string{
		"an agent":           `{"program":{"kind":"agent","agent":"x"},"interaction":"terminal","life":"task"}`,
		"a saved state":      with(`"resumes":"run_01ARYZ6S410000000000000000"`),
		"a cluster's secret": with(`"secrets":[{"name":"a","use":{"hosts":["example.com"],"header":"x"},"source":{"kubernetes_secret":{"name":"a","key":"b"}}}]`),
		"a cluster's text":   with(`"inputs":{"environment":{"kubernetes_secret":{"name":"a","key":"b"}}}`),
		"a large archive":    with(`"inputs":{"files":{"kind":"archive","bytes":99999999999,"digest":"` + d + `"}}`),
	} {
		req, _, err := ParseRequest([]byte(body))
		if err != nil {
			t.Fatal(name, err)
		}
		w := newWorld()
		if _, err := New(Config{
			Clock: SystemClock{}, Guest: fakeGuest{w}, Gateway: fakeGateway{w}, Store: fakeStore{w}, Policy: fakePolicy{w},
			Limits: DefaultLimits(), Request: req, Run: Run{State: Preparing},
		}); err == nil {
			t.Errorf("%s was taken", name)
		}
	}
}

// What only the machine says of the end of a program is named as such in the record.
func TestTheEndNamesWhatTheMachineSaid(t *testing.T) {
	for name, c := range map[string]struct {
		exit Exit
		want string
	}{
		"a status": {Exit{Status: 3}, "[exit reason]"},
		"a signal": {Exit{Status: 137, Signal: "SIGKILL"}, "[reason signal]"},
	} {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				w := newWorld()
				r := drive(t, w, plainBody)
				synctest.Wait()
				w.exits <- c.exit
				<-r.done
				var got string
				for _, l := range w.logs {
					if l.Attrs["step"] == "closed" {
						got = fmt.Sprint(l.Attrs["fromGuest"])
					}
				}
				if got != c.want {
					t.Errorf("fromGuest is %s, not %s", got, c.want)
				}
			})
		})
	}
}

// A record that is tried again has the ID of the first try, so that a store can keep it once.
func TestASecondTryIsTheSameRecord(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		w := newWorld()
		w.at["log:end"] = func() { time.Sleep(7 * time.Second) }
		r := drive(t, w, plainBody)
		synctest.Wait()
		w.exits <- Exit{}
		<-r.done
		time.Sleep(20 * time.Second)
		w.mu.Lock()
		defer w.mu.Unlock()
		ids := map[string]bool{}
		for _, l := range w.logs {
			if l.Attrs["marker"] == "end" {
				ids[l.ID] = true
			}
		}
		if len(ids) != 1 || ids[""] {
			t.Errorf("the end was written as %v", ids)
		}
	})
}

// Where the cluster's rule does not cover the machine's own node, only the pod's filter holds there, and root can
// undo that one. The run starts, its record says so, and nobody gets root.
func TestNoRootWithoutTheWallToTheOwnNode(t *testing.T) {
	for _, c := range []struct {
		wall NodeWall
		text string
	}{
		{NodeWall{State: NodeCovered}, ""},
		{NodeWall{State: NodeOpen}, "Wall 3 does not cover the machine's own node."},
		{NodeWall{State: NodeOpen, Reached: []string{"api-server"}}, "Wall 3 does not cover the machine's own node. The machine reaches there: api-server."},
		{NodeWall{State: NodeUnknown}, "It is not known whether wall 3 covers the machine's own node."},
		{NodeWall{}, "It is not known whether wall 3 covers the machine's own node."},
	} {
		synctest.Test(t, func(t *testing.T) {
			w := newWorld()
			wall, text := c.wall, c.text
			w.node = wall
			r := drive(t, w, plainBody)
			r.is(Running)
			var e *Error
			if err := r.d.GrantRoot(); !errors.As(err, &e) || e.Code != NotOffered || (text != "") != (e.Details["wall"] == "node") {
				t.Errorf("%v: %v", wall, err)
			} else if !strings.Contains(e.Message, text) {
				t.Errorf("%v: the reason is %q", wall, e.Message)
			}
			var said string
			for _, l := range w.logs {
				if l.ID == OwnNodeRecord && wall.State == NodeOpen || l.ID == OwnNodeUnknownRecord && wall.State != NodeOpen {
					said = l.Summary
				}
			}
			if said != text {
				t.Errorf("%v: the record says %q", wall, said)
			}
			w.exits <- Exit{}
			<-r.done
		})
	}
}

// Output over its limit is told where the exec closes: the whole count, and how much of it is there.
func TestTheRecordNamesOutputThatWasCut(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		w := newWorld()
		r := drive(t, w, plainBody)
		kept := int64(3)
		w.exits <- Exit{Stdout: StreamTotal{Bytes: 5, Digest: "sha384:x"}, StdoutKept: &kept}
		<-r.done
		for _, l := range w.logs {
			if a := l.Attrs; a["step"] == "closed" {
				if _, other := a["stderrKept"]; a["cut"] != true || a["stdoutKept"] != kept || a["stdoutBytes"] != int64(5) || a["stdoutDigest"] != "sha384:x" || other {
					t.Errorf("%v", a)
				}
			}
		}
		if w.result.Complete {
			t.Error("the result is called complete")
		}
	})
}

// A secret that is on the cluster is held from the start, for a keeper that takes such values. A sealed one is still
// waited for, and a driver without the word takes none.
func TestASecretOfTheClusterIsNotWaitedFor(t *testing.T) {
	given := `{"name":"a","use":{"hosts":["example.com"],"header":"x"},"source":{"kubernetes_secret":{"name":"a","key":"b"}}}`
	sealed := `{"name":"c","use":{"hosts":["example.org"],"header":"x"}}`
	takes := func(c *Config) { c.Given = true }
	synctest.Test(t, func(t *testing.T) {
		r := driveWith(t, newWorld(), with(`"secrets":[`+given+`]`), takes)
		r.is(Running)
		if strings.Contains(r.steps(), "waiting") || !r.d.Supplied() {
			t.Errorf("the run waited: %s", r.steps())
		}
		r.d.Stop(context.Background(), asker)
		r.ends(Interrupted, EndStopped)
	})
	synctest.Test(t, func(t *testing.T) {
		r := driveWith(t, newWorld(), with(`"secrets":[`+given+`,`+sealed+`]`), takes)
		r.is(Waiting)
		now, _ := r.d.Run()
		if got := now.WaitingFor.Secrets; len(got) != 2 || got[0].State != "held" || got[1].State != "missing" {
			t.Errorf("%+v", got)
		}
		r.d.Stop(context.Background(), asker)
		r.ends(Interrupted, EndStopped)
	})
	// The word opens nothing else.
	req, _, err := ParseRequest([]byte(with(`"inputs":{"environment":{"kubernetes_secret":{"name":"a","key":"b"}}}`)))
	if err != nil {
		t.Fatal(err)
	}
	for name, r := range map[string]Request{"a text of the cluster": req} {
		if err := drivable(r, true, false, false); err == nil {
			t.Error(name, "was taken")
		}
	}
}

// The stages are together the whole time of the start. One that nobody saw is in the next one.
func TestTheStagesOfTheStart(t *testing.T) {
	for name, one := range map[string]struct {
		change func(*Config, time.Time)
		want   string
	}{
		"all seen": {func(c *Config, at time.Time) {
			c.Prepared, c.Greeted = at.Add(2*time.Second), func() time.Time { return at.Add(8 * time.Second) }
		}, "[map[ms:2000 stage:namespace] map[ms:3000 stage:gateway] map[ms:3000 stage:machine] map[ms:2000 stage:proof] map[ms:4000 stage:files] map[ms:1000 stage:program]]"},
		"nothing from outside": {func(*Config, time.Time) {},
			"[map[ms:5000 stage:gateway] map[ms:5000 stage:proof] map[ms:4000 stage:files] map[ms:1000 stage:program]]"},
		"a clock that is ahead": {func(c *Config, at time.Time) { c.Prepared = at.Add(6 * time.Second) },
			"[map[ms:6000 stage:namespace] map[ms:0 stage:gateway] map[ms:4000 stage:proof] map[ms:4000 stage:files] map[ms:1000 stage:program]]"},
	} {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				w := newWorld()
				for step, d := range map[string]time.Duration{"open": 5 * time.Second, "ready": 5 * time.Second, "base": 4 * time.Second, "start": time.Second} {
					w.at[step] = func() { time.Sleep(d) }
				}
				r := driveWith(t, w, with(`"results":{"changes":true}`), func(c *Config) { one.change(c, time.Now()) })
				time.Sleep(20 * time.Second)
				r.is(Running)
				log := w.logs[len(w.logs)-1]
				if got := fmt.Sprint(log.Attrs["stages"]); log.ID != "stages" || got != one.want || log.Attrs["ms"] != int64(15000) {
					t.Errorf("%s of %v", got, log.Attrs["ms"])
				}
				w.exits <- Exit{}
				r.ends(Completed, EndExited)
			})
		})
	}
}
