package keeper

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// The guest hears how long its program may go on without this keeper.
func TestTheGuestHearsHowLongItMayGoOn(t *testing.T) {
	t.Parallel()
	heard := make(chan int, 1)
	b := newBench(t, request, &guest{onConfig: func(_ *guest, c link.Configure) { heard <- c.ResumeSeconds }, onStart: stays}, func(c *Config) { c.Resume = 7 * time.Second })
	b.until(run.Running)
	if got := <-heard; got != 7 {
		t.Errorf("%d seconds", got)
	}
	b.k.Driver().Stop(context.Background(), run.Actor{Kind: "person", ID: "ann", VouchedBy: "cluster"})
	b.over()
}

func TestTheTimeWithoutAKeeperHasBounds(t *testing.T) {
	t.Parallel()
	for _, seconds := range []int{-1, 601} {
		f := File{Request: json.RawMessage(request), ResumeSeconds: seconds}
		if _, err := f.Config("127.0.0.1"); err == nil || !strings.Contains(err.Error(), "resume_seconds") {
			t.Errorf("%d: %v", seconds, err)
		}
	}
	for seconds, want := range map[int]time.Duration{0: 20 * time.Second, 45: 45 * time.Second} {
		if c, _ := (File{Request: json.RawMessage(request), ResumeSeconds: seconds}).Config("127.0.0.1"); c.Resume != want {
			t.Errorf("%d: %v", seconds, c.Resume)
		}
	}
}
