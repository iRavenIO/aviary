//go:build unix

package podfiles

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strconv"

	"github.com/iRavenIO/aviary/go/files/patch"
	"github.com/iRavenIO/aviary/go/link"
)

// Base is what the program's tree held before the program started. It is files with numbers as names in a
// folder of the guest program, so no name of the program is ever a path here.
type Base struct {
	Path string // of the program's folder
	// SHA256 says that the repository in it names files with SHA-256, and the patch then does too.
	SHA256 bool
	dir    string
	was    map[string]kept
	list   []link.Entry
	note   map[string]struct{} // what was left out
}

type kept struct {
	entry  link.Entry
	number string // of the file with its content
}

// NewBase takes the files that a Get WithoutGit of path gives, from in. dir is a folder that the program cannot
// enter.
func NewBase(path, dir string, in io.Reader) (*Base, error) {
	own, err := os.MkdirTemp(dir, "base-")
	if err != nil {
		return nil, err
	}
	b := &Base{Path: path, dir: own, was: map[string]kept{}, note: map[string]struct{}{}}
	err = link.ReadFiles(in, link.GuestSide, 0, func(t *link.Tree) error {
		b.list = t.Entries
		for i, e := range t.Entries {
			b.was[e.Path] = kept{e, strconv.Itoa(i)}
		}
		for _, n := range t.Notes {
			b.note[n.Path] = struct{}{}
		}
		return nil
	}, func(e link.Entry, r io.Reader) error {
		return writeNew(filepath.Join(own, b.was[e.Path].number), r)
	})
	if err != nil {
		b.Remove()
		return nil, err
	}
	return b, nil
}

// Remove deletes the copy.
func (b *Base) Remove() { _ = os.RemoveAll(b.dir) }

func writeNew(path string, r io.Reader) error {
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	_, err = io.Copy(f, r)
	return errors.Join(err, f.Close())
}

// Result answers m on out with what differs between b and the files that a Get WithoutGit gives now, from in. It
// gives up when ctx ends.
func (b *Base) Result(ctx context.Context, m link.Result, in io.Reader, out io.Writer) error {
	most := m.MaxBytes
	if most == 0 {
		most = link.MaxFileBytes
	}
	work, err := os.MkdirTemp(b.dir, "result-")
	if err != nil {
		return err
	}
	defer func() { _ = os.RemoveAll(work) }()

	changes, notes, err := b.compare(in, work, most)
	if err != nil {
		return err
	}
	changes, notes = nameable(changes, notes, m.Form)
	answer := link.NewTree(most)
	content := map[string]string{}
	if m.Form == link.PatchForm {
		file := filepath.Join(work, "patch")
		size, err := patch.Write(ctx, file, changes, most, patch.Hash(b.SHA256))
		if err != nil {
			return err
		}
		if err := answer.Add(link.Entry{Path: link.PatchName, Kind: link.FileEntry, Size: size}); err != nil {
			return err
		}
		content[link.PatchName] = file
	} else {
		for _, c := range changes {
			if err := ctx.Err(); err != nil {
				return err
			}
			e := c.Now
			if e.Kind == "" {
				e = link.Entry{Path: c.Was.Path, Kind: link.DeletedEntry}
			}
			if err := answer.Add(e); err != nil {
				return err
			}
			content[e.Path] = c.NowFile
		}
	}
	for _, n := range notes {
		if err := answer.Note(n.Path, n.Reason); err != nil {
			return err
		}
	}
	return link.SendFiles(out, answer, func(e link.Entry) (io.ReadCloser, error) { return os.Open(content[e.Path]) })
}

// nameable leaves out what the other side could not take, and names it in the notes: paths that git refuses, and
// in the changes a path that differs from another in case only, since on most Macs both are one file.
func nameable(changes []patch.Change, notes []link.Note, form string) ([]patch.Change, []link.Note) {
	kept := changes[:0]
	names := link.CaseNames{}
	for _, c := range changes {
		path := c.Path()
		switch {
		case link.GitRefuses(path, c.Was.Kind == link.LinkEntry || c.Now.Kind == link.LinkEntry):
			notes = append(notes, link.NewNote(path, "git refuses this name"))
		case form == link.ChangesForm && names.Clash(path):
			notes = append(notes, link.NewNote(path, "another path differs from it in case only"))
		default:
			kept = append(kept, c)
		}
	}
	return kept, notes
}

