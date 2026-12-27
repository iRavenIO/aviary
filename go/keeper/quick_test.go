package keeper

import (
	"context"
	"encoding/binary"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// quick is a run whose machine does not get ready before release is called, and whose program writes text and ends at
// once. A client that follows from the creation asks before that.
func quick(t *testing.T, text string) (b *bench, core, stranger *hand, release func()) {
	t.Helper()
	change, core, stranger := withCalls(t)
	gate := make(chan struct{})
	release = func() { close(gate) }
	g := &guest{onStart: func(g *guest, _ link.Start) { g.run(text, "", 7) }}
	b = newBench(t, request, g, func(c *Config) {
		change(c)
		connect := c.Connect
		c.Connect = func(ctx context.Context) (*pod.Conns, error) {
			select {
			case <-gate:
			case <-ctx.Done():
				return nil, ctx.Err()
			}
			return connect(ctx)
		}
	})
	return b, core, stranger, release
}

func follower(t *testing.T, core *hand) *tube {
	t.Helper()
	u, no := core.stream(&bob, theRun+"terminal")
	if no != nil {
		t.Fatal(no)
	}
	u.want(outAttached, 0)
	return u
}

// read takes everything up to the exit and gives the output and the bytes that were gone.
func shownTo(t *testing.T, u *tube) (shown string, gone int) {
	t.Helper()
	var out strings.Builder
	for {
		kind, got := u.next()
		switch kind {
		case outOutput:
			out.Write(got[8:])
		case outGap:
			gone += int(binary.BigEndian.Uint64(got[9:]) - binary.BigEndian.Uint64(got[1:]))
		case outExit:
			if !strings.Contains(string(got), `"exit_status":7`) {
				t.Errorf("exit: %s", got)
			}
			return out.String(), gone
		case 0, outErrorFrame:
			t.Errorf("the stream broke after %d bytes: %#x %s", out.Len(), kind, got)
			return out.String(), gone
		}
	}
}

func joinedOnce(t *testing.T, b *bench, times int) {
	t.Helper()
	log := b.core.text()
	if n := strings.Count(log, `"step":"joined"`); n != times {
		t.Errorf("%d joins in the log, not %d", n, times)
		return
	}
	if times == 0 {
		return
	}
	opened, joined, closed := strings.Index(log, "Exec opened"), strings.Index(log, "Exec joined"), strings.Index(log, "Exec closed")
	if opened < 0 || joined < opened || closed < joined {
		t.Errorf("the order of opened %d, joined %d, closed %d", opened, joined, closed)
	}
}

func TestAQuickProgramIsShownToWhoFollowsFromTheCreation(t *testing.T) {
	t.Parallel()
	for i := range 100 {
		t.Run("", func(t *testing.T) {
			t.Parallel()
			text := "it works " + strings.Repeat("x", i*97) + "\n"
			b, core, _, release := quick(t, text)
			u := follower(t, core)
			u.allow(1, 1<<20)
			u.allow(2, 1<<20)
			release()
			if shown, gone := shownTo(t, u); shown != text || gone != 0 {
				t.Errorf("%d bytes shown and %d gone of %d", len(shown), gone, len(text))
			}
			b.ends(run.Completed, run.EndExited)
			joinedOnce(t, b, 1)
		})
	}
}

func TestAQuickProgramThatPrintsMuch(t *testing.T) {
	t.Parallel()
	for name, size := range map[string]int{"as much as is kept": keptOutput, "more than is kept": 4 << 20} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			text := strings.Repeat("0123456789abcdef", size/16)
			b, core, _, release := quick(t, text)
			u := follower(t, core)
			u.allow(2, 1<<20)
			release()
			b.over() // the follower takes nothing before the run is over
			u.allow(1, 1<<30)
			shown, gone := shownTo(t, u)
			if len(shown)+gone != len(text) || size <= keptOutput && gone != 0 || !strings.HasSuffix(text, shown[max(0, len(shown)-keptOutput):]) {
				t.Errorf("%d bytes shown and %d gone of %d", len(shown), gone, len(text))
			}
		})
	}
}

