//go:build !linux

package sift

import (
	"os"
	"syscall"

	"golang.org/x/sys/unix"
)

// isTerminal tells whether f is a terminal (not /dev/null, which is a character device too).
func isTerminal(f *os.File) bool {
	_, err := unix.IoctlGetTermios(int(f.Fd()), unix.TIOCGETA)
	return err == nil
}

// procAttr keeps run's process group. Off Linux there is no parent-death signal;
// the guest is Linux, this build is for tests.
func procAttr() *syscall.SysProcAttr { return nil }
