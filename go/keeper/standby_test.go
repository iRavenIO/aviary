package keeper

import (
	"context"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/run"
)

// halts is what the guest was told.
func (g *guest) told() []bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	return slices.Clone(g.halts)
}

func TestTheProgramStandsStillWithoutItsMac(t *testing.T) {
	t.Parallel()
	change, _, _ := withCalls(t)
	var e *lineEnd
	g := &guest{onStart: stays}
	b := newBench(t, lineAsked, g, func(c *Config) {
		change(c)
		c.Run.CreatedBy, c.standbyAfter = bob, 300*time.Millisecond
		e = withLineEnd(t, c)
	})
	e.says(t, pod.LineState{Up: true})
	b.until(run.Running)
	shown := func() *run.Standby { r, _ := b.k.driver.Run(); return r.Standby }

	// A short break stops nothing.
	e.says(t, pod.LineState{})
	time.Sleep(100 * time.Millisecond)
	e.says(t, pod.LineState{Up: true})
	time.Sleep(500 * time.Millisecond)
	if got := g.told(); len(got) != 0 || shown() != nil {
		t.Fatalf("a short break: %v %v", got, shown())
	}

	e.says(t, pod.LineState{})
	eventually(t, "it stands still", func() bool { return slices.Equal(g.told(), []bool{true}) })
	eventually(t, "the run says so", func() bool { s := shown(); return s != nil && s.Reason == "line" && !s.Since.IsZero() })
	if r, _ := b.k.driver.Run(); r.State != run.Running {
		t.Error(r.State)
	}
	e.says(t, pod.LineState{Up: true})
	eventually(t, "it goes on", func() bool { return slices.Equal(g.told(), []bool{true, false}) && shown() == nil })
	eventually(t, "the records", func() bool {
		text := b.core.text()
		return strings.Contains(text, `"note":"standby","since":"2`) && strings.Contains(text, `"note":"standby","step":"over"`)
	})

	e.says(t, pod.LineState{})
	eventually(t, "it stands still again", func() bool { return shown() != nil })
	_ = b.k.driver.Stop(context.Background(), bob)
	b.ends(run.Interrupted, run.EndStopped)
	if r, _ := b.k.driver.Run(); r.Standby != nil {
		t.Error("an ended run stands by")
	}
}

// A run that only signs over its line goes on without the Mac.
func TestARunThatOnlySignsGoesOn(t *testing.T) {
	for _, c := range []struct {
		channels []string
		needs    bool
	}{{[]string{"sign"}, false}, {[]string{"sign", "model"}, true}, {[]string{"files"}, true}} {
		if got := newMacLine(&run.LineRequest{Channels: c.channels}).needsTheMac(); got != c.needs {
			t.Error(c.channels, got)
		}
	}
	if newMacLine(nil).needsTheMac() {
		t.Error("a run without a line needs the Mac")
	}
}

func TestTheTimeOfAQuestionStandsStill(t *testing.T) {
	t.Parallel()
	start := time.Now().UTC().Truncate(time.Millisecond)
	expired := make(chan *question, 1)
	expire := func(q *question) { expired <- q }
	q := &question{about: run.AccessRequest{RaisedAt: run.Time{Time: start}, ExpiresAt: run.Time{Time: start.Add(200 * time.Millisecond)}}}
	q.late = time.AfterFunc(200*time.Millisecond, func() { expire(q) })
	a := &asks{all: []*question{q}}
	a.away(false, expire)
	a.away(true, expire)
	select {
	case <-expired:
		t.Fatal("its time went on while the line was broken")
	case <-time.After(400 * time.Millisecond):
	}
	a.mu.Lock()
	if now := time.Now(); !a.endOf(q, now).After(now) {
		t.Error("it looks as if its time were over")
	}
	a.mu.Unlock()
	a.away(false, expire)
	if q.about.ExpiresAt.Sub(start) < 600*time.Millisecond {
		t.Errorf("it ends at %v", q.about.ExpiresAt.Sub(start))
	}
	<-expired
}
