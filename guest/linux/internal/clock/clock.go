// Package clock keeps the VM's time equal to the Mac's.
//
// A paused VM's system clock stands still, and after Resume it is late by the length of the
// pause: a browser then refuses every certificate as "not yet valid". The hardware clock comes
// from the Mac and goes on, so the system clock is set from it.
package clock

import (
	"context"
	"time"
)

const (
	// Interval is the time between two looks. It counts only while the VM runs, so the first
	// look after a pause comes at most this long after it.
	Interval = 2 * time.Second
	// Tolerance is the difference that is left alone. The hardware clock has whole seconds, so
	// a correct system clock differs by up to one.
	Tolerance = 3 * time.Second
)

// Clocks reads the two clocks and sets the system clock.
type Clocks interface {
	Hardware() (time.Time, error)
	System() time.Time
	SetSystem(time.Time) error
}

// Correct sets the system clock when it differs from the hardware clock by more than
// Tolerance. It returns by how much it moved, zero when it did not.
func Correct(c Clocks) (time.Duration, error) {
	hardware, err := c.Hardware()
	if err != nil {
		return 0, err
	}
	// Without the monotonic reading: the two clocks are compared as wall time.
	off := hardware.Sub(c.System().Round(0))
	if off.Abs() <= Tolerance {
		return 0, nil
	}
	if err := c.SetSystem(hardware); err != nil {
		return 0, err
	}
	return off, nil
}

// Watch corrects the clock at each tick until ctx ends. An error is logged once in a row.
func Watch(ctx context.Context, c Clocks, tick <-chan time.Time, logf func(string, ...any)) {
	last := ""
	for {
		select {
		case <-ctx.Done():
			return
		case <-tick:
		}
		moved, err := Correct(c)
		switch {
		case err != nil:
			if err.Error() != last {
				logf("clock: %v", err)
			}
			last = err.Error()
		case moved != 0:
			logf("clock: moved by %s to the Mac's time", moved.Round(time.Second))
			last = ""
		default:
			last = ""
		}
	}
}

// Keep watches the VM's own clocks until ctx ends.
func Keep(ctx context.Context, logf func(string, ...any)) {
	ticker := time.NewTicker(Interval)
	defer ticker.Stop()
	Watch(ctx, machine{}, ticker.C, logf)
}
