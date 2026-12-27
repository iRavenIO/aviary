package run

import (
	"errors"
	"os"
	"slices"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// fakeFlush is a FlushOps over a process list. Nothing reaches the kernel.
// Stop marks the process stopped (state T), as the kernel would.
type fakeFlush struct {
	mu      sync.Mutex
	procs   []ProcInfo
	stopped []int
	synced  []string
	syncErr error
	// syncErrs and syncHangs act on one path only. A hanging sync ends when
	// the channel closes.
	syncErrs  map[string]error
	syncHangs map[string]chan struct{}
	listErr   error
	failStop  map[int]bool
	forkOnce  *ProcInfo // added to the list after the first Stop
	listCalls int
	// forkChain: each Stop adds the next process of the chain, a child the
	// stopped process forked just before the signal reached it.
	forkChain []ProcInfo
	// forkForever: each Stop adds a new running child of the run.
	forkForever bool
	nextPid     int
	// reuse: when StartTime is asked for this pid, the process has ended and
	// its number now belongs to this other process.
	reuse map[int]ProcInfo
	// clock is the fake time; each Now call moves it on by tick.
	clock    time.Time
	tick     time.Duration
	nowCalls int
}

func (f *fakeFlush) Now() time.Time {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.nowCalls++
	f.clock = f.clock.Add(f.tick)
	return f.clock
}

func (f *fakeFlush) StartTime(pid int) (uint64, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if n, ok := f.reuse[pid]; ok {
		delete(f.reuse, pid)
		for i := range f.procs {
			if f.procs[i].Pid == pid {
				f.procs[i] = n
			}
		}
	}
	for _, p := range f.procs {
		if p.Pid == pid {
			return p.Start, nil
		}
	}
	return 0, syscall.ESRCH
}

func (f *fakeFlush) Processes() ([]ProcInfo, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.listCalls++
	if f.listErr != nil {
		return nil, f.listErr
	}
	return slices.Clone(f.procs), nil
}

func (f *fakeFlush) Stop(pid int) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.failStop[pid] {
		return syscall.ESRCH
	}
	f.stopped = append(f.stopped, pid)
	for i := range f.procs {
		if f.procs[i].Pid == pid {
			f.procs[i].State = 'T'
		}
	}
	if f.forkOnce != nil {
		f.procs = append(f.procs, *f.forkOnce)
		f.forkOnce = nil
	}
	if len(f.forkChain) > 0 {
		f.procs = append(f.procs, f.forkChain[0])
		f.forkChain = f.forkChain[1:]
	}
	if f.forkForever {
		if f.nextPid == 0 {
			f.nextPid = agentPid + 100
		}
		f.nextPid++
		f.procs = append(f.procs, ProcInfo{Pid: f.nextPid, Pgrp: agentPid, Session: agentPid, UID: runUID(), State: 'R'})
	}
	return nil
}

func (f *fakeFlush) Syncfs(p string) error {
	f.mu.Lock()
	f.synced = append(f.synced, p)
	hang, err := f.syncHangs[p], f.syncErr
	if err == nil {
		err = f.syncErrs[p]
	}
	f.mu.Unlock()
	if hang != nil {
		<-hang
	}
	return err
}

func (f *fakeFlush) syncs() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return slices.Clone(f.synced)
}

// allSyncs is the share first, then the VM's own disk.
func allSyncs(r *Runner) []string {
	return []string{ShareMount, "/", r.conf.GuestUser.Home}
}

func (f *fakeFlush) stops() []int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return slices.Clone(f.stopped)
}

const (
	agentPid  = 4242 // the agent: group leader and session leader
	otherUID  = 0    // root's processes are never the run's
	strangers = 7000
)

// flushEnv is a configured runner whose agent "runs" as agentPid. No process
// is started and no signal leaves the test: Kill and Sessions are fakes.
func flushEnv(t *testing.T, ops *fakeFlush, configure bool) *Runner {
	t.Helper()
	e := newEnv(t, func(c *Config) {
		c.Flush = ops
		c.Kill = func(int, syscall.Signal) error { return nil }
		c.Sessions = noSessions{}
	})
	if configure {
		e.configure(nil, "/bin/true")
		e.r.mu.Lock()
		e.r.pgid = agentPid
		e.r.mu.Unlock()
		t.Cleanup(func() {
			e.r.mu.Lock()
			e.r.pgid = 0
			e.r.mu.Unlock()
		})
	}
	return e.r
}

type noSessions struct{}

func (noSessions) KillSession(int) error { return nil }

