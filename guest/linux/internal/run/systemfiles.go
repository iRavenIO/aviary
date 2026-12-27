package run

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"strings"

	"golang.org/x/sys/unix"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// systemRoot is the folder the paths of system files are below. Tests of the
// Runner change it, so they never touch the real /etc.
var systemRoot = "/etc"

// WriteSystemFiles writes the system files of configureRun: root-owned files below /etc, for example the run's
// managed settings drop-in of the agent.
//
// This runs as root with paths the host chose. Each path is checked again
// here: absolute, clean, below /etc/. etc is the folder that stands for /etc
// (a parameter, so tests use a temporary folder). Every step below it is
// opened with openat, O_NOFOLLOW and O_DIRECTORY, so a link on the way is
// refused and never followed. A missing folder is made mode 0755 and owned by
// root. A folder (etc included) that is not owned by root or that group or
// other may write to is refused: its owner could swap a step between the
// check and the write. The file is written under a temporary name in its
// folder with O_EXCL, given its mode and root as owner, and then renamed over
// the target, so a link or an old file at the target is replaced and never
// written through. An error names the path, never the data.
func WriteSystemFiles(etc string, files []proto.SystemFile) error {
	return writeSystemFiles(etc, 0, 0, files)
}

// writeSystemFiles is WriteSystemFiles with the owner as a parameter: tests
// that do not run as root pass their own ids.
func writeSystemFiles(etc string, uid, gid int, files []proto.SystemFile) error {
	if len(files) > proto.SystemFiles {
		return fmt.Errorf("%d system files, more than %d", len(files), proto.SystemFiles)
	}
	total := 0
	for _, f := range files {
		total += len(f.Data)
	}
	if total > proto.SystemFilesBytes {
		return fmt.Errorf("system files hold %d bytes, more than %d", total, proto.SystemFilesBytes)
	}
	// Check every path before the first write, so a refused path leaves /etc
	// as it was.
	seen := map[string]bool{}
	for _, f := range files {
		if _, err := splitSystemPath(f.Path); err != nil {
			return err
		}
		if _, err := systemFileMode(f.Mode); err != nil {
			return fmt.Errorf("system file %q: %w", f.Path, err)
		}
		if seen[f.Path] {
			return fmt.Errorf("system file %q: named twice", f.Path)
		}
		seen[f.Path] = true
	}
	if len(files) == 0 {
		return nil
	}
	if !strings.HasPrefix(etc, "/") {
		return fmt.Errorf("system root %q is not absolute", etc)
	}
	for _, f := range files {
		if err := writeSystemFileBelow(etc, uid, gid, f); err != nil {
			return fmt.Errorf("system file %q: %w", f.Path, err)
		}
	}
	return nil
}

// systemFileList names the system files of the last configureRun, one a line.
// A run VM's disk can boot again for the run that takes it over, and a file that run no longer sends must not stay in force.
const systemFileList = "/etc/aviary/.system-files"

// replaceSystemFiles removes the files of an earlier configureRun on this disk
// that are not in files, writes files and notes their paths. The note is from
// the disk and is not trusted: every path passes the same checks as a write,
// and no link is followed.
func replaceSystemFiles(etc string, uid, gid int, files []proto.SystemFile) error {
	list := filepath.Join(etc, strings.TrimPrefix(systemFileList, "/etc/"))
	old, err := os.ReadFile(list)
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return fmt.Errorf("read the list of system files: %w", err)
	}
	keep := map[string]bool{}
	var names strings.Builder
	for _, f := range files {
		keep[f.Path] = true
		names.WriteString(f.Path + "\n")
	}
	for _, p := range strings.Split(string(old), "\n") {
		if p == "" || keep[p] {
			continue
		}
		if err := removeSystemFile(etc, p); err != nil {
			return fmt.Errorf("remove the old system file %q: %w", p, err)
		}
	}
	if err := writeSystemFiles(etc, uid, gid, files); err != nil {
		return err
	}
	if len(files) == 0 && old == nil {
		return nil
	}
	return writeSystemFileBelow(etc, uid, gid, proto.SystemFile{
		Path: systemFileList, Mode: proto.SystemFileModePrivate, Data: []byte(names.String()),
	})
}

// removeSystemFile unlinks the file at p below etc. A path that is not a
// system file path, and a folder on the way that is a link or gone, leave
// everything as it is. A folder at p stays.
func removeSystemFile(etc, p string) error {
	parts, err := splitSystemPath(p)
	if err != nil {
		return nil // not a path this code wrote
	}
	dir, err := openNoFollowDir(unix.AT_FDCWD, etc)
	if err != nil {
		return err
	}
	defer func() { _ = unix.Close(dir) }()
	for _, name := range parts[:len(parts)-1] {
		next, err := openNoFollowDir(dir, name)
		if err != nil {
			return nil // nothing of ours is behind it
		}
		_ = unix.Close(dir)
		dir = next
	}
	var st unix.Stat_t
	if err := unix.Fstatat(dir, parts[len(parts)-1], &st, unix.AT_SYMLINK_NOFOLLOW); err != nil {
		if errors.Is(err, unix.ENOENT) {
			return nil
		}
		return err
	}
	if st.Mode&unix.S_IFMT == unix.S_IFDIR {
		return nil
	}
	return unix.Unlinkat(dir, parts[len(parts)-1], 0)
}

