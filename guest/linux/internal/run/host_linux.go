//go:build linux

package run

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"syscall"
)

// osHost is the real Host: the Linux mount calls and the file system.
type osHost struct{}

func (osHost) Mount(source, target, fstype string) error {
	return syscall.Mount(source, target, fstype, 0, "")
}

func (osHost) Bind(source, target string) error {
	return syscall.Mount(source, target, "", syscall.MS_BIND, "")
}

func (osHost) MkdirAll(p string, mode fs.FileMode) error {
	if err := os.MkdirAll(p, mode); err != nil {
		return err
	}
	return nil
}

func (osHost) MkdirOwned(p string, mode fs.FileMode, uid, gid int) error {
	if err := os.Mkdir(p, mode); err != nil && !errors.Is(err, fs.ErrExist) {
		return err
	}
	// Lchown: a link planted at p is not followed.
	return os.Lchown(p, uid, gid)
}

func (osHost) ReadDir(p string) ([]fs.DirEntry, error) { return os.ReadDir(p) }

func (osHost) IsDir(p string) (bool, error) {
	st, err := os.Lstat(p)
	if errors.Is(err, fs.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return st.IsDir(), nil
}

// BindLocal implements LocalBinder: the target is opened from a descriptor of
// root with no link followed (walk.go), and the bind goes onto the descriptor,
// /proc/self/fd/<n>, so the path is not looked up again.
func (h osHost) BindLocal(root, rel string, create bool, local string, uid, gid int) error {
	f, err := openFolderBeneath(root, rel, create)
	if err != nil {
		return err
	}
	defer f.Close()
	if err := h.MkdirOwned(local, 0o755, uid, gid); err != nil {
		return fmt.Errorf("make %s: %w", local, err)
	}
	return h.Bind(local, fmt.Sprintf("/proc/self/fd/%d", f.Fd()))
}