func runUID() int { return os.Getuid() }

func TestFlushBeforeConfigureRunIsRefused(t *testing.T) {
	ops := &fakeFlush{procs: []ProcInfo{{Pid: agentPid, Pgrp: agentPid, Session: agentPid, UID: runUID()}}}
	r := flushEnv(t, ops, false)
	_, err := r.Flush(proto.Flush{Token: "ck_01"})
	if !errors.Is(err, ErrRefused) {
		t.Fatalf("flush before configureRun gave %v, want ErrRefused", err)
	}
	if len(ops.stops()) != 0 || len(ops.synced) != 0 || ops.listCalls != 0 {
		t.Fatalf("a refused flush touched the system: stops %v, syncs %v", ops.stops(), ops.synced)
	}
}

func TestFlushWithABadTokenIsRefused(t *testing.T) {
	ops := &fakeFlush{}
	r := flushEnv(t, ops, true)
	for _, token := range []string{"", "a b", "../x", string(make([]byte, proto.IdentifierBytes+1))} {
		if _, err := r.Flush(proto.Flush{Token: token}); !errors.Is(err, ErrRefused) {
			t.Errorf("token %q gave %v, want ErrRefused", token, err)
		}
	}
	if len(ops.stops()) != 0 || len(ops.synced) != 0 {
		t.Fatal("a refused flush touched the system")
	}
}

func TestFlushStopsTheRunsProcessesAndSyncsTheShare(t *testing.T) {
	self := os.Getpid()
	ops := &fakeFlush{procs: []ProcInfo{
		{Pid: 1, Pgrp: 1, Session: 1, UID: otherUID},
		// The guest itself, made to look like a process of the run: it must
		// still never be stopped.
		{Pid: self, Pgrp: agentPid, Session: agentPid, UID: runUID()},
		{Pid: agentPid, Pgrp: agentPid, Session: agentPid, UID: runUID()},
		{Pid: agentPid + 1, Pgrp: agentPid + 1, Session: agentPid, UID: runUID()},     // own group, same session
		{Pid: agentPid + 2, Pgrp: agentPid + 2, Session: agentPid + 2, UID: runUID()}, // left with setsid
		{Pid: strangers, Pgrp: strangers, Session: strangers, UID: otherUID},
	}}
	r := flushEnv(t, ops, true)
	got, err := r.Flush(proto.Flush{Token: "ck_01"})
	if err != nil {
		t.Fatal(err)
	}
	want := proto.Flushed{Token: "ck_01", Frozen: 3, Synced: true}
	if got != want {
		t.Fatalf("flushed %+v, want %+v", got, want)
	}
	stops := ops.stops()
	slices.Sort(stops)
	if !slices.Equal(stops, []int{agentPid, agentPid + 1, agentPid + 2}) {
		t.Fatalf("stopped %v", stops)
	}
	if slices.Contains(stops, self) || slices.Contains(stops, 1) || slices.Contains(stops, strangers) {
		t.Fatalf("stopped the guest, PID 1 or a process outside the run: %v", stops)
	}
	if !slices.Equal(ops.syncs(), allSyncs(r)) {
		t.Fatalf("syncfs on %v, want %v", ops.synced, allSyncs(r))
	}
	if err := got.Validate(); err != nil {
		t.Fatalf("the answer does not validate: %v", err)
	}
}

func TestFlushNeverStopsTheGuestOrPIDOne(t *testing.T) {
	self := os.Getpid()
	// Every process here matches the run by group, session and user.
	ops := &fakeFlush{procs: []ProcInfo{
		{Pid: 0, Pgrp: agentPid, Session: agentPid, UID: runUID()},
		{Pid: 1, Pgrp: agentPid, Session: agentPid, UID: runUID()},
		{Pid: self, Pgrp: agentPid, Session: agentPid, UID: runUID()},
		{Pid: -agentPid, Pgrp: agentPid, Session: agentPid, UID: runUID()},
	}}
	r := flushEnv(t, ops, true)
	got, err := r.Flush(proto.Flush{Token: "ck_01"})
	if err != nil {
		t.Fatal(err)
	}
	if got.Frozen != 0 || len(ops.stops()) != 0 {
		t.Fatalf("frozen %d, stopped %v", got.Frozen, ops.stops())
	}
}

