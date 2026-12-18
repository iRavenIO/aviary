//go:build linux

package run

import (
	"context"
	"os"
	"syscall"
)

// watchCredentialsFolder reports changes of the folder dir on events (one
// pending signal at most) until ctx ends. It returns false when the folder
// cannot be watched, for example because it does not exist yet; the caller
// tries again.
func watchCredentialsFolder(ctx context.Context, dir string, events chan<- struct{}) bool {
	fd, err := syscall.InotifyInit1(syscall.IN_CLOEXEC | syscall.IN_NONBLOCK)
	if err != nil {
		return false
	}
	mask := uint32(syscall.IN_CLOSE_WRITE | syscall.IN_MOVED_TO | syscall.IN_CREATE | syscall.IN_MODIFY)
	if _, err := syscall.InotifyAddWatch(fd, dir, mask); err != nil {
		_ = syscall.Close(fd)
		return false
	}
	// A non-blocking descriptor in an os.File is on the runtime's poller, so
	// Close wakes the reader.
	f := os.NewFile(uintptr(fd), "inotify")
	go func() {
		<-ctx.Done()
		_ = f.Close()
	}()
	go func() {
		buf := make([]byte, 4096)
		for {
			if _, err := f.Read(buf); err != nil {
				return
			}
			select {
			case events <- struct{}{}:
			default:
			}
		}
	}()
	return true
}
