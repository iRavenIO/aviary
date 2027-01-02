//go:build unix

// Package podfiles moves files between the program's tree in a pod and the keeper (go/link, SPEC.md,
// section 9).
//
// Two processes use it. Serve runs as the program's user and does all that touches the program's tree: put,
// get and clone. Base runs in the guest program, as root, and never opens the program's tree: it gets what
// Serve read, keeps a copy where the program cannot go, and makes the result from the two.
package podfiles

import (
	"errors"
	"fmt"
	"io"
	"os"
	"slices"
	"strings"

	"github.com/iRavenIO/aviary/go/link"
	"golang.org/x/sys/unix"
)

// Error is a failure with the code that the keeper gets.
type Error struct {
	Code string
	Text string
}

func (e *Error) Error() string { return e.Text }

func fail(code, format string, a ...any) error { return &Error{code, fmt.Sprintf(format, a...)} }

// Failure makes the message for an error.
func Failure(err error) link.Failed {
	code := link.FailedOther
	var own *Error
	var told *link.FailedError
	switch {
	case errors.As(err, &own):
		code = own.Code
	case errors.As(err, &told):
		return told.Failed
	case errors.Is(err, link.ErrTooLarge):
		code = link.FailedTooLarge
	case errors.Is(err, link.ErrChanged):
		code = link.FailedChanged
	case errors.Is(err, link.ErrChannel):
		code = link.FailedRefused
	case errors.Is(err, os.ErrNotExist):
		code = link.FailedNotFound
	}
	text := strings.ToValidUTF8(err.Error(), "?")
	return link.Failed{Code: code, Error: strings.ToValidUTF8(text[:min(len(text), 512)], "")}
}

// folder is an open folder. Everything goes from one open folder to the next, by one name at a time, and never
// through a link. So no link that the program makes, before or meanwhile, leads a path elsewhere. This is what
// openat2 with RESOLVE_BENEATH and RESOLVE_NO_SYMLINKS does, without the need for a kernel and a system call
// filter that allow it.
type folder struct{ f *os.File }

func (d folder) fd() int { return int(d.f.Fd()) }

func (d folder) close() { _ = d.f.Close() }

func openAt(at int, name string, flags int, mode uint32) (*os.File, error) {
	for {
		fd, err := unix.Openat(at, name, flags|unix.O_NOFOLLOW|unix.O_CLOEXEC, mode)
		if errors.Is(err, unix.EINTR) {
			continue
		}
		if err != nil {
			return nil, &os.PathError{Op: "open", Path: name, Err: err}
		}
		return os.NewFile(uintptr(fd), name), nil
	}
}

// step opens the folder name in d. When make is true it makes a folder that is not there.
func (d folder) step(name string, make bool) (folder, error) {
	if make {
		if err := unix.Mkdirat(d.fd(), name, 0o755); err != nil && !errors.Is(err, unix.EEXIST) {
			if _, serr := d.stat(name); serr != nil {
				return folder{}, &os.PathError{Op: "make", Path: name, Err: err}
			}
		}
	}
	f, err := openAt(d.fd(), name, unix.O_RDONLY|unix.O_DIRECTORY, 0)
	if errors.Is(err, unix.EACCES) {
		// A folder on the way may be one that cannot be listed.
		f, err = openAt(d.fd(), name, throughOnly|unix.O_DIRECTORY, 0)
	}
	if errors.Is(err, unix.ENOTDIR) || errors.Is(err, unix.ELOOP) {
		return folder{}, fail(link.FailedRefused, "%q on the way is a link or no folder", name)
	}
	if err != nil {
		return folder{}, err
	}
	return folder{f}, nil
}

// walk opens the folder at a path of names below d. d stays open.
func (d folder) walk(parts []string, make bool) (folder, error) {
	here, err := openAt(d.fd(), ".", unix.O_RDONLY|unix.O_DIRECTORY, 0)
	if errors.Is(err, unix.EACCES) {
		here, err = openAt(d.fd(), ".", throughOnly|unix.O_DIRECTORY, 0)
	}
	if err != nil {
		return folder{}, err
	}
	at := folder{here}
	for _, p := range parts {
		next, err := at.step(p, make)
		at.close()
		if err != nil {
			return folder{}, err
		}
		at = next
	}
	return at, nil
}

func split(path string) []string {
	return slices.DeleteFunc(strings.Split(path, "/"), func(p string) bool { return p == "" || p == "." })
}

// openFolder opens an absolute path.
func openFolder(path string, make bool) (folder, error) {
	top, err := os.Open("/")
	if err != nil {
		return folder{}, err
	}
	defer func() { _ = top.Close() }()
	return folder{top}.walk(split(path), make)
}

func (d folder) stat(name string) (unix.Stat_t, error) {
	var st unix.Stat_t
	if err := unix.Fstatat(d.fd(), name, &st, unix.AT_SYMLINK_NOFOLLOW); err != nil {
		return st, &os.PathError{Op: "look at", Path: name, Err: err}
	}
	return st, nil
}