func TestFlushAfterTheAgentEndedFreezesWhatTheUserLeft(t *testing.T) {
	ops := &fakeFlush{procs: []ProcInfo{
		{Pid: 900, Pgrp: 900, Session: 900, UID: runUID()},
		{Pid: 901, Pgrp: 901, Session: 901, UID: otherUID},
	}}
	r := flushEnv(t, ops, true)
	r.mu.Lock()
	r.pgid = 0 // collected: finish clears it
	r.mu.Unlock()
	got, err := r.Flush(proto.Flush{Token: "ck_01"})
	if err != nil {
		t.Fatal(err)
	}
	if got.Frozen != 1 || !slices.Equal(ops.stops(), []int{900}) {
		t.Fatalf("frozen %d, stopped %v", got.Frozen, ops.stops())
	}
}

func TestFlushFindsAChildForkedDuringTheScan(t *testing.T) {
	ops := &fakeFlush{
		procs:    []ProcInfo{{Pid: agentPid, Pgrp: agentPid, Session: agentPid, UID: runUID()}},
		forkOnce: &ProcInfo{Pid: agentPid + 9, Pgrp: agentPid, Session: agentPid, UID: runUID()},
	}
	r := flushEnv(t, ops, true)
	got, err := r.Flush(proto.Flush{Token: "ck_01"})
	if err != nil {
		t.Fatal(err)
	}
	if got.Frozen != 2 {
		t.Fatalf("frozen %d, stopped %v", got.Frozen, ops.stops())
	}
}

func TestFlushReportsASyncfsFailure(t *testing.T) {
	ops := &fakeFlush{
		procs:   []ProcInfo{{Pid: agentPid, Pgrp: agentPid, Session: agentPid, UID: runUID()}},
		syncErr: syscall.EIO,
	}
	r := flushEnv(t, ops, true)
	got, err := r.Flush(proto.Flush{Token: "ck_01"})
	if err != nil {
		t.Fatal(err)
	}
	if got != (proto.Flushed{Token: "ck_01", Frozen: 1, Synced: false}) {
		t.Fatalf("flushed %+v", got)
	}
}

func TestFlushAnswersWhenTheProcessListFails(t *testing.T) {
	ops := &fakeFlush{listErr: errors.New("no /proc")}
	r := flushEnv(t, ops, true)
	got, err := r.Flush(proto.Flush{Token: "ck_01"})
	if err != nil {
		t.Fatal(err)
	}
	if got != (proto.Flushed{Token: "ck_01", Frozen: 0, Synced: true}) {
		t.Fatalf("flushed %+v", got)
	}
}

func TestASecondFlushAnswersAgain(t *testing.T) {
	ops := &fakeFlush{
		procs: []ProcInfo{
			{Pid: agentPid, Pgrp: agentPid, Session: agentPid, UID: runUID()},
			{Pid: agentPid + 1, Pgrp: agentPid, Session: agentPid, UID: runUID()},
			{Pid: agentPid + 2, Pgrp: agentPid, Session: agentPid, UID: runUID()},
		},
		failStop: map[int]bool{},
	}
	r := flushEnv(t, ops, true)
	first, err := r.Flush(proto.Flush{Token: "ck_01"})
	if err != nil {
		t.Fatal(err)
	}
	// One process ended between the two flushes.
	ops.mu.Lock()
	ops.failStop[agentPid+2] = true
	ops.mu.Unlock()
	second, err := r.Flush(proto.Flush{Token: "ck_02"})
	if err != nil {
		t.Fatal(err)
	}
	// The first flush left all three stopped, so the second finds nothing
	// running and sends no signal.
	if first != (proto.Flushed{Token: "ck_01", Frozen: 3, Synced: true}) ||
		second != (proto.Flushed{Token: "ck_02", Frozen: 0, Synced: true}) {
		t.Fatalf("first %+v, second %+v", first, second)
	}
	if want := append(allSyncs(r), allSyncs(r)...); !slices.Equal(ops.syncs(), want) {
		t.Fatalf("syncfs on %v", ops.syncs())
	}
}

