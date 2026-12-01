package run

import (
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// WriteHomeFiles writes the files of configureRun into the agent user's home.
//
// This runs as root, before the agent exists, with paths the host chose. A
// path may not leave the home: it is refused when it is empty or absolute or
// has an empty, "." or ".." component, and every step below the home is made
// with openat on a descriptor, with O_NOFOLLOW, so a link on the way (one the
// image holds, for example) is refused and never followed. A file that is
// already there is replaced, not written through: its name is unlinked, so a
// hard link keeps its other name untouched. A link in the last place is
// refused.
//
// Folders made on the way and the files belong to uid and gid. Folders are
// mode 0700. Spec is silent: the folder mode.
func WriteHomeFiles(home string, uid, gid int, files []proto.HomeFile) error {
	if len(files) > proto.HomeFiles {
		return fmt.Errorf("%d home files, more than %d", len(files), proto.HomeFiles)
	}
	total := 0
	for _, f := range files {
		total += len(f.Data)
	}
	if total > proto.HomeFilesBytes {
		return fmt.Errorf("home files hold %d bytes, more than %d", total, proto.HomeFilesBytes)
	}
	// Check every path before the first write, so a refused path leaves the
	// home as it was.
	for _, f := range files {
		if _, err := splitHomePath(f.Path); err != nil {
			return err
		}
		if !proto.ValidHomeFileMode(f.Mode) {
			return fmt.Errorf("home file %q: mode %q is not valid", f.Path, f.Mode)
		}
	}
	if len(files) == 0 {
		return nil
	}
	if !strings.HasPrefix(home, "/") {
		return fmt.Errorf("home %q is not absolute", home)
	}
	root, err := openNoFollowDir(unix.AT_FDCWD, home)
	if err != nil {
		return fmt.Errorf("open home %s: %w", home, err)
	}
	defer func() { _ = unix.Close(root) }()
	for _, f := range files {
		if err := writeHomeFile(root, uid, gid, f); err != nil {
			return fmt.Errorf("home file %q: %w", f.Path, err)
		}
	}
	return nil
}

// splitHomePath returns the components of a path relative to the home.
func splitHomePath(p string) ([]string, error) {
	switch {
	case p == "":
		return nil, errors.New("home file: empty path")
	case strings.HasPrefix(p, "/"):
		return nil, fmt.Errorf("home file %q: absolute path", p)
	case strings.ContainsRune(p, 0):
		return nil, fmt.Errorf("home file %q: NUL in path", p)
	}
	parts := strings.Split(p, "/")
	for _, c := range parts {
		switch c {
		case "", ".", "..":
			return nil, fmt.Errorf("home file %q: component %q is not allowed", p, c)
		}
	}
	return parts, nil
}

// openNoFollowDir opens name below dir as a folder and never follows a link
// in the last place.
func openNoFollowDir(dir int, name string) (int, error) {
	fd, err := unix.Openat(dir, name, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return -1, err
	}
	return fd, nil
}

func writeHomeFile(root, uid, gid int, f proto.HomeFile) error {
	parts, err := splitHomePath(f.Path)
	if err != nil {
		return err
	}
	mode, err := strconv.ParseUint(f.Mode, 8, 32)
	if err != nil {
		return err
	}
	dir := root
	owned := false // dir is a descriptor this function opened
	closeDir := func() {
		if owned {
			_ = unix.Close(dir)
		}
	}
	defer closeDir()
	for _, name := range parts[:len(parts)-1] {
		created := false
		if err := unix.Mkdirat(dir, name, 0o700); err == nil {
			created = true
		} else if !errors.Is(err, unix.EEXIST) {
			return err
		}
		next, err := openNoFollowDir(dir, name)
		if err != nil {
			return fmt.Errorf("%s is not a plain folder: %w", name, err)
		}
		if created {
			if err := unix.Fchown(next, uid, gid); err != nil {
				_ = unix.Close(next)
				return err
			}
		}
		closeDir()
		dir, owned = next, true
	}
	return createHomeFile(dir, parts[len(parts)-1], uid, gid, uint32(mode), f.Data)
}

func createHomeFile(dir int, name string, uid, gid int, mode uint32, data []byte) error {
	var st unix.Stat_t
	switch err := unix.Fstatat(dir, name, &st, unix.AT_SYMLINK_NOFOLLOW); {
	case err == nil:
		switch st.Mode & unix.S_IFMT {
		case unix.S_IFLNK:
			return errors.New("a link is in the way")
		case unix.S_IFREG:
			if err := unix.Unlinkat(dir, name, 0); err != nil {
				return err
			}
		default:
			return errors.New("something that is not a plain file is in the way")
		}
	case !errors.Is(err, unix.ENOENT):
		return err
	}
	fd, err := unix.Openat(dir, name,
		unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0o600)
	if err != nil {
		return err
	}
	file := os.NewFile(uintptr(fd), name)
	fail := func(err error) error {
		_ = file.Close()
		return err
	}
	if err := unix.Fchown(fd, uid, gid); err != nil {
		return fail(err)
	}
	if _, err := file.Write(data); err != nil {
		return fail(err)
	}
	if err := unix.Fchmod(fd, mode); err != nil {
		return fail(err)
	}
	return file.Close()
}