func (b *Base) compare(in io.Reader, work string, most int64) (all []patch.Change, notes []link.Note, err error) {
	left := most
	now := map[string]int{} // the place in all, or -1 for a path that is as it was
	err = link.ReadFiles(in, link.GuestSide, 0, func(t *link.Tree) error {
		notes = t.Notes
		unknown := map[string]struct{}{}
		for _, n := range notes {
			unknown[n.Path] = struct{}{}
		}
		for _, e := range t.Entries {
			was := b.was[e.Path]
			now[e.Path] = -1
			// The content of a file is not known yet, so a file is always in at first.
			if e.Kind == link.FileEntry || was.entry != e {
				now[e.Path] = len(all)
				c := patch.Change{Was: was.entry, Now: e}
				if was.entry.Kind == link.FileEntry {
					c.WasFile = filepath.Join(b.dir, was.number)
				}
				all = append(all, c)
			}
		}
		for _, e := range b.list {
			if _, there := now[e.Path]; there || underNote(e.Path, unknown) {
				continue
			}
			c := patch.Change{Was: e}
			if e.Kind == link.FileEntry {
				c.WasFile = filepath.Join(b.dir, b.was[e.Path].number)
			}
			all = append(all, c)
		}
		return nil
	}, func(e link.Entry, r io.Reader) error {
		c := &all[now[e.Path]]
		if c.WasFile != "" && c.Was.Size == e.Size {
			same, rest, err := sameStart(c.WasFile, r)
			if err != nil {
				return err
			}
			if same {
				c.NowFile = c.WasFile
				return nil
			}
			defer func() { _ = rest.Close() }()
			r = rest
		}
		if left -= e.Size; left < 0 {
			return link.ErrTooLarge
		}
		c.NowFile = filepath.Join(work, strconv.Itoa(now[e.Path]))
		return writeNew(c.NowFile, r)
	})
	if err != nil {
		return nil, nil, err
	}
	kept := all[:0]
	for _, c := range all {
		if c.Now.Kind == link.FileEntry && c.Was == c.Now && c.NowFile == c.WasFile {
			continue
		}
		kept = append(kept, c)
	}
	return kept, notes, nil
}

// underNote says whether a path, or a folder above it, was left out this time. It is not known to be deleted.
func underNote(path string, notes map[string]struct{}) bool {
	if len(notes) == 0 {
		return false
	}
	for i := 0; i <= len(path); i++ {
		if i == len(path) || path[i] == '/' {
			if _, there := notes[link.NewNote(path[:i], "").Path]; there {
				return true
			}
		}
	}
	return false
}

// sameStart compares a file with r. When they differ, rest gives all of r from its start.
func sameStart(path string, r io.Reader) (same bool, rest io.ReadCloser, err error) {
	f, err := os.Open(path)
	if err != nil {
		return false, nil, err
	}
	defer func() { _ = f.Close() }()
	old := bufio.NewReaderSize(f, 128<<10)
	a, b := make([]byte, 64<<10), make([]byte, 64<<10)
	for equal := int64(0); ; {
		n, err := io.ReadFull(r, a)
		if err != nil && !errors.Is(err, io.EOF) && !errors.Is(err, io.ErrUnexpectedEOF) {
			return false, nil, err
		}
		k, _ := io.ReadFull(old, b[:n])
		if k != n || !bytes.Equal(a[:n], b[:n]) {
			start, err := os.Open(path)
			if err != nil {
				return false, nil, err
			}
			return false, struct {
				io.Reader
				io.Closer
			}{io.MultiReader(io.LimitReader(start, equal), bytes.NewReader(a[:n]), r), start}, nil
		}
		equal += int64(n)
		if err != nil {
			return true, nil, nil // both have the same size, which the caller compared
		}
	}
}