func TestFlushFreezesAForkChainLongerThanFiveRounds(t *testing.T) {
	// Each process forks a child just before its SIGSTOP lands, so each round
	// finds one new process. Twelve rounds are needed; the old freeze read the
	// list five times and answered success with a child still running.
	var chain []ProcInfo
	for i := 1; i <= 12; i++ {
		chain = append(chain, ProcInfo{Pid: agentPid + i, Pgrp: agentPid, Session: agentPid, UID: runUID(), State: 'R'})
	}
	ops := &fakeFlush{
		procs:     []ProcInfo{{Pid: agentPid, Pgrp: agentPid, Session: agentPid, UID: runUID(), State: 'R'}},
		forkChain: chain,
		tick:      time.Millisecond,
	}
	r := flushEnv(t, ops, true)
	got, err := r.Flush(proto.Flush{Token: "ck_01"})
	if err != nil {
		t.Fatal(err)
	}
	if got != (proto.Flushed{Token: "ck_01", Frozen: 13, Synced: true}) {
		t.Fatalf("flushed %+v, stopped %v", got, ops.stops())
	}
	ops.mu.Lock()
	defer ops.mu.Unlock()
	for _, p := range ops.procs {
		if p.State != 'T' {
			t.Fatalf("process %d still runs after a successful flush", p.Pid)
		}
	}
}

func TestFlushFailsWhenTheTimeLimitEndsTheFreeze(t *testing.T) {
	// A program that forks without end never gives a quiet round. The flush
	// must not answer flushed: the host then records an incomplete checkpoint.
	ops := &fakeFlush{
		procs:       []ProcInfo{{Pid: agentPid, Pgrp: agentPid, Session: agentPid, UID: runUID(), State: 'R'}},
		forkForever: true,
		tick:        50 * time.Millisecond,
	}
	r := flushEnv(t, ops, true)
	got, err := r.Flush(proto.Flush{Token: "ck_01"})
	if err == nil {
		t.Fatalf("flush answered %+v with a process still running", got)
	}
	if errors.Is(err, ErrRefused) || !strings.Contains(err.Error(), "still run") {
		t.Fatalf("error %v", err)
	}
	if got != (proto.Flushed{}) {
		t.Fatalf("a failed flush also gave an answer: %+v", got)
	}
	// The share is synced all the same: it costs nothing and saves writes.
	if !slices.Equal(ops.syncs(), allSyncs(r)) {
		t.Fatalf("syncfs on %v", ops.synced)
	}
	// The loop ended on the clock: 2 s at 50 ms a call is about 40 rounds.
	if ops.listCalls < 2 || ops.listCalls > 60 {
		t.Fatalf("%d rounds", ops.listCalls)
	}
}

func TestFlushWithAStillClockStopsAtAQuietRound(t *testing.T) {
	// The clock never moves: only a quiet round can end the loop.
	ops := &fakeFlush{procs: []ProcInfo{
		{Pid: agentPid, Pgrp: agentPid, Session: agentPid, UID: runUID(), State: 'S'},
		{Pid: agentPid + 1, Pgrp: agentPid, Session: agentPid, UID: runUID(), State: 'D'},
	}}
	r := flushEnv(t, ops, true)
	got, err := r.Flush(proto.Flush{Token: "ck_01"})
	if err != nil || got.Frozen != 2 || ops.listCalls != 2 {
		t.Fatalf("flushed %+v, err %v, %d rounds", got, err, ops.listCalls)
	}
}

func TestFlushSkipsProcessesThatCannotRun(t *testing.T) {
	ops := &fakeFlush{procs: []ProcInfo{
		{Pid: agentPid, Pgrp: agentPid, Session: agentPid, UID: runUID(), State: 'T'},
		{Pid: agentPid + 1, Pgrp: agentPid, Session: agentPid, UID: runUID(), State: 't'},
		{Pid: agentPid + 2, Pgrp: agentPid, Session: agentPid, UID: runUID(), State: 'Z'},
		{Pid: agentPid + 3, Pgrp: agentPid, Session: agentPid, UID: runUID(), State: 'X'},
		{Pid: agentPid + 4, Pgrp: agentPid, Session: agentPid, UID: runUID(), State: 'R'},
	}}
	r := flushEnv(t, ops, true)
	got, err := r.Flush(proto.Flush{Token: "ck_01"})
	if err != nil {
		t.Fatal(err)
	}
	if got.Frozen != 1 || !slices.Equal(ops.stops(), []int{agentPid + 4}) {
		t.Fatalf("frozen %d, stopped %v", got.Frozen, ops.stops())
	}
}

func TestFlushDoesNotStopAReusedPidOfRoot(t *testing.T) {
	// Between the listing and the signal, the run's process ends and root's
	// new process gets its number. The start time differs, so no signal is
	// sent; the next round sees a root process and leaves it alone.
	ops := &fakeFlush{
		procs: []ProcInfo{{Pid: agentPid + 5, Pgrp: agentPid, Session: agentPid, UID: runUID(), State: 'R', Start: 100}},
		reuse: map[int]ProcInfo{agentPid + 5: {Pid: agentPid + 5, Pgrp: strangers, Session: strangers, UID: otherUID, State: 'R', Start: 200}},
	}
	r := flushEnv(t, ops, true)
	got, err := r.Flush(proto.Flush{Token: "ck_01"})
	if err != nil {
		t.Fatal(err)
	}
	if got.Frozen != 0 || len(ops.stops()) != 0 {
		t.Fatalf("stopped a reused pid: frozen %d, stopped %v", got.Frozen, ops.stops())
	}
}

