package regcache

import (
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// waitFor polls cond for up to 10 seconds.
func waitFor(t *testing.T, what string, cond func() bool) {
	t.Helper()
	for deadline := time.Now().Add(10 * time.Second); !cond(); time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
	}
}

func (e *env) flights() int {
	e.s.mu.Lock()
	defer e.s.mu.Unlock()
	return len(e.s.flights)
}

// doCtx serves one request with a context the test can cancel.
func (e *env) doCtx(ctx context.Context, target string) *httptest.ResponseRecorder {
	rec := httptest.NewRecorder()
	e.s.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, target, nil).WithContext(ctx))
	return rec
}

// Negative (review of K2, S1): a fill that would leave less than the floor
// free is refused with 507 and nothing is written.
func TestFillRefusedBelowFreeFloor(t *testing.T) {
	f := newFake(t)
	blob := []byte("twelve bytes")
	d := digest(blob)
	f.blobs[d] = blob
	e := newEnv(t, f, "", 0)
	e.s.cfg.FreeBytes = func(string) (int64, error) { return DefaultMinFreeBytes + int64(len(blob)) - 1, nil }
	rec := e.do(http.MethodGet, "/v2/a/blobs/"+d)
	if rec.Code != http.StatusInsufficientStorage {
		t.Fatalf("status %d, want 507", rec.Code)
	}
	if n := countFiles(t, filepath.Join(e.root, "blobs")) + countFiles(t, filepath.Join(e.root, "tmp")); n != 0 {
		t.Fatalf("%d files written", n)
	}
	e.s.cfg.FreeBytes = func(string) (int64, error) { return DefaultMinFreeBytes + int64(len(blob)), nil }
	if rec := e.do(http.MethodGet, "/v2/a/blobs/"+d); rec.Code != 200 {
		t.Fatalf("at the floor exactly: %d", rec.Code)
	}
	e.s.cfg.FreeBytes = func(string) (int64, error) { return 0, os.ErrPermission }
	if _, err := e.s.reserve(1); err == nil {
		t.Fatal("a fill went on when the free space could not be read")
	}
}

// Negative: running fills count against the floor, and an unknown size
// claims the whole blob limit.
func TestReserveCountsRunningFills(t *testing.T) {
	e := newEnv(t, newFake(t), "", 1000)
	e.s.cfg.FreeBytes = func(string) (int64, error) { return DefaultMinFreeBytes + 1500, nil }
	rel, err := e.s.reserve(1000)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := e.s.reserve(600); err == nil {
		t.Fatal("two fills passed the floor together")
	}
	if _, err := e.s.reserve(-1); err == nil {
		t.Fatal("an unknown size claimed less than the blob limit")
	}
	rel()
	if _, err := e.s.reserve(-1); err != nil {
		t.Fatalf("after release: %v", err)
	}
}

// Negative: a download nobody waits for any more is cancelled upstream and
// leaves no file; a later request starts a new one.
func TestFillCancelledWhenTheClientLeaves(t *testing.T) {
	f := newFake(t)
	blob := []byte(strings.Repeat("big", 1000))
	d := digest(blob)
	f.blobs[d] = blob
	f.hold = make(chan struct{})
	e := newEnv(t, f, "", 0)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan int)
	go func() { done <- e.doCtx(ctx, "/v2/a/blobs/"+d).Code }()
	waitFor(t, "the upstream GET", func() bool { return f.inflight.Load() == 1 })
	cancel()
	<-done
	waitFor(t, "the upstream cancel", func() bool { return f.cancelled.Load() == 1 })
	waitFor(t, "the flight to end", func() bool { return e.flights() == 0 })
	if n := countFiles(t, filepath.Join(e.root, "blobs")); n != 0 {
		t.Fatalf("%d blob files after the cancel", n)
	}
	close(f.hold)
	if rec := e.do(http.MethodGet, "/v2/a/blobs/"+d); rec.Code != 200 || f.blobGets.Load() != 2 {
		t.Fatalf("new request: %d, gets %d", rec.Code, f.blobGets.Load())
	}
}

// The download goes on while another request still waits for it.
func TestFillGoesOnWhileAnotherWaits(t *testing.T) {
	f := newFake(t)
	blob := []byte("shared layer")
	d := digest(blob)
	f.blobs[d] = blob
	f.hold = make(chan struct{})
	e := newEnv(t, f, "", 0)
	ctx, cancel := context.WithCancel(context.Background())
	first := make(chan int)
	go func() { first <- e.doCtx(ctx, "/v2/a/blobs/"+d).Code }()
	waitFor(t, "the upstream GET", func() bool { return f.inflight.Load() == 1 })
	second := make(chan int)
	go func() { second <- e.do(http.MethodGet, "/v2/a/blobs/"+d).Code }()
	waitFor(t, "the second waiter", func() bool {
		e.s.mu.Lock()
		defer e.s.mu.Unlock()
		fl := e.s.flights[d]
		return fl != nil && fl.waiters == 2
	})
	cancel()
	<-first
	close(f.hold)
	if code := <-second; code != 200 || f.cancelled.Load() != 0 || f.blobGets.Load() != 1 {
		t.Fatalf("second: %d, cancelled %d, gets %d", code, f.cancelled.Load(), f.blobGets.Load())
	}
}

// Negative: no more than MaxParallelFills downloads run at once.
func TestParallelFillsCapped(t *testing.T) {
	f := newFake(t)
	f.hold = make(chan struct{})
	e := newEnv(t, f, "", 0)
	e.s = NewServer(Config{Store: e.s.cfg.Store, Upstream: e.s.cfg.Upstream, Counters: e.c,
		MaxParallelFills: 2, FreeBytes: func(string) (int64, error) { return 1 << 50, nil }})
	const n = 5
	results := make(chan int, n)
	for i := range n {
		b := []byte(strings.Repeat("x", i+1))
		f.blobs[digest(b)] = b
		go func() { results <- e.do(http.MethodGet, "/v2/a/blobs/"+digest(b)).Code }()
	}
	waitFor(t, "every flight", func() bool { return e.flights() == n })
	waitFor(t, "two upstream GETs", func() bool { return f.inflight.Load() == 2 })
	time.Sleep(50 * time.Millisecond)
	if got := f.inflight.Load(); got != 2 {
		t.Fatalf("%d downloads at once, want 2", got)
	}
	close(f.hold)
	for range n {
		if code := <-results; code != 200 {
			t.Fatalf("status %d", code)
		}
	}
	if f.maxInflight.Load() != 2 {
		t.Fatalf("at most %d at once, want 2", f.maxInflight.Load())
	}
}

func TestFreeBytesReadsTheVolume(t *testing.T) {
	n, err := FreeBytes(t.TempDir())
	if err != nil || n <= 0 {
		t.Fatalf("%d %v", n, err)
	}
}
