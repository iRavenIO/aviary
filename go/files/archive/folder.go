package archive

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"os"
	"path"
	"slices"
	"strings"

	"github.com/iRavenIO/aviary/go/link"
)

// PackFolder writes the files of a folder as an archive that the run API takes. left names what is not in it, and why.
func PackFolder(ctx context.Context, from *os.Root, w io.Writer, most Most) (left map[string]string, err error) {
	a, left := NewWriter(w), map[string]string{}
	names, all, bytes, size := link.CaseNames{}, 0, int64(0), int64(0)
	err = fs.WalkDir(from.FS(), ".", func(name string, d fs.DirEntry, err error) error {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if name == "." || err != nil {
			return err
		}
		skip := func(why string) error {
			left[name] = why
			if d.IsDir() {
				return fs.SkipDir
			}
			return nil
		}
		e := link.Entry{Path: name}
		switch {
		case !link.ValidPath(name):
			return skip("its name cannot stand in an archive")
		case names.Clash(name):
			return skip("another name differs in case only")
		case d.IsDir():
			e.Kind = link.FolderEntry
		case d.Type() == fs.ModeSymlink:
			if e.Target, err = from.Readlink(name); err != nil {
				return err
			}
			if e.Kind = link.LinkEntry; !link.ValidTarget(name, e.Target) {
				return skip("it is a link that leads out of the folder")
			}
		case d.Type().IsRegular():
			e.Kind = link.FileEntry
		default:
			return skip("it is no file, folder or link")
		}
		all, bytes = all+1, bytes+int64(len(name)+len(e.Target))
		if all > most.Entries || bytes > most.Names {
			return ErrTooLarge
		}
		if e.Kind != link.FileEntry {
			return a.Entry(name, e, nil)
		}
		f, err := from.Open(name)
		if err != nil {
			return err
		}
		defer func() { _ = f.Close() }()
		about, err := f.Stat()
		if err != nil {
			return err
		}
		if !about.Mode().IsRegular() {
			return errors.New("a file was changed while it was read")
		}
		e.Size, e.Executable = about.Size(), about.Mode()&0o100 != 0
		if size += e.Size; size > most.Bytes {
			return ErrTooLarge
		}
		return a.Entry(name, e, during{ctx, f})
	})
	return left, errors.Join(err, a.Close())
}

const changed, deleted = "files/", "deleted.json"

// TakeChanges brings the changed files of a run, as the API gives them, into a copy of the folder that the run began with. They are
// hostile: nothing outside of to is written, and a link in to is replaced and never followed. spool is a folder for one file without
// a name. After an error to is good for nothing.
func TakeChanges(ctx context.Context, r io.Reader, spool string, to *os.Root, most Most) error {
	s, err := NewSpool(spool, most.Bytes)
	if err != nil {
		return err
	}
	defer func() { _ = s.Close() }()
	t, err := Unpack(ctx, r, s, most)
	if err != nil {
		return err
	}
	f, err := s.Open(deleted)
	if err != nil {
		return ErrArchive
	}
	var gone []string
	if json.NewDecoder(io.LimitReader(f, most.Names*6)).Decode(&gone) != nil || len(gone) > most.Entries {
		return ErrArchive
	}
	slices.Sort(gone)
	for _, name := range slices.Backward(gone) { // what is in a folder before the folder
		if !link.ValidPath(name) {
			return ErrPath
		}
		// A folder above it can be a link here, or a file. Then it is gone already.
		if real, err := folderOnly(to, path.Dir(name), false); err != nil {
			return err
		} else if real {
			if err := to.RemoveAll(name); err != nil {
				return err
			}
		}
	}
	for _, e := range t.Entries {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		name, good := strings.CutPrefix(e.Path, changed)
		switch {
		case e.Path == deleted && e.Kind == link.FileEntry, e.Path+"/" == changed && e.Kind == link.FolderEntry:
			continue
		case !good || !link.ValidPath(name):
			return ErrPath
		case e.Kind == link.LinkEntry && !link.ValidTarget(name, e.Target):
			return ErrLink
		}
		if e.Kind == link.FolderEntry {
			if _, err := folderOnly(to, name, true); err != nil {
				return err
			}
			continue
		}
		if _, err := folderOnly(to, path.Dir(name), true); err != nil {
			return err
		}
		if err := to.RemoveAll(name); err != nil {
			return err
		}
		if e.Kind == link.LinkEntry {
			if err := to.Symlink(e.Target, name); err != nil {
				return err
			}
			continue
		}
		in, err := s.Open(e.Path)
		if err != nil {
			return err
		}
		if err := write(to, name, e, in); err != nil {
			return err
		}
	}
	return nil
}

func write(to *os.Root, name string, e link.Entry, in io.Reader) error {
	mode := os.FileMode(0o600)
	if e.Executable {
		mode = 0o700
	}
	f, err := to.OpenFile(name, os.O_WRONLY|os.O_CREATE|os.O_EXCL, mode)
	if err != nil {
		return err
	}
	_, err = io.Copy(f, in)
	return errors.Join(err, f.Close())
}

// folderOnly says whether name and all above it are folders and no links. With build it makes them so.
func folderOnly(in *os.Root, name string, build bool) (bool, error) {
	if name == "." {
		return true, nil
	}
	for i := range len(name) + 1 {
		if i < len(name) && name[i] != '/' {
			continue
		}
		about, err := in.Lstat(name[:i])
		if err == nil && about.IsDir() {
			continue
		}
		if err != nil && !errors.Is(err, fs.ErrNotExist) {
			return false, err
		}
		if !build {
			return false, nil
		}
		if err == nil {
			if err := in.Remove(name[:i]); err != nil {
				return false, err
			}
		}
		if err := in.Mkdir(name[:i], 0o700); err != nil {
			return false, err
		}
	}
	return true, nil
}