// writeSystemFileBelow opens and checks the root folder etc, then writes f.
func writeSystemFileBelow(etc string, uid, gid int, f proto.SystemFile) error {
	root, err := openNoFollowDir(unix.AT_FDCWD, etc)
	if err != nil {
		return fmt.Errorf("open %s: %w", etc, err)
	}
	defer func() { _ = unix.Close(root) }()
	if err := checkSystemFolder(root, uid); err != nil {
		return fmt.Errorf("%s: %w", etc, err)
	}
	return writeSystemFile(root, uid, gid, f)
}

// splitSystemPath returns the components of a system file's path below /etc.
func splitSystemPath(p string) ([]string, error) {
	switch {
	case len(p) > proto.SystemFilePathBytes:
		return nil, fmt.Errorf("system file: path longer than %d bytes", proto.SystemFilePathBytes)
	case strings.ContainsRune(p, 0):
		return nil, fmt.Errorf("system file %q: NUL in path", p)
	case !strings.HasPrefix(p, "/etc/"):
		return nil, fmt.Errorf("system file %q: not below /etc/", p)
	case path.Clean(p) != p:
		return nil, fmt.Errorf("system file %q: path is not clean", p)
	}
	parts := strings.Split(strings.TrimPrefix(p, "/etc/"), "/")
	for _, c := range parts {
		switch c {
		case "", ".", "..":
			return nil, fmt.Errorf("system file %q: component %q is not allowed", p, c)
		}
	}
	return parts, nil
}

func systemFileMode(m string) (uint32, error) {
	switch m {
	case proto.SystemFileModeShared:
		return 0o644, nil
	case proto.SystemFileModePrivate:
		return 0o600, nil
	}
	return 0, fmt.Errorf("mode %q is not 0644 or 0600", m)
}

// checkSystemFolder refuses a folder that is not owned by uid or that group
// or other may write to.
func checkSystemFolder(fd, uid int) error {
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		return err
	}
	if st.Mode&unix.S_IFMT != unix.S_IFDIR {
		return errors.New("not a folder")
	}
	if int(st.Uid) != uid {
		return fmt.Errorf("folder owned by uid %d, not %d", st.Uid, uid)
	}
	if st.Mode&0o022 != 0 {
		return fmt.Errorf("folder mode %#o is writable by group or other", st.Mode&0o7777)
	}
	return nil
}

func writeSystemFile(root, uid, gid int, f proto.SystemFile) error {
	parts, err := splitSystemPath(f.Path)
	if err != nil {
		return err
	}
	mode, err := systemFileMode(f.Mode)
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
		if err := unix.Mkdirat(dir, name, 0o755); err == nil {
			created = true
		} else if !errors.Is(err, unix.EEXIST) {
			return err
		}
		next, err := openNoFollowDir(dir, name)
		if err != nil {
			return fmt.Errorf("%s is not a plain folder: %w", name, err)
		}
		if created {
			// The umask may have taken bits; set the mode and the owner.
			if err := firstErr(unix.Fchown(next, uid, gid), unix.Fchmod(next, 0o755)); err != nil {
				_ = unix.Close(next)
				return err
			}
		}
		if err := checkSystemFolder(next, uid); err != nil {
			_ = unix.Close(next)
			return fmt.Errorf("%s: %w", name, err)
		}
		closeDir()
		dir, owned = next, true
	}
	return replaceSystemFile(dir, parts[len(parts)-1], uid, gid, mode, f.Data)
}

func firstErr(errs ...error) error {
	for _, err := range errs {
		if err != nil {
			return err
		}
	}
	return nil
}

// replaceSystemFile writes data to a new file in dir and renames it over
// name. rename replaces whatever entry name is (a file or a link) and never
// follows it; a folder at name makes it fail.
func replaceSystemFile(dir int, name string, uid, gid int, mode uint32, data []byte) error {
	tmp, err := systemTempName()
	if err != nil {
		return err
	}
	// O_EXCL and O_NOFOLLOW: a file, a hard link or a link someone put at
	// the temporary name is never opened or written through.
	fd, err := unix.Openat(dir, tmp,
		unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0o600)
	if err != nil {
		return err
	}
	file := os.NewFile(uintptr(fd), tmp)
	fail := func(err error) error {
		_ = file.Close()
		_ = unix.Unlinkat(dir, tmp, 0)
		return err
	}
	if err := unix.Fchown(fd, uid, gid); err != nil {
		return fail(err)
	}
	if err := unix.Fchmod(fd, mode); err != nil {
		return fail(err)
	}
	if _, err := file.Write(data); err != nil {
		return fail(err)
	}
	if err := file.Sync(); err != nil {
		return fail(err)
	}
	if err := file.Close(); err != nil {
		_ = unix.Unlinkat(dir, tmp, 0)
		return err
	}
	if err := unix.Renameat(dir, tmp, dir, name); err != nil {
		_ = unix.Unlinkat(dir, tmp, 0)
		return err
	}
	return nil
}

// systemTempName is the random name of a new file before its rename. A
// variable so a test can make it predictable.
var systemTempName = func() (string, error) {
	var suffix [8]byte
	if _, err := rand.Read(suffix[:]); err != nil {
		return "", err
	}
	return ".aviary-" + hex.EncodeToString(suffix[:]) + ".tmp", nil
}
