package run

import (
	"fmt"
	"io/fs"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"syscall"

	"golang.org/x/sys/unix"
)

// socketPeerUID is the uid of the process at the other end of c
// (LOCAL_PEERCRED). Only the tests on a development machine use it; the
// guest is Linux.
func socketPeerUID(c *net.UnixConn) (int, error) {
	raw, err := c.SyscallConn()
	if err != nil {
		return 0, err
	}
	var cred *unix.Xucred
	var gerr error
	if err := raw.Control(func(fd uintptr) {
		cred, gerr = unix.GetsockoptXucred(int(fd), unix.SOL_LOCAL, unix.LOCAL_PEERCRED)
	}); err != nil {
		return 0, err
	}
	if gerr != nil {
		return 0, gerr
	}
	return int(cred.Uid), nil
}

// openSocket checks the path with Lstat. Only the tests on a development
// machine use it; the guest is Linux, where openSocket leaves no window
// between the checks and the connect (review SF-1).
func (w *ContainerWatcher) openSocket() (string, func(), error) {
	sock, err := w.lstatSocket()
	if err != nil {
		return "", nil, err
	}
	return sock, func() {}, nil
}

// lstatSocket checks with Lstat that the user folder, the podman folder and
// the socket are what they should be, with no symlink, and owned by the
// agent's uid, and returns the socket's path. It leaves a window between the
// checks and the connect, so only the tests on a development machine use it
// (containers_darwin.go); Linux uses openSocket in containers_linux.go.
func (w *ContainerWatcher) lstatSocket() (string, error) {
	userDir := filepath.Join(w.cfg.RunUserDir, strconv.Itoa(w.cfg.UID))
	podmanDir := filepath.Join(userDir, "podman")
	sock := filepath.Join(podmanDir, "podman.sock")
	for _, p := range []struct {
		path string
		mode fs.FileMode
	}{{userDir, fs.ModeDir}, {podmanDir, fs.ModeDir}, {sock, fs.ModeSocket}} {
		if err := w.owned(p.path, p.mode); err != nil {
			return "", err
		}
	}
	return sock, nil
}

// owned checks with Lstat that path is of the given type, not a symlink, and
// owned by the agent's uid.
func (w *ContainerWatcher) owned(path string, mode fs.FileMode) error {
	fi, err := os.Lstat(path)
	if err != nil {
		return err
	}
	if fi.Mode().Type() != mode {
		return fmt.Errorf("%w: %s is %v", ErrContainerSocket, path, fi.Mode().Type())
	}
	st, ok := fi.Sys().(*syscall.Stat_t)
	if !ok || int(st.Uid) != w.cfg.UID {
		return fmt.Errorf("%w: %s is not owned by uid %d", ErrContainerSocket, path, w.cfg.UID)
	}
	return nil
}