func TestTwoFollowersOfAQuickProgram(t *testing.T) {
	t.Parallel()
	b, core, _, release := quick(t, "HELLO")
	both := []*tube{follower(t, core), follower(t, core)}
	for _, u := range both {
		u.allow(1, 1<<20)
		u.allow(2, 1<<20)
	}
	release()
	for _, u := range both {
		if shown, gone := shownTo(t, u); shown != "HELLO" || gone != 0 {
			t.Errorf("shown %q, %d gone", shown, gone)
		}
	}
	b.over()
	joinedOnce(t, b, 1) // one person, so one record from before the start
}

// Nobody follows: the keeper closes at once. A follower that never reads holds it no longer than the streams get anyway.
func TestWhoHoldsAQuickRun(t *testing.T) {
	t.Parallel()
	for _, follows := range []bool{false, true} {
		b, core, _, release := quick(t, "HELLO")
		if follows {
			follower(t, core)
		}
		release()
		b.over()
		since, done := time.Now(), make(chan struct{})
		go func() { b.k.calls.close(); close(done) }()
		select {
		case <-done:
		case <-time.After(time.Minute):
			t.Fatal("the keeper does not close")
		}
		if !follows && time.Since(since) >= lastStreams {
			t.Errorf("closing took %s with nobody there", time.Since(since))
		}
		if !follows {
			joinedOnce(t, b, 0)
		}
	}
}

func TestWhoMayNotFollowBeforeTheStart(t *testing.T) {
	t.Parallel()
	b, core, stranger, release := quick(t, "HELLO")
	if status, _ := stranger.call(&bob, "GET", theRun+"terminal", "", ""); status != 0 {
		t.Error("a stranger is shown the output")
	}
	if _, no := core.stream(nil, theRun+"terminal"); no == nil {
		t.Error("a caller without a name is shown the output")
	}
	if _, no := core.stream(&bob, "runs/run_00000000000000000000000000/terminal"); no == nil {
		t.Error("another run is shown")
	}
	release()
	b.over()
	if _, no := core.stream(&bob, theRun+"terminal"); no == nil {
		t.Error("the output of a run that is over is shown")
	}
	joinedOnce(t, b, 0)
}

// A run that is stopped before its program has started has no program, so its log says that nobody joined one.
func TestAFollowerOfARunThatNeverStarts(t *testing.T) {
	t.Parallel()
	b, core, _, _ := quick(t, "HELLO")
	u := follower(t, core)
	b.k.Driver().Stop(context.Background(), bob)
	b.over()
	go b.k.calls.close() // the keeper ends right after its run
	for {
		if kind, got := u.next(); kind == outExit {
			break
		} else if kind == 0 || kind == outOutput {
			t.Fatalf("%#x %q", kind, got)
		}
	}
	joinedOnce(t, b, 0)
	if err := b.k.LogFault(); err != nil {
		t.Error(err)
	}
}

// A line that breaks often must not use up the places: who has left holds no stream, and is one record.
func TestWhoJoinsAndLeavesBeforeTheStart(t *testing.T) {
	t.Parallel()
	b, core, _, release := quick(t, "HELLO")
	open := func() int {
		b.k.calls.mu.Lock()
		defer b.k.calls.mu.Unlock()
		return b.k.calls.open
	}
	for range mostStreams + 4 {
		_ = follower(t, core).conn.Close()
		for end := time.Now().Add(time.Minute); open() != 0; time.Sleep(time.Millisecond) {
			if time.Now().After(end) {
				t.Fatal("a stream that was left stays open")
			}
		}
	}
	u := follower(t, core)
	u.allow(1, 1<<20)
	u.allow(2, 1<<20)
	release()
	if shown, _ := shownTo(t, u); shown != "HELLO" {
		t.Errorf("shown %q", shown)
	}
	b.over()
	joinedOnce(t, b, 1)
}

func TestTheRecordsBeforeTheStartHaveALimit(t *testing.T) {
	c := &calls{}
	join := func(id string) error {
		return c.joinMain(context.Background(), run.Record{Actor: &run.Actor{Kind: "user", ID: id}})
	}
	for i := range mostEarly {
		if err := join(strconv.Itoa(i)); err != nil {
			t.Fatal(i, err)
		}
	}
	if err := join("0"); err != nil || len(c.early) != mostEarly {
		t.Error("who is there already is not let in again:", err)
	}
	if join("one more") == nil || len(c.early) != mostEarly {
		t.Error("the records have no limit")
	}
}
