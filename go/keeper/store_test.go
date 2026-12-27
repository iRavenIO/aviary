package keeper

import (
	"context"
	"errors"
	"io"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/run"
)

// disk is a file whose next writes and syncs behave as a test wants.
type disk struct {
	mu   sync.Mutex
	sync func() error
	bad  error // the next write puts half of it down and fails
}

func (d *disk) set(f func()) { d.mu.Lock(); defer d.mu.Unlock(); f() }

type diskFile struct {
	spoolFile
	d *disk
}

func (f diskFile) Sync() error {
	f.d.mu.Lock()
	sync := f.d.sync
	f.d.mu.Unlock()
	if sync != nil {
		return sync()
	}
	return f.spoolFile.Sync()
}

func (f diskFile) WriteAt(b []byte, at int64) (int, error) {
	f.d.mu.Lock()
	err := f.d.bad
	f.d.bad = nil
	f.d.mu.Unlock()
	if err != nil {
		n, _ := f.spoolFile.WriteAt(b[:len(b)/2], at)
		return n, err
	}
	return f.spoolFile.WriteAt(b, at)
}

// under puts the disk below a spool.
func (d *disk) under(p *spool) {
	p.writing.Lock()
	defer p.writing.Unlock()
	open := p.open
	p.open = func(path string) (spoolFile, error) {
		f, err := open(path)
		return diskFile{f, d}, err
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	// The sender reads segment files without the lock, so a segment that it may hold is not changed: the spool gets
	// copies, and a list of what waits that names them.
	copies := map[*segment]*segment{}
	for i, s := range p.segments {
		c := *s
		c.file = diskFile{s.file, d}
		copies[s], p.segments[i] = &c, &c
	}
	p.waiting = slices.Clone(p.waiting)
	for i := range p.waiting {
		p.waiting[i].in = copies[p.waiting[i].in]
	}
}

// testStore gives a store whose sender runs, and its core.
var asker = run.Actor{Kind: "person", ID: "ann", VouchedBy: "cluster"}

func testStore(t *testing.T) (*store, *disk, *standCore) {
	t.Helper()
	s, err := newStore(t.TempDir()+"/s", 1<<20)
	if err != nil {
		t.Fatal(err)
	}
	c := &standCore{}
	s.sender = newSender(c, s, func(error) {})
	ctx, cancel := context.WithCancel(context.Background())
	go s.sender.run(ctx)
	t.Cleanup(func() { cancel(); _ = s.close() })
	d := &disk{}
	d.under(s.spool)
	return s, d, c
}

// flushed waits until the core has all, and gives its log.
func flushed(t *testing.T, s *store, c *standCore) string {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	if err := s.sender.flush(ctx, time.Minute); err != nil {
		t.Fatal(err)
	}
	return c.text()
}

func said(t *testing.T, s *store, want run.CutReason) {
	t.Helper()
	select {
	case r := <-s.Health():
		if r != want {
			t.Fatalf("the store says %q, not %q", r, want)
		}
	case <-time.After(time.Minute):
		t.Fatalf("the store does not say %q", want)
	}
}

// A disk that hangs is told while it hangs, also to the one who waits for his turn, and the packets stop then.
func TestAHangingDiskIsToldAtOnce(t *testing.T) {
	t.Parallel()
	s, d, _ := testStore(t)
	lost := make(chan bool, 4)
	s.logLost = func(b bool) { lost <- b }
	free := make(chan struct{})
	d.sync = func() error { <-free; return nil }
	done := make(chan error, 1)
	go func() { done <- s.Record(context.Background(), run.Record{Kind: "system"}) }()
	said(t, s, run.CutLogUnavailable)
	if !<-lost {
		t.Error("the valve is not told")
	}
	select {
	case <-done:
		t.Fatal("the record was safe before the disk had it")
	default:
	}
	close(free)
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	d.set(func() { d.sync = nil })
	if err := s.Record(context.Background(), run.Record{Kind: "system"}); err != nil {
		t.Fatal(err)
	}
	said(t, s, "")
}

// A second try waits for the first one, and is not a second record.
func TestARecordWithAnIDIsWrittenOnce(t *testing.T) {
	t.Parallel()
	s, d, c := testStore(t)
	free, began := make(chan struct{}), make(chan struct{}, 2)
	d.sync = func() error { began <- struct{}{}; <-free; return nil }
	done := make(chan error, 2)
	try := func() { done <- s.Record(context.Background(), run.Record{ID: "end", Kind: "lifecycle"}) }
	go try()
	<-began
	go try()
	time.Sleep(20 * time.Millisecond) // the second one waits now; when it does not yet, the test is only weaker
	close(free)
	if err := errors.Join(<-done, <-done); err != nil {
		t.Fatal(err)
	}
	b := flushed(t, s, c)
	if n := strings.Count(b, "\n"); n != 1 {
		t.Errorf("%d records", n)
	}
}

func TestAWriteAfterAFailedOneLeavesNothingBehind(t *testing.T) {
	t.Parallel()
	s, d, c := testStore(t)
	d.bad = errors.New("no space")
	long := run.Record{Kind: "system", Summary: strings.Repeat("x", 500)}
	if s.Record(context.Background(), long) == nil {
		t.Fatal("a failed write was taken for a record")
	}
	if err := s.Record(context.Background(), run.Record{Kind: "system"}); err != nil {
		t.Fatal(err)
	}
	b := flushed(t, s, c)
	if strings.Count(b, "\n") != 1 || !strings.HasSuffix(b, "}\n") {
		t.Errorf("the file has a rest of the failed write: %s", b)
	}
}

type badWriter struct{}

func (badWriter) Write([]byte) (int, error) { return 0, errors.New("no") }

func TestOutputThatIsNotKeptIsTold(t *testing.T) {
	t.Parallel()
	for name, c := range map[string]struct {
		to   func(*store) io.Writer
		want run.CutReason
	}{
		"the disk fails": {func(*store) io.Writer { return badWriter{} }, run.CutLogUnavailable},
		"the ceiling": {func(s *store) io.Writer {
			_, w, err := s.output("stdout", 3)
			if err != nil {
				t.Fatal(err)
			}
			return w
		}, ""},
	} {
		s, _, _ := testStore(t)
		o := newOutput(c.to(s), s.outputLost)
		o.copy(strings.NewReader("hello"))
		if c.want != "" {
			said(t, s, c.want)
		} else if len(s.Health()) != 0 || s.said != "" {
			t.Errorf("%s: the run would be cut off", name)
		}
		if n := o.total().Bytes; o.cut() == nil || n != 5 {
			t.Errorf("%s: cut %v, %d bytes", name, o.cut(), n)
		}
	}
}

// lateHello is a core whose first answer waits.
type lateHello struct {
	Core
	ready <-chan struct{}
}

func (l lateHello) Hello(ctx context.Context, h intake.Hello) (intake.Welcome, error) {
	<-l.ready
	return l.Core.Hello(ctx, h)
}

// The end of a run is told and the process goes, also when the disk never answers again.
func TestTheEndDoesNotWaitForTheDisk(t *testing.T) {
	t.Parallel()
	// The disk is put below the spool while the sender waits for its first answer, so before it reads any file.
	ready, stuck, free := make(chan struct{}), &atomic.Bool{}, make(chan struct{})
	b := newBench(t, request, &guest{onStart: stays}, func(c *Config) {
		c.Limits.EndLog, c.Limits.RetryLog = time.Second, time.Second
		c.Core = lateHello{c.Core, ready}
	})
	t.Cleanup(func() { close(free) })
	(&disk{sync: func() error {
		if stuck.Load() {
			<-free
		}
		return nil
	}}).under(b.k.store.spool)
	close(ready)
	b.until(run.Running)
	stuck.Store(true)
	b.cancel()
	<-b.done
	done := make(chan error, 1)
	go func() {
		err := b.k.LogFault()
		b.k.Close()
		done <- err
	}()
	select {
	case err := <-done:
		if err == nil {
			t.Error("the log is called whole")
		}
	case <-time.After(30 * time.Second):
		t.Fatal("the end waits for the disk")
	}
}

// The alert of a wall stands before the end marker, however often it had to be tried.
func TestAnAlertIsTriedAgain(t *testing.T) {
	t.Parallel()
	for name, c := range map[string]struct {
		end   bool // the end can be written
		whole bool
	}{"the disk comes back": {true, true}, "it does not": {false, false}} {
		s, d, core := testStore(t)
		var bad atomic.Bool
		d.sync = func() error {
			if bad.Load() {
				return errors.New("no")
			}
			return nil
		}
		rec := func(id string) error {
			return s.Record(context.Background(), run.Record{
				ID: id, Kind: "lifecycle", Actor: &asker, Attrs: map[string]any{"marker": id, "state": "completed", "heartbeatSeconds": int64(30)},
			})
		}
		if err := rec("start"); err != nil {
			t.Fatal(err)
		}
		bad.Store(true)
		s.fallen(Fall{Why: "a test"})
		if s.fault() == nil {
			t.Errorf("%s: the alert is not missed", name)
		}
		bad.Store(!c.end)
		if err := rec("end"); (err == nil) != c.end {
			t.Fatal(err)
		}
		if c.whole {
			flushed(t, s, core)
		}
		if err := s.fault(); (err == nil) != c.whole {
			t.Errorf("%s: %v", name, err)
		}
		if c.whole {
			if flushed(t, s, core); core.words() != "start wall end" {
				t.Errorf("%s: %s", name, core.words())
			}
		}
	}
}
