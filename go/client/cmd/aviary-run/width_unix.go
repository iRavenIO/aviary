//go:build darwin || linux

package main

import (
	"io"
	"os"
	"syscall"
	"unsafe"
)

// width gives the columns of a terminal, and 0 for everything else. It asks each time: a window can change. A terminal
// that does not say it counts as one with 80.
var width = func(w io.Writer) int {
	f, ok := w.(*os.File)
	if !ok {
		return 0
	}
	if info, err := f.Stat(); err != nil || info.Mode()&os.ModeCharDevice == 0 {
		return 0
	}
	var size struct{ rows, columns, x, y uint16 }
	_, _, no := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), syscall.TIOCGWINSZ, uintptr(unsafe.Pointer(&size)))
	if no != 0 || size.columns == 0 {
		return 80
	}
	return int(size.columns)
}
