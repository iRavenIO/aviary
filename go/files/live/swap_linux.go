package live

import (
	"os"
	"syscall"
	"unsafe"
)

// Package syscall has no name for this call, and this module takes no other module.
var renameat2 = map[string]uintptr{"amd64": 316, "arm64": 276}

const (
	flagOnlyNew  = 1
	flagExchange = 2
)

func renameIn(folder *os.File, arch, from, to string, flag uintptr) error {
	call, known := renameat2[arch]
	if !known {
		return syscall.ENOSYS
	}
	a, err := syscall.BytePtrFromString(from)
	if err != nil {
		return err
	}
	b, err := syscall.BytePtrFromString(to)
	if err != nil {
		return err
	}
	_, _, no := syscall.Syscall6(call, folder.Fd(), uintptr(unsafe.Pointer(a)), folder.Fd(), uintptr(unsafe.Pointer(b)), flag, 0)
	if no != 0 {
		return no
	}
	return nil
}

func changeTime(s *syscall.Stat_t) int64 { return s.Ctim.Nano() }
