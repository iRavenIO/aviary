package keeper

import (
	"bytes"
	"context"
	"errors"
	"io"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// Uploads and results never take the room of the log, and a keeper that does not know its room does not begin.
func TestTheVolumeHasRoomForTheLog(t *testing.T) {
	t.Parallel()
	const taken = 256<<20 + 16<<20 + 8<<20 + volumeReserve
	upload := func(bytes int64) run.Request {
		return run.Request{Inputs: &run.Inputs{Files: &run.FilesInput{Kind: "upload", Bytes: bytes}}}
	}
	for name, c := range map[string]struct {
		volume           int64
		request          run.Request
		result, unpacked int64 // 0: it is refused
	}{
		"no size":                 {0, run.Request{}, 0, 0},
		"no room":                 {taken, run.Request{}, 0, 0},
		"no upload":               {taken + 100, run.Request{}, 100, 100},
		"an upload":               {taken + 100, upload(40), 100, 60},
		"an upload without room":  {taken + 100, upload(100), 0, 0},
		"more than anybody takes": {taken + 1<<40, run.Request{}, run.DefaultLimits().ResultBytes, 1 << 40},
	} {
		cfg := Config{VolumeBytes: c.volume, LogBytes: 256 << 20, OutputBytes: 4 << 20, Limits: run.DefaultLimits(), Request: c.request}
		l, err := cfg.fit()
		if (err == nil) != (c.result > 0) || err == nil && (l.ResultBytes != c.result || cfg.unpacked() != c.unpacked) {
			t.Errorf("%s: %d %d %v", name, l.ResultBytes, cfg.unpacked(), err)
		}
	}
}

// A part of the result is on the disk once, where the store writes it: the machine's files need no folder of their own.
func TestAPartIsNotStoredTwice(t *testing.T) {
	t.Parallel()
	g := newFilesGuest(t, nil, func(m link.Message, s *link.Stream) {
		if r, ok := m.(link.Result); ok && r.Form == link.PatchForm {
			tellFiles(s, []link.Entry{aFile(link.PatchName, "a patch")}, "a patch")
			return
		}
		tellFiles(s, []link.Entry{aFile("a", "one")}, "one")
	})
	dir, got := g.dir, parts{}
	g.dir = "/nowhere"
	defer func() { g.dir = dir }()
	if _, err := g.Collect(context.Background(), run.ResultRequest{Changes: yes()}, got.put); err != nil || len(got) != 2 {
		t.Error(err)
	}
}

// pieces reads a file in small ones with a pause before each.
func pieces(content io.Reader, pause time.Duration) ([]byte, error) {
	var all bytes.Buffer
	for {
		time.Sleep(pause)
		if _, err := io.CopyN(&all, content, 10); err == io.EOF {
			return all.Bytes(), nil
		} else if err != nil {
			return nil, err
		}
	}
}

// The end waits for a core that goes on, however long it takes, and not for one that does nothing.
func TestTheEndWaitsForProgress(t *testing.T) {
	t.Parallel()
	s, _, c := testStore(t)
	c.set(func() { c.pause = 200 * time.Millisecond })
	mustRecord(t, s, markerOf("start"))
	if err := s.SavePart(context.Background(), run.PartPatch, strings.NewReader(strings.Repeat("0123456789", 12))); err != nil {
		t.Fatal(err)
	}
	mustRecord(t, s, markerOf("end"))
	began := time.Now()
	if err := s.sender.flush(context.Background(), 1500*time.Millisecond); err != nil || time.Since(began) < 2*time.Second {
		t.Fatalf("after %s: %v", time.Since(began), err)
	}
	if err := s.fault(); err != nil {
		t.Error(err)
	}

	s, _, c = testStore(t)
	mustRecord(t, s, markerOf("start"))
	flushed(t, s, c)
	c.set(func() { c.batch = func(intake.Batch) error { return &intake.Fault{Code: intake.CodeGap, Position: 1} } })
	mustRecord(t, s, markerOf("end"))
	if err := s.sender.flush(context.Background(), 500*time.Millisecond); err == nil {
		t.Error("the core has nothing of the end")
	}
	// It is not asked without a pause either.
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.hellos > 10 {
		t.Errorf("%d hellos in a moment", c.hellos)
	}
}

// The core takes no file after the end marker, so nothing overtakes a file of the result.
func TestAResultComesBeforeTheEnd(t *testing.T) {
	t.Parallel()
	s, _, c := testStore(t)
	mustRecord(t, s, markerOf("start"))
	flushed(t, s, c)
	c.set(func() { c.fault = &intake.Fault{Code: intake.CodeBusy} })
	mustRecord(t, s, run.Record{Kind: "system", Outcome: "ok", Summary: "before"})
	if err := s.SaveResult(context.Background(), run.Result{}); err != nil {
		t.Fatal(err)
	}
	mustRecord(t, s, markerOf("end"))
	c.set(func() { c.fault = nil })
	flushed(t, s, c)
	if err := s.fault(); err != nil || !slices.Equal(c.order, []string{ResultFile}) {
		t.Errorf("%v: %v", c.order, err)
	}
}

// A helper counts until it is gone. What it says after the end does not make a good log bad.
func TestAReportAfterTheEnd(t *testing.T) {
	t.Parallel()
	s, _, c := testStore(t)
	mustRecord(t, s, markerOf("start"), markerOf("end"))
	s.past(7)
	flushed(t, s, c)
	if err := s.fault(); err != nil {
		t.Error(err)
	}
}

// The closing of an exec that comes after the end is missing in the log.
func TestAClosingAfterTheEnd(t *testing.T) {
	t.Parallel()
	s, _, c := testStore(t)
	mustRecord(t, s, markerOf("start"), markerOf("end"))
	v, err := savedOf(run.Record{Kind: "process", Outcome: "ok", Summary: "Exec closed", Time: time.Now()})
	if err != nil {
		t.Fatal(err)
	}
	s.owe("wall", v)
	flushed(t, s, c)
	if err := s.fault(); err != nil {
		t.Error(err)
	}
	s.owe(closedID+"x1", v)
	if s.fault() == nil {
		t.Error("the log is called whole")
	}
}

// A record that was there already does not say that the disk is well again.
func TestOnlyAWriteHealsTheLog(t *testing.T) {
	t.Parallel()
	s, d, _ := testStore(t)
	mustRecord(t, s, markerOf("start"))
	d.set(func() { d.bad = errors.New("no") })
	if err := s.Record(context.Background(), run.Record{Kind: "system", Outcome: "ok"}); err == nil {
		t.Fatal("the disk was well")
	}
	broken := func() bool { s.mu.Lock(); defer s.mu.Unlock(); return s.broken }
	mustRecord(t, s, markerOf("start"))
	if !broken() {
		t.Error("nothing was written, and the log is well")
	}
	s.set(func() { s.late = true })
	mustRecord(t, s, markerOf("start"))
	s.mu.Lock()
	if !s.late {
		t.Error("nothing was written, and the disk is quick")
	}
	s.mu.Unlock()
	mustRecord(t, s, run.Record{Kind: "system", Outcome: "ok"})
	if broken() {
		t.Error("the log stays broken")
	}
}

// The spool is full when an exec ends. Its closing is in the log all the same.
func TestAnExecEndsWhileTheSpoolIsFull(t *testing.T) {
	t.Parallel()
	b := newBench(t, request, beside(func(g *guest, s link.Start) { g.send(link.Started{ID: s.ID}) }), func(c *Config) { c.LogBytes = 16 << 10 })
	b.until(run.Running)
	done := make(chan error, 1)
	go func() {
		_, err := b.k.Exec(context.Background(), asker, Exec{Argv: []string{"sleep"}})
		done <- err
	}()
	eventually(t, "the opening", func() bool { return strings.Contains(b.core.text(), `"id":"x1"`) })
	b.core.set(func() { b.core.fault = &intake.Fault{Code: intake.CodeBusy} })
	for {
		v, err := savedOf(run.Record{Kind: "system", Outcome: "ok", Summary: strings.Repeat("a", 100), Time: time.Now()})
		if err != nil {
			t.Fatal(err)
		}
		if errors.Is(b.k.store.write("", v, false), errFull) {
			break
		}
	}
	<-done
	b.core.set(func() { b.core.fault = nil })
	if l := closedOf(t, b, "x1"); l.Attrs["reason"] != "stopped" {
		t.Errorf("%+v", l)
	}
	b.cancel()
	b.over()
	if err := b.k.LogFault(); err != nil {
		t.Error(err)
	}
}

// The program does not start beside the login of the clone.
func TestTheProgramWaitsForTheInjector(t *testing.T) {
	t.Parallel()
	body := strings.Replace(cloneBody, `"kind":"git"`, `"kind":"git","kubernetes_secret":{"name":"a","key":"b"}`, 1)
	body = strings.Replace(body, `"changes":true`, `"changes":false`, 1) // else the base is what the start lacks
	cloned := make(chan struct{})
	b := newBench(t, body, &guest{onStart: stays, files: func(_ *guest, m link.Message, s *link.Stream) {
		if c, ok := m.(link.Clone); ok {
			tell(s, link.Cloned{Commit: c.Commit})
			close(cloned)
		}
	}}, func(c *Config) { c.Limits.Files = 2 * time.Second })
	e := b.h.ends["injector"]
	e.mu.Lock()
	e.keeps = true
	e.mu.Unlock()
	<-cloned
	b.over()
	b.g.mu.Lock()
	defer b.g.mu.Unlock()
	if b.run.State != run.Failed || b.g.start != nil {
		t.Errorf("%s: %+v", b.run.State, b.g.start)
	}
}

// A clone that cannot be ends the run at once and says why. The machine here never answers.
func TestACloneWithoutItsRules(t *testing.T) {
	t.Parallel()
	const why = "the id is in use"
	b := newBench(t, strings.Replace(cloneBody, `"kind":"git"`, `"kind":"git","kubernetes_secret":{"name":"a","key":"b"}`, 1),
		&guest{onStart: stays, files: func(*guest, link.Message, *link.Stream) {}}, nil)
	if err := pod.Send(b.h.ends["injector"].records, pod.CloneLoginGone{Refused: why}); err != nil {
		t.Fatal(err)
	}
	b.over()
	if f := b.run.Failure; b.run.State != run.Failed || f == nil || f.Code != run.PolicyRefused || !strings.Contains(f.Message, why) {
		t.Errorf("%s: %+v", b.run.State, f)
	}
}

// Records that still come after the stop are taken, also when that takes longer than a quiet helper may.
func TestTheLastRecordsOfABusyHelper(t *testing.T) {
	t.Parallel()
	b := newBench(t, request, &guest{onStart: func(g *guest, _ link.Start) { g.run("", "", 0) }}, nil)
	e := b.h.ends["netstack"]
	e.mu.Lock()
	e.last = func() {
		for i := range uint64(4) {
			time.Sleep(2 * time.Second)
			_ = pod.Send(e.records, pod.Connection{ID: 10 + i, StartTs: 1, Protocol: "tcp", Visibility: "metadata-only", Address: "192.0.2.1", Port: 1, Status: "blocked", Reason: "burst"})
		}
	}
	e.mu.Unlock()
	b.over()
	if got := strings.Count(b.core.text(), "burst"); got != 4 || b.k.LogFault() != nil {
		t.Errorf("%d records: %v", got, b.k.LogFault())
	}
}

// The grace period runs from the moment on in which the keeper was told to end. Here the end of the program takes more
// than all of it, and the core is away: the keeper does not begin to wait after that.
func TestTheGracePeriodRunsFromTheStop(t *testing.T) {
	t.Parallel()
	b := newBench(t, request, &guest{onStart: stays}, func(c *Config) { c.Flush, c.Stall = 3500*time.Millisecond, 10*time.Minute })
	b.until(run.Running)
	b.core.set(func() { b.core.fault = &intake.Fault{Code: intake.CodeBusy} })
	var stopped time.Time
	e := b.h.ends["netstack"]
	e.mu.Lock()
	e.last = func() { time.Sleep(4 * time.Second); stopped = time.Now() }
	e.mu.Unlock()
	b.cancel()
	b.over()
	// With a wait that begins at the end of the run it would be 3.5 seconds at least.
	if took := time.Since(stopped); took >= 3500*time.Millisecond || b.k.LogFault() == nil {
		t.Errorf("%s after the last record: %v", took, b.k.LogFault())
	}
}
