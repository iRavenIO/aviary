package confine

import (
	"errors"
	"fmt"
	"os"
	"runtime"
	"time"
	"unsafe"

	"golang.org/x/net/bpf"
	"golang.org/x/sys/unix"
)

// Supported says whether Apply can work in this build. The kernel has the
// last word, in Apply.
func Supported() error {
	if withCgo {
		// The C library starts threads and asks the kernel in its own ways,
		// which the lists do not know.
		return fmt.Errorf("%w: built with cgo", ErrUnsupported)
	}
	if _, ok := archValue[runtime.GOARCH]; !ok {
		return fmt.Errorf("%w: processor %s", ErrUnsupported, runtime.GOARCH)
	}
	return nil
}

// Apply puts the list of h on every thread of this process, for good. After
// an error the process must end.
//
// A Go program has threads before main starts and the runtime starts more at
// any time. SECCOMP_FILTER_FLAG_TSYNC puts the filter on all threads in one
// step, or on none and names a thread that could not take it. The kernel
// gives a new thread the filters of the one that starts it, under the same
// lock, so none slips in between. No call in the lists can remove a filter,
// and the kernel has none that does.
func Apply(h Helper) error {
	if err := Supported(); err != nil {
		return err
	}
	rules := Rules(h)
	if rules == nil {
		return fmt.Errorf("no list for %q", h)
	}
	prog, err := program(runtime.GOARCH, rules, uint32(os.Getpid()))
	if err != nil {
		return err
	}
	raw, err := bpf.Assemble(prog)
	if err != nil {
		return err
	}
	// The local time zone is read from a file at its first use, which would
	// be the first log line after the filter.
	_, _ = time.Now().Zone()
	return install(raw)
}

func install(raw []bpf.RawInstruction) error {
	filter := make([]unix.SockFilter, len(raw))
	for i, r := range raw {
		filter[i] = unix.SockFilter{Code: r.Op, Jt: r.Jt, Jf: r.Jf, K: r.K}
	}
	fprog := unix.SockFprog{Len: uint16(len(filter)), Filter: &filter[0]}

	// Both calls must come from one thread: the first is per thread, and the
	// second gives it to the others together with the filter.
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	if err := unix.Prctl(unix.PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0); err != nil {
		return fmt.Errorf("no new privileges: %w", err)
	}
	tid, _, errno := unix.Syscall(unix.SYS_SECCOMP, unix.SECCOMP_SET_MODE_FILTER,
		unix.SECCOMP_FILTER_FLAG_TSYNC, uintptr(unsafe.Pointer(&fprog)))
	runtime.KeepAlive(filter)
	if errno != 0 {
		return fmt.Errorf("system call filter: %w", errno)
	}
	if tid != 0 {
		return fmt.Errorf("system call filter: thread %d did not take it", tid)
	}

	// Asked, not believed: this thread and another one.
	if err := closed(); err != nil {
		return err
	}
	other := make(chan error)
	go func() {
		// This goroutine cannot be on the thread that waits for it: that
		// thread is locked.
		runtime.LockOSThread()
		defer runtime.UnlockOSThread()
		other <- closed()
	}()
	return <-other
}

// closed makes a harmless call that is on no list. Without a filter it
// succeeds.
func closed() error {
	_, _, errno := unix.RawSyscall6(unix.SYS_PRCTL, unix.PR_GET_NO_NEW_PRIVS, 0, 0, 0, 0, 0)
	if errno != unix.EPERM {
		return errors.New("system call filter: not in force")
	}
	return nil
}
