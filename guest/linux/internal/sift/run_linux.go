package sift

import (
	"os"
	"syscall"

	"golang.org/x/sys/unix"
)

// isTerminal tells whether f is a terminal (not /dev/null, which is a character device too).
func isTerminal(f *os.File) bool {
	_, err := unix.IoctlGetTermios(int(f.Fd()), unix.TCGETS)
	return err == nil
}

// procAttr makes the program die when `run` dies (a timeout that kills run alone), so it is not
// left running. It keeps run's process group: a kill of the group reaches the program and its
// children as it would without Sift.
func procAttr() *syscall.SysProcAttr {
	return &syscall.SysProcAttr{Pdeathsig: syscall.SIGKILL}
}
