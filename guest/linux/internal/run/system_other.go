//go:build !linux

package run

import (
	"errors"
	"os"
)

// NewSystem returns a Config with no Host: this is not a Linux guest, so
// configureRun fails. It exists so the guest builds and tests on a development
// machine.
func NewSystem(log func(format string, args ...any)) Config {
	return Config{Log: log, Terminals: noTerminals{}}
}

type noTerminals struct{}

var errNoPty = errors.New("no pseudo-terminal on this system")

func (noTerminals) Open(uint16, uint16, int, int) (*os.File, *os.File, error) {
	return nil, nil, errNoPty
}
func (noTerminals) Resize(*os.File, uint16, uint16) error { return errNoPty }
func (noTerminals) Foreground(*os.File) (int, error)      { return 0, errNoPty }
