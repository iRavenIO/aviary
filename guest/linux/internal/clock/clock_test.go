package clock

import (
	"context"
	"errors"
	"fmt"
	"testing"
	"time"
)

type fake struct {
	hardware, system time.Time
	readErr, setErr  error
	sets             int
}

func (f *fake) Hardware() (time.Time, error) { return f.hardware, f.readErr }
func (f *fake) System() time.Time            { return f.system }
func (f *fake) SetSystem(t time.Time) error {
	if f.setErr != nil {
		return f.setErr
	}
	f.system = t
	f.sets++
	return nil
}

var noon = time.Date(2026, 12, 25, 12, 0, 0, 0, time.UTC)

func TestCorrect(t *testing.T) {
	for name, c := range map[string]struct {
		off  time.Duration // hardware minus system
		sets int
	}{
		"equal":                {0, 0},
		"within the tolerance": {Tolerance, 0},
		"late by a pause":      {355 * time.Second, 1},
		"just over":            {Tolerance + time.Second, 1},
		"early":                {-time.Minute, 1},
	} {
		f := &fake{hardware: noon, system: noon.Add(-c.off)}
		moved, err := Correct(f)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		if f.sets != c.sets {
			t.Errorf("%s: set %d times, want %d", name, f.sets, c.sets)
		}
		if c.sets == 1 && (!f.system.Equal(noon) || moved != c.off) {
			t.Errorf("%s: system %v, moved %v", name, f.system, moved)
		}
		if c.sets == 0 && moved != 0 {
			t.Errorf("%s: says it moved by %v", name, moved)
		}
	}
}

func TestCorrectLeavesTheClockWithoutAReading(t *testing.T) {
	f := &fake{system: noon, readErr: errors.New("no device")}
	if _, err := Correct(f); err == nil || f.sets != 0 {
		t.Fatalf("err %v, set %d times", err, f.sets)
	}
}

func TestWatchLogsAMoveAndARepeatedErrorOnce(t *testing.T) {
	f := &fake{hardware: noon, system: noon.Add(-time.Hour)}
	var lines []string
	ctx, cancel := context.WithCancel(context.Background())
	tick, done := make(chan time.Time), make(chan struct{})
	go func() {
		defer close(done)
		Watch(ctx, f, tick, func(s string, a ...any) { lines = append(lines, fmt.Sprintf(s, a...)) })
	}()
	tick <- noon
	tick <- noon // the first look is over: the clock is right
	cancel()
	<-done
	if len(lines) != 1 || lines[0] != "clock: moved by 1h0m0s to the Mac's time" {
		t.Fatalf("lines %q", lines)
	}

	lines, f.readErr = nil, errors.New("no device")
	ticks := make(chan time.Time, 3)
	for range 3 {
		ticks <- noon
	}
	ctx, cancel = context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()
	Watch(ctx, f, ticks, func(s string, a ...any) { lines = append(lines, fmt.Sprintf(s, a...)) })
	if len(lines) != 1 {
		t.Fatalf("lines %q", lines)
	}
}
