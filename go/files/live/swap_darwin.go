package live

import (
	"os"
	"syscall"
	"unsafe"
)

// sysRenameatx is renameatx_np. Package syscall has no name for it, and this module takes no other module.
const sysRenameatx = 488

const (
	flagExchange = 2
	flagOnlyNew  = 4
)

func renameIn(folder *os.File, _, from, to string, flag uintptr) error {
	a, err := syscall.BytePtrFromString(from)
	if err != nil {
		return err
	}
	b, err := syscall.BytePtrFromString(to)
	if err != nil {
		return err
	}
	_, _, no := syscall.Syscall6(sysRenameatx, folder.Fd(), uintptr(unsafe.Pointer(a)), folder.Fd(), uintptr(unsafe.Pointer(b)), flag, 0)
	if no != 0 {
		return no
	}
	return nil
}

func changeTime(s *syscall.Stat_t) int64 { return s.Ctimespec.Nano() }
