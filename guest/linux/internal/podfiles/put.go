//go:build unix

package podfiles

import (
	"crypto/rand"
	"errors"
	"fmt"
	"io"
	"os"
	"regexp"
	"strconv"

	"github.com/iRavenIO/aviary/go/link"
	"golang.org/x/sys/unix"
)

// put writes the files of in below m.Path. They wait in a folder of their own until the last byte is there and
// the digest is right; then each takes its place in one step.
func put(m link.Put, in io.Reader) error {
	root, err := openFolder(m.Path, true)
	if err != nil {
		return err
	}
	defer root.close()
	root.clearWaiting()
	name := waiting + rand.Text()
	if err := unix.Mkdirat(root.fd(), name, 0o700); err != nil {
		return &os.PathError{Op: "make", Path: name, Err: err}
	}
	wait, err := root.step(name, false)
	if err != nil {
		return err
	}
	var tree *link.Tree
	defer func() {
		if tree != nil {
			for i := range tree.Entries {
				_ = unix.Unlinkat(wait.fd(), strconv.Itoa(i), 0)
			}
		}
		wait.close()
		_ = unix.Unlinkat(root.fd(), name, unix.AT_REMOVEDIR)
	}()

	number := map[string]int{}
	err = link.ReadFiles(in, link.KeeperSide, 0, func(t *link.Tree) error {
		tree = t
		if len(t.Notes) > 0 {
			return fail(link.FailedRefused, "a note among the files")
		}
		for i, e := range t.Entries {
			if e.Kind == link.DeletedEntry {
				return fail(link.FailedRefused, "a deleted path among the files")
			}
			number[e.Path] = i
		}
		return root.fits(t)
	}, func(e link.Entry, r io.Reader) error {
		f, err := openAt(wait.fd(), strconv.Itoa(number[e.Path]), unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL, 0o600)
		if err != nil {
			return err
		}
		_, err = io.Copy(f, r)
		mode := os.FileMode(0o644)
		if e.Executable {
			mode = 0o755
		}
		return errors.Join(err, f.Chmod(mode), f.Close())
	})
	if err != nil {
		return err
	}
	if err := root.fits(tree); err != nil {
		return err
	}
	for i, e := range tree.Entries {
		if err := root.place(wait, strconv.Itoa(i), e); err != nil {
			return fmt.Errorf("some of the files are in place and not all: %w", err)
		}
	}
	return nil
}

// waiting begins the name of the folder in which files wait. One is left when the process of a put was killed.
const waiting = ".aviary-put-"

var waitingForm = regexp.MustCompile(`^\.aviary-put-[A-Z2-7]{26}$`)

func isWaiting(name string) bool { return waitingForm.MatchString(name) }

// clearWaiting removes what earlier puts left. Only one put runs at a time. What does not look like that stays.
func (d folder) clearWaiting() {
	names, _ := d.f.Readdirnames(-1) // of a folder that cannot be listed nothing is removed
	for _, name := range names {
		if !isWaiting(name) {
			continue
		}
		old, err := d.step(name, false)
		if err != nil {
			continue // a file or a link of the program
		}
		inside, _ := old.f.Readdirnames(-1)
		for _, one := range inside {
			if _, err := strconv.Atoi(one); err == nil {
				_ = unix.Unlinkat(old.fd(), one, 0)
			}
		}
		old.close()
		_ = unix.Unlinkat(d.fd(), name, unix.AT_REMOVEDIR)
	}
}

// fits looks for what is in the way, before anything is changed.
func (d folder) fits(t *link.Tree) error {
	for _, e := range t.Entries {
		parts := split(e.Path)
		at, err := d.walk(parts[:len(parts)-1], false)
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil {
			return err
		}
		st, err := at.stat(parts[len(parts)-1])
		at.close()
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil {
			return err
		}
		if isFolder := st.Mode&unix.S_IFMT == unix.S_IFDIR; isFolder != (e.Kind == link.FolderEntry) {
			return fail(link.FailedRefused, "%q is a folder on one side only", e.Path)
		}
	}
	return nil
}

func (d folder) place(wait folder, number string, e link.Entry) error {
	parts := split(e.Path)
	if e.Kind == link.FolderEntry {
		at, err := d.walk(parts, true)
		if err == nil {
			at.close()
		}
		return err
	}
	if e.Kind == link.LinkEntry {
		if err := unix.Symlinkat(e.Target, wait.fd(), number); err != nil {
			return &os.PathError{Op: "link", Path: e.Path, Err: err}
		}
	}
	at, err := d.walk(parts[:len(parts)-1], true)
	if err != nil {
		return err
	}
	defer at.close()
	// It replaces a link and does not follow it.
	if err := unix.Renameat(wait.fd(), number, at.fd(), parts[len(parts)-1]); err != nil {
		return &os.PathError{Op: "put", Path: e.Path, Err: err}
	}
	return nil
}
