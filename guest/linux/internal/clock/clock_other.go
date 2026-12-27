//go:build !linux

package clock

import (
	"errors"
	"time"
)

// machine has no clocks to read outside Linux.
type machine struct{}

func (machine) System() time.Time { return time.Now() }

func (machine) Hardware() (time.Time, error) {
	return time.Time{}, errors.New("no hardware clock on this system")
}

func (machine) SetSystem(time.Time) error {
	return errors.New("the clock is set on Linux only")
}
