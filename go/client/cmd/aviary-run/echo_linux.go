package main

import (
	"errors"
	"os"
	"syscall"
	"unsafe"
)

// tcsetsf sets after the output, and drops the input that was not read. The package syscall has no name for it.
const tcsetsf = 0x5404

// stops are the signals that would end or pause the program while the echo is off.
var stops = []os.Signal{os.Interrupt, syscall.SIGTERM, syscall.SIGHUP, syscall.SIGQUIT, syscall.SIGTSTP}

// hide turns the echo of a terminal off and gives the way back. terminal is false for a file, a pipe and the like.
var hide = func(f *os.File) (restore func(), terminal bool, err error) {
	fd := f.Fd()
	mode := func(request uintptr, t *syscall.Termios) error {
		if _, _, no := syscall.Syscall(syscall.SYS_IOCTL, fd, request, uintptr(unsafe.Pointer(t))); no != 0 {
			return no
		}
		return nil
	}
	var before syscall.Termios
	if err := mode(syscall.TCGETS, &before); err != nil {
		for _, none := range []syscall.Errno{syscall.ENOTTY, syscall.ENODEV, syscall.ENOTSUP, syscall.EOPNOTSUPP, syscall.EINVAL} {
			if errors.Is(err, none) {
				return nil, false, nil
			}
		}
		return nil, false, err
	}
	quiet := before
	quiet.Lflag &^= syscall.ECHO | syscall.ECHONL | syscall.ICANON
	quiet.Cc[syscall.VMIN], quiet.Cc[syscall.VTIME] = 1, 0
	if err := mode(syscall.TCSETS, &quiet); err != nil {
		return nil, false, err
	}
	// What was typed beyond the value goes too: the shell would run it.
	return func() { _ = mode(tcsetsf, &before) }, true, nil
}
