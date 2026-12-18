//go:build linux

package run

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path"
	"strings"
	"syscall"
)

// osHost is the real Host: the Linux mount calls and the file system.
type osHost struct{}

func (osHost) Mount(source, target, fstype string, f MountFlags) error {
	var flags uintptr
	if f.NoSuid {
		flags |= syscall.MS_NOSUID
	}
	if f.NoDev {
		flags |= syscall.MS_NODEV
	}
	return syscall.Mount(source, target, fstype, flags, "")
}

func (osHost) Bind(source, target string) error {
	return syscall.Mount(source, target, "", syscall.MS_BIND, "")
}

// BindReadOnly implements VolumeBinder. A bind takes the flags of its source
// mount, so the read-only, nosuid and nodev flags are set by a second call,
// MS_REMOUNT with MS_BIND, which changes only this bind (ruling L5).
func (osHost) BindReadOnly(source, target string) error {
	if err := syscall.Mount(source, target, "", syscall.MS_BIND, ""); err != nil {
		return err
	}
	flags := uintptr(syscall.MS_REMOUNT | syscall.MS_BIND | syscall.MS_RDONLY | syscall.MS_NOSUID | syscall.MS_NODEV)
	if err := syscall.Mount("", target, "", flags, ""); err != nil {
		_ = syscall.Unmount(target, syscall.MNT_DETACH)
		return fmt.Errorf("make it read-only: %w", err)
	}
	return nil
}

// MakeMountPoint implements VolumeBinder: each component from / is made and
// opened with O_NOFOLLOW from the one before (walk.go), so a link in the image,
// such as /var/run, is never followed.
func (osHost) MakeMountPoint(p string) error {
	f, err := makeFoldersBeneath("/", strings.TrimPrefix(path.Clean(p), "/"))
	if err != nil {
		return err
	}
	return f.Close()
}

// Unmount implements VolumeBinder.
func (osHost) Unmount(target string) error {
	return syscall.Unmount(target, syscall.MNT_DETACH)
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

// MountPoints implements MountLister, from /proc/self/mountinfo.
func (osHost) MountPoints() (map[string]bool, error) {
	data, err := os.ReadFile("/proc/self/mountinfo")
	if err != nil {
		return nil, err
	}
	return parseMountPoints(string(data)), nil
}

// MountReadOnly implements MountFlagReader, from /proc/self/mountinfo.
func (osHost) MountReadOnly(p string) (ro, found bool, err error) {
	data, err := os.ReadFile("/proc/self/mountinfo")
	if err != nil {
		return false, false, err
	}
	ro, found = parseMountReadOnly(string(data), p)
	return ro, found, nil
}