func (d folder) readlink(name string) (string, error) {
	buf := make([]byte, 8192)
	n, err := unix.Readlinkat(d.fd(), name, buf)
	if err != nil {
		return "", err
	}
	return string(buf[:n]), nil
}

// openFile opens the regular file at a path below d for reading.
func (d folder) openFile(path string) (*os.File, error) {
	parts := split(path)
	at, err := d.walk(parts[:len(parts)-1], false)
	if err != nil {
		return nil, err
	}
	defer at.close()
	// Without O_NONBLOCK a pipe that took the place of the file would wait for ever.
	f, err := openAt(at.fd(), parts[len(parts)-1], unix.O_RDONLY|unix.O_NONBLOCK|unix.O_NOCTTY, 0)
	if errors.Is(err, unix.ELOOP) || errors.Is(err, os.ErrNotExist) {
		return nil, link.ErrChanged
	}
	if err != nil {
		return nil, err
	}
	if fi, err := f.Stat(); err != nil || !fi.Mode().IsRegular() {
		_ = f.Close()
		return nil, link.ErrChanged
	}
	return f, nil
}

func isGit(name string) bool { return strings.EqualFold(name, ".git") }

// list adds everything below d to t. A thing that no entry can carry becomes a note.
func (d folder) list(t *link.Tree, prefix string, withoutGit bool) error {
	names, err := d.f.Readdirnames(-1)
	if err != nil {
		return err
	}
	slices.Sort(names)
	for _, name := range names {
		if withoutGit && isGit(name) {
			continue
		}
		path := prefix + name
		if isWaiting(name) {
			if err := t.Note(path, "files of a put that broke off"); err != nil {
				return err
			}
			continue
		}
		st, err := d.stat(name)
		if errors.Is(err, os.ErrNotExist) {
			continue // gone since the names were read
		}
		if err != nil {
			return err
		}
		if err := d.listOne(t, name, path, st, withoutGit); err != nil {
			return err
		}
	}
	return nil
}

func (d folder) listOne(t *link.Tree, name, path string, st unix.Stat_t, withoutGit bool) error {
	if !link.ValidPath(path) {
		return t.Note(path, "the name or the depth cannot be sent")
	}
	switch st.Mode & unix.S_IFMT {
	case unix.S_IFREG:
		if unix.Faccessat(d.fd(), name, unix.R_OK, 0) != nil {
			return t.Note(path, "it cannot be read")
		}
		return t.Add(link.Entry{Path: path, Kind: link.FileEntry, Executable: st.Mode&0o100 != 0, Size: st.Size})
	case unix.S_IFLNK:
		target, err := d.readlink(name)
		if err != nil {
			return link.ErrChanged
		}
		if !link.ValidTarget(path, target) {
			return t.Note(path, "a link that can lead out of the folder")
		}
		if withoutGit && slices.ContainsFunc(split(target), isGit) {
			return t.Note(path, "a link into .git")
		}
		return t.Add(link.Entry{Path: path, Kind: link.LinkEntry, Target: target})
	case unix.S_IFDIR:
		f, err := openAt(d.fd(), name, unix.O_RDONLY|unix.O_DIRECTORY, 0)
		if errors.Is(err, unix.EACCES) {
			return t.Note(path, "it cannot be read")
		}
		if err != nil {
			return link.ErrChanged
		}
		next := folder{f}
		defer next.close()
		if err := t.Add(link.Entry{Path: path, Kind: link.FolderEntry}); err != nil {
			return err
		}
		return next.list(t, path+"/", withoutGit)
	}
	return t.Note(path, "it is no file, folder or link")
}

// get answers a Get.
func get(m link.Get, out io.Writer, live bool) error {
	parts := split(m.Path)
	t := link.NewTree(m.MaxBytes)
	if len(parts) == 0 {
		return fail(link.FailedRefused, "the whole machine is no folder to send")
	}
	name := parts[len(parts)-1]
	above, err := openFolder(strings.Join(parts[:len(parts)-1], "/"), false)
	if err != nil {
		return err
	}
	defer above.close()
	st, err := above.stat(name)
	if err != nil {
		return err
	}
	from := above
	switch st.Mode & unix.S_IFMT {
	case unix.S_IFDIR:
		if from, err = above.step(name, false); err != nil {
			return err
		}
		defer from.close()
		if err := from.list(t, "", m.WithoutGit); err != nil {
			return err
		}
	case unix.S_IFREG:
		if err := above.listOne(t, name, name, st, false); err != nil {
			return err
		}
		if len(t.Entries) != 1 {
			return fail(link.FailedRefused, "the file cannot be read or named")
		}
	default:
		return fail(link.FailedRefused, "it is no file and no folder")
	}
	return link.SendFiles(out, t, func(e link.Entry) (io.ReadCloser, error) {
		f, err := from.openFile(e.Path)
		if err != nil || !live {
			return f, err
		}
		return struct {
			io.Reader
			io.Closer
		}{io.LimitReader(f, e.Size), f}, nil
	})
}
