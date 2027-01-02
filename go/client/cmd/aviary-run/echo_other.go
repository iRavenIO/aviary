//go:build !darwin && !linux

package main

import (
	"errors"
	"os"
)

var stops = []os.Signal{os.Interrupt}

// hide cannot turn the echo off here, so it refuses a terminal.
var hide = func(f *os.File) (restore func(), terminal bool, err error) {
	if info, err := f.Stat(); err != nil || info.Mode()&os.ModeCharDevice != 0 {
		return nil, false, errors.New("no way to turn the echo off")
	}
	return nil, false, nil
}

// bare cannot make a terminal pass every key here either.
func bare(f *os.File) (restore func(), terminal bool, err error) { return hide(f) }