func TestFlushStopsAReusedPidThatIsStillOfTheRun(t *testing.T) {
	ops := &fakeFlush{
		procs: []ProcInfo{{Pid: agentPid + 5, Pgrp: agentPid, Session: agentPid, UID: runUID(), State: 'R', Start: 100}},
		reuse: map[int]ProcInfo{agentPid + 5: {Pid: agentPid + 5, Pgrp: agentPid, Session: agentPid, UID: runUID(), State: 'R', Start: 300}},
	}
	r := flushEnv(t, ops, true)
	got, err := r.Flush(proto.Flush{Token: "ck_01"})
	if err != nil {
		t.Fatal(err)
	}
	if got.Frozen != 1 || ops.listCalls < 2 {
		t.Fatalf("frozen %d after %d rounds", got.Frozen, ops.listCalls)
	}
}

func TestParseStat(t *testing.T) {
	tail := " 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 987654 1 2"
	st, ok := parseStat("12 (a) b) c) S 1 34 56" + tail)
	if !ok || st.Pgrp != 34 || st.Session != 56 || st.State != 'S' || st.Start != 987654 {
		t.Fatalf("got %+v %t", st, ok)
	}
	for _, bad := range []string{
		"", "12 a S 1 2 3", "12 (a) S 1 2", "12 (a) S 1 x 3" + tail,
		"12 (a) S 1 2 3 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0",    // no start time
		"12 (a) S 1 2 3 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 -5", // negative start time
		"12 (a) SR 1 2 3" + tail,                          // state is one letter
	} {
		if _, ok := parseStat(bad); ok {
			t.Errorf("%q was read", bad)
		}
	}
}

func TestFlushReportsADiskThatCouldNotBeSynced(t *testing.T) {
	for _, path := range []string{"/", "home"} {
		ops := &fakeFlush{}
		r := flushEnv(t, ops, true)
		failing := path
		if path == "home" {
			failing = r.conf.GuestUser.Home
		}
		ops.syncErrs = map[string]error{failing: errors.New("no space")}
		got, err := r.Flush(proto.Flush{Token: "ck_01"})
		if err != nil {
			t.Fatal(err)
		}
		if got != (proto.Flushed{Token: "ck_01"}) {
			t.Fatalf("%s: flushed %+v", path, got)
		}
		if !slices.Equal(ops.syncs(), allSyncs(r)) {
			t.Fatalf("%s: syncfs on %v", path, ops.syncs())
		}
	}
}

func TestASlowDiskDoesNotCostTheAnswer(t *testing.T) {
	hang := make(chan struct{})
	defer close(hang)
	// Now is asked at the start, twice by the freeze at most and once for the
	// time that is left: 10 ms or more of the 4 s remain, never all of it.
	ops := &fakeFlush{
		tick:      (flushAnswerLimit - 10*time.Millisecond) / 2,
		syncHangs: map[string]chan struct{}{"/": hang},
	}
	r := flushEnv(t, ops, true)
	answered := make(chan proto.Flushed, 1)
	go func() {
		got, err := r.Flush(proto.Flush{Token: "ck_01"})
		if err != nil {
			t.Error(err)
		}
		answered <- got
	}()
	select {
	case got := <-answered:
		if got.Synced {
			t.Fatal("a disk that was not synced was reported as synced")
		}
	case <-time.After(time.Minute):
		t.Fatal("the flush waited for the disk")
	}
	if s := ops.syncs(); len(s) < 2 || s[0] != ShareMount {
		t.Fatalf("syncfs on %v", s)
	}
}

func TestADiskSyncWithNoTimeLeftIsNotStarted(t *testing.T) {
	ops := &fakeFlush{tick: flushAnswerLimit}
	r := flushEnv(t, ops, true)
	got, err := r.Flush(proto.Flush{Token: "ck_01"})
	if err != nil || got.Synced {
		t.Fatalf("flushed %+v, %v", got, err)
	}
	if !slices.Equal(ops.syncs(), []string{ShareMount}) {
		t.Fatalf("syncfs on %v", ops.syncs())
	}
}
