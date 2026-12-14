package run

import (
	"fmt"
	"net"
	"path/filepath"
	"strconv"

	"golang.org/x/sys/unix"
)

// socketPeerUID is the uid of the process at the other end of c, as the
// kernel recorded it (SO_PEERCRED). For a socket systemd opened for the
// user, it is the uid of that user's systemd.
func socketPeerUID(c *net.UnixConn) (int, error) {
	raw, err := c.SyscallConn()
	if err != nil {
		return 0, err
	}
	var cred *unix.Ucred
	var gerr error
	if err := raw.Control(func(fd uintptr) {
		cred, gerr = unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED)
	}); err != nil {
		return 0, err
	}
	if gerr != nil {
		return 0, gerr
	}
	return int(cred.Uid), nil
}

// openSocket opens the agent's Podman socket without following any symlink
// (review SF-1) and returns a path that names that very socket:
// /proc/self/fd/<n> of an O_PATH descriptor. done closes the descriptor; call
// it after the connect.
//
// The user folder <RunUserDir>/<uid> is opened with O_NOFOLLOW (its parent,
// /run/user, is root's) and must be a folder of the agent's uid. From it,
// openat2 with RESOLVE_NO_SYMLINKS and RESOLVE_BENEATH opens the podman
// folder, which must be the agent's too, and from that the socket, which must
// be a socket of the agent's uid. Each step resolves once, so a symlink the
// agent puts in place at any time is refused, never followed. connect() on
// /proc/self/fd/<n> reaches the inode of the descriptor, not a path.
func (w *ContainerWatcher) openSocket() (string, func(), error) {
	userDir := filepath.Join(w.cfg.RunUserDir, strconv.Itoa(w.cfg.UID))
	user, err := unix.Open(userDir, unix.O_PATH|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return "", nil, fmt.Errorf("%w: %s: %v", ErrContainerSocket, userDir, err)
	}
	defer func() { _ = unix.Close(user) }()
	if err := w.ownedFD(user, unix.S_IFDIR, userDir); err != nil {
		return "", nil, err
	}
	podman, err := openPathBeneath(user, "podman", unix.O_DIRECTORY)
	if err != nil {
		return "", nil, fmt.Errorf("%w: %s/podman: %v", ErrContainerSocket, userDir, err)
	}
	defer func() { _ = unix.Close(podman) }()
	if err := w.ownedFD(podman, unix.S_IFDIR, "podman"); err != nil {
		return "", nil, err
	}
	sock, err := openPathBeneath(podman, "podman.sock", 0)
	if err != nil {
		return "", nil, fmt.Errorf("%w: podman.sock: %v", ErrContainerSocket, err)
	}
	if err := w.ownedFD(sock, unix.S_IFSOCK, "podman.sock"); err != nil {
		_ = unix.Close(sock)
		return "", nil, err
	}
	return "/proc/self/fd/" + strconv.Itoa(sock), func() { _ = unix.Close(sock) }, nil
}

// openPathBeneath opens name in dir as an O_PATH descriptor, following no
// symlink and never leaving dir.
func openPathBeneath(dir int, name string, flags uint64) (int, error) {
	return unix.Openat2(dir, name, &unix.OpenHow{
		Flags:   unix.O_PATH | unix.O_NOFOLLOW | unix.O_CLOEXEC | flags,
		Resolve: unix.RESOLVE_NO_SYMLINKS | unix.RESOLVE_BENEATH | unix.RESOLVE_NO_MAGICLINKS,
	})
}

// ownedFD checks that fd is of the file type typ and owned by the agent's uid.
func (w *ContainerWatcher) ownedFD(fd int, typ uint32, name string) error {
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		return fmt.Errorf("%w: %s: %v", ErrContainerSocket, name, err)
	}
	if st.Mode&unix.S_IFMT != typ || int(st.Uid) != w.cfg.UID {
		return fmt.Errorf("%w: %s is not a %s of uid %d", ErrContainerSocket, name, typeName(typ), w.cfg.UID)
	}
	return nil
}

func typeName(typ uint32) string {
	if typ == unix.S_IFSOCK {
		return "socket"
	}
	return "folder"
}
