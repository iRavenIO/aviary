package browser

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"

	"golang.org/x/sys/unix"
)

// DownloadFileMode is the mode of a download moved into the project
// folder. 0644, like a file the agent saves itself.
const DownloadFileMode = 0o644

// moveName checks a name a moved download gets or is saved under: one path
// element, not empty, no leading dot, no '/', no NUL.
func moveName(name string) error {
	if name == "" || name[0] == '.' || strings.ContainsAny(name, "/\x00") {
		return fmt.Errorf("browser: the download name %q is refused", name)
	}
	return nil
}

// moveDownloadFile moves the file srcName in srcDir into dstDir as
// dstName, owned by uid and gid (the agent user), and removes the source
// Both folders are opened once, one path element at a time, with no
// link followed, and every later step works on those descriptors, so a
// folder swapped for a link after a check leads nowhere.
// The source must be a regular file with one link. The target is made new
// (O_EXCL, O_NOFOLLOW) with the agent's file system ids on Linux, so it can
// only be made where the agent could make it itself. The bytes are copied,
// not renamed: the project folder may be a share.
func moveDownloadFile(srcDir, srcName, dstDir, dstName string, uid, gid int) error {
	if err := moveName(srcName); err != nil {
		return err
	}
	if err := moveName(dstName); err != nil {
		return err
	}
	src, err := openDirNoFollow(srcDir)
	if err != nil {
		return fmt.Errorf("browser: the download folder: %w", err)
	}
	defer func() { _ = src.Close() }()
	dst, err := openDirNoFollow(dstDir)
	if err != nil {
		return fmt.Errorf("browser: the project folder: %w", err)
	}
	defer func() { _ = dst.Close() }()
	fd, err := unix.Openat(int(src.Fd()), srcName, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return err
	}
	in := os.NewFile(uintptr(fd), srcName)
	defer func() { _ = in.Close() }()
	st, err := in.Stat()
	if err != nil {
		return err
	}
	if !st.Mode().IsRegular() || links(st) != 1 {
		return errors.New("browser: the download is not a regular file with one link")
	}
	var out *os.File
	err = asUser(uid, gid, func() error {
		ofd, err := unix.Openat(int(dst.Fd()), dstName,
			unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, DownloadFileMode)
		if err == nil {
			out = os.NewFile(uintptr(ofd), dstName)
		}
		return err
	})
	if errors.Is(err, fs.ErrExist) {
		// A name taken in the project folder is refused,
		// never overwritten.
		return fmt.Errorf("browser: %s is in the project folder already", dstName)
	}
	if err != nil {
		return err
	}
	if err := fillNew(out, in, uid, gid); err != nil {
		_ = unix.Unlinkat(int(dst.Fd()), dstName, 0)
		return err
	}
	return unix.Unlinkat(int(src.Fd()), srcName, 0)
}

// openDirNoFollow opens the absolute folder path from "/", one element at
// a time, refusing a link in any element.
func openDirNoFollow(path string) (*os.File, error) {
	if !filepath.IsAbs(path) || filepath.Clean(path) != path {
		return nil, errors.New("not a clean absolute path")
	}
	fd, err := unix.Open("/", unix.O_RDONLY|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, err
	}
	for _, part := range strings.Split(path, "/")[1:] {
		if part == "" {
			continue
		}
		next, err := unix.Openat(fd, part, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		_ = unix.Close(fd)
		if err != nil {
			return nil, err
		}
		fd = next
	}
	return os.NewFile(uintptr(fd), path), nil
}

// fillNew gives out its owner and the bytes of in, and closes it.
func fillNew(out, in *os.File, uid, gid int) error {
	err := func() error {
		if uid >= 0 || gid >= 0 {
			if err := out.Chown(uid, gid); err != nil {
				return err
			}
		}
		if _, err := io.Copy(out, in); err != nil {
			return err
		}
		return out.Sync()
	}()
	if cerr := out.Close(); err == nil {
		err = cerr
	}
	return err
}

// links is the link count of a file.
func links(st fs.FileInfo) uint64 {
	if s, ok := st.Sys().(*syscall.Stat_t); ok {
		return uint64(s.Nlink) //nolint:unconvert // uint16 on darwin
	}
	return 0
}
