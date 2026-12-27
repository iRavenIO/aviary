//go:build linux

package pod

import (
	"errors"
	"os"
	"path/filepath"
	"syscall"
	"unsafe"

	"golang.org/x/sys/unix"
)

// threads is the kernel for every thread of this process at once. It needs a build without cgo, as the image's is.
type threads struct{}

func all(trap, a1, a2, a3 uintptr) error {
	if _, _, e := syscall.AllThreadsSyscall(trap, a1, a2, a3); e != 0 {
		return e
	}
	return nil
}

func (threads) DropBounding(c int) error {
	return all(unix.SYS_PRCTL, unix.PR_CAPBSET_DROP, uintptr(c), 0)
}

func (threads) ClearAmbient() error {
	return all(unix.SYS_PRCTL, unix.PR_CAP_AMBIENT, unix.PR_CAP_AMBIENT_CLEAR_ALL, 0)
}

func (threads) NoNewPrivileges() error { return all(unix.SYS_PRCTL, unix.PR_SET_NO_NEW_PRIVS, 1, 0) }

func (threads) Caps() (capSets, error) {
	head := unix.CapUserHeader{Version: unix.LINUX_CAPABILITY_VERSION_3}
	var d [2]unix.CapUserData
	err := unix.Capget(&head, &d[0])
	join := func(low, high uint32) uint64 { return uint64(low) | uint64(high)<<32 }
	return capSets{join(d[0].Effective, d[1].Effective), join(d[0].Permitted, d[1].Permitted), join(d[0].Inheritable, d[1].Inheritable)}, err
}

func (threads) SetCaps(c capSets) error {
	head := unix.CapUserHeader{Version: unix.LINUX_CAPABILITY_VERSION_3}
	var d [2]unix.CapUserData
	for i := range d {
		d[i] = unix.CapUserData{Effective: uint32(c.effective >> (32 * i)), Permitted: uint32(c.permitted >> (32 * i)), Inheritable: uint32(c.inheritable >> (32 * i))}
	}
	// Not through all: AllThreadsSyscall itself moves what these point at to the heap. On the stack it could move
	// while the other threads are asked, and they would get a stale address.
	if _, _, e := syscall.AllThreadsSyscall(unix.SYS_CAPSET, uintptr(unsafe.Pointer(&head)), uintptr(unsafe.Pointer(&d[0])), 0); e != 0 {
		return e
	}
	return nil
}

// Walls loads the filter of walls.go for every thread of this process. What it starts from now on has the filter
// from its first instruction, also in the moment when it can still be looked into.
func (threads) Walls() error { return raiseWalls(unix.SECCOMP_FILTER_FLAG_TSYNC) }

// Holding reads the status of every thread that the pod has.
func (threads) Holding(mask uint64) ([]string, error) {
	files, err := filepath.Glob("/proc/[0-9]*/task/[0-9]*/status")
	if err != nil || len(files) == 0 {
		return []string{"a pod that cannot be looked at"}, err
	}
	var out []string
	for _, f := range files {
		b, err := os.ReadFile(f)
		switch {
		case os.IsNotExist(err), errors.Is(err, syscall.ESRCH): // the thread ended, before or during the read
		case err != nil:
			return nil, err
		case holds(string(b), mask):
			out = append(out, f)
		}
	}
	return out, nil
}
