// Package files asks the guest of a run for what has to do with files: files in, files out, a Git clone, the
// base, and the result. Section 9 of the link's specification has the messages.
//
// The guest is not trusted, since the program may have taken it over. What comes back is checked: the list by
// package link, and here that it is an answer to what was asked. An error that is link.ErrChannel says that the
// guest broke a rule; the link has then been ended. A *link.FailedError is a refusal, and its text comes from the
// guest: show it to a person as the guest's word and decide nothing by it.
package files

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"strings"

	"github.com/iRavenIO/aviary/go/link"
)

const (
	// Above these a guest sends no list of the files that an exclude pattern names.
	mostNamed      = 10_000
	mostNamedBytes = 1 << 20
	// A name that is not plain text comes quoted: four times as long, and two more.
	mostQuotedBytes = 4*mostNamedBytes + 2*mostNamed
)

// Open gives the content of a file of the list.
type Open func(link.Entry) (io.ReadCloser, error)

// Take is where files go. Begin gets the whole list first and may refuse it. File gets each file in the order of
// the list. Nothing of it counts until the call returned nil.
type Take struct {
	Begin func(*link.Tree) error
	File  func(link.Entry, io.Reader) error
}

func broke(format string, a ...any) error {
	return fmt.Errorf("%w: %s", link.ErrChannel, fmt.Sprintf(format, a...))
}

// request sends m on a stream of its own and lets answer read what comes back. id is new for each request.
func request(ctx context.Context, l *link.Link, id string, m link.Message, answer func(*link.Stream, *bufio.Reader) error) error {
	s, err := l.OpenChannel(ctx, link.FilesChannel, id)
	if err != nil {
		return err
	}
	defer func() { _ = s.Close() }()
	stop := context.AfterFunc(ctx, func() { s.Reset(0) })
	defer stop()
	if err = link.WriteMessage(s, m); err == nil {
		r := bufio.NewReaderSize(s, 64<<10)
		if err = answer(s, r); err == nil {
			if _, more := r.ReadByte(); more == nil {
				err = broke("bytes after the answer")
			} else if !errors.Is(more, io.EOF) {
				err = more
			}
		}
	}
	switch {
	case errors.Is(err, link.ErrChannel):
		_ = l.Refuse()
	case err != nil:
		s.Reset(0) // the guest stops what it does
		if ctx.Err() != nil {
			return ctx.Err()
		}
	}
	return err
}

// done reads the answer that is only a Done.
func done(r io.Reader) error {
	m, err := next(r)
	if err != nil {
		return err
	}
	if _, is := m.(link.Done); !is {
		return broke("%T in place of done", m)
	}
	return nil
}

func next(r io.Reader) (link.Message, error) {
	m, err := link.ReadMessage(r, link.FilesChannel, link.GuestSide)
	if errors.Is(err, io.EOF) {
		return nil, io.ErrUnexpectedEOF
	}
	if f, is := m.(link.Failed); is && err == nil {
		return nil, &link.FailedError{Failed: f}
	}
	return m, err
}

// Put sends the files of t into the folder path of the machine.
func Put(ctx context.Context, l *link.Link, id, path string, t *link.Tree, open Open) error {
	return request(ctx, l, id, link.Put{Path: path}, func(s *link.Stream, r *bufio.Reader) error {
		sent := make(chan error, 1)
		go func() {
			err := link.SendFiles(s, t, open)
			if err != nil {
				s.Reset(0) // what came so far must not count, and the answer is not waited for
			} else {
				_ = s.CloseWrite()
			}
			sent <- err
		}()
		err := done(r)
		if err != nil {
			s.Reset(0) // an early refusal ends the sending
			var said *link.FailedError
			if own := <-sent; own != nil && !errors.As(err, &said) && !errors.Is(err, link.ErrChannel) {
				return own // the reason why there is no answer
			}
			return err
		}
		return <-sent
	})
}

// Get fetches a file or a folder. The list can hold two paths that differ in case only: on most Macs they are one.
func Get(ctx context.Context, l *link.Link, id string, m link.Get, to Take) error {
	return request(ctx, l, id, m, func(_ *link.Stream, r *bufio.Reader) error {
		return read(r, m.MaxBytes, to, func(e link.Entry) error {
			if e.Kind == link.DeletedEntry {
				return broke("a deleted path in a get")
			}
			return noGit(e, m.WithoutGit)
		})
	})
}

// Base lets the guest keep a copy of the folder path, before the first program.
func Base(ctx context.Context, l *link.Link, id, path string) error {
	return request(ctx, l, id, link.Base{Path: path}, func(_ *link.Stream, r *bufio.Reader) error { return done(r) })
}

// Changes fetches the files that differ from the base, and the names of those that are gone.
func Changes(ctx context.Context, l *link.Link, id string, maxBytes int64, to Take) error {
	m := link.Result{Form: link.ChangesForm, MaxBytes: maxBytes}
	names := link.CaseNames{}
	return request(ctx, l, id, m, func(_ *link.Stream, r *bufio.Reader) error {
		return read(r, maxBytes, to, func(e link.Entry) error {
			if link.GitRefuses(e.Path, e.Kind == link.LinkEntry) {
				return broke("a path that git refuses")
			}
			if names.Clash(e.Path) {
				return broke("two paths that differ in case only")
			}
			return noGit(e, true)
		})
	})
}

// Patch fetches the difference from the base as one patch and writes it to w. What w got counts only when the
// call returned nil.
func Patch(ctx context.Context, l *link.Link, id string, maxBytes int64, w io.Writer) error {
	m := link.Result{Form: link.PatchForm, MaxBytes: maxBytes}
	return request(ctx, l, id, m, func(_ *link.Stream, r *bufio.Reader) error {
		return read(r, maxBytes, Take{
			Begin: func(t *link.Tree) error {
				if len(t.Entries) != 1 || t.Entries[0].Path != link.PatchName || t.Entries[0].Kind != link.FileEntry {
					return broke("a patch that is not one file")
				}
				return nil
			},
			File: func(_ link.Entry, r io.Reader) error { _, err := io.Copy(w, r); return err },
		}, nil)
	})
}

func read(r io.Reader, maxBytes int64, to Take, check func(link.Entry) error) error {
	err := link.ReadFiles(r, link.GuestSide, maxBytes, func(t *link.Tree) error {
		if check != nil {
			for _, e := range t.Entries {
				if err := check(e); err != nil {
					return err
				}
			}
		}
		return to.Begin(t)
	}, to.File)
	if errors.Is(err, io.EOF) {
		return io.ErrUnexpectedEOF
	}
	return err
}

// noGit refuses what the guest had to leave out: a .git folder that comes from the machine could start programs
// where the files are put.
func noGit(e link.Entry, without bool) error {
	if !without {
		return nil
	}
	for _, path := range []string{e.Path, e.Target} {
		for part := range strings.SplitSeq(path, "/") {
			if strings.EqualFold(part, ".git") {
				return broke("a path or a link into .git")
			}
		}
	}
	return nil
}

// Clone lets the guest clone a repository into an empty folder, before the first program. The notes name the files
// that match a pattern of files which often hold secrets.
func Clone(ctx context.Context, l *link.Link, id string, m link.Clone) (got link.Cloned, named []link.Note, err error) {
	err = request(ctx, l, id, m, func(_ *link.Stream, r *bufio.Reader) error {
		size := 0
		for {
			answer, err := next(r)
			if err != nil {
				return err
			}
			switch a := answer.(type) {
			case link.Entries:
				if len(a.Entries) != 0 || len(a.Notes) == 0 {
					return broke("a list that a clone does not have")
				}
				named = append(named, a.Notes...)
				for _, n := range a.Notes {
					size += len(n.Path)
				}
				if len(named) > mostNamed || size > mostQuotedBytes {
					return broke("too many names")
				}
			case link.Cloned:
				if m.Commit != "" && a.Commit != m.Commit {
					return broke("another commit than the one asked for")
				}
				if a.NoList && len(named) != 0 || !a.NoList && a.Excluded != len(named) {
					return broke("a wrong number of names")
				}
				got = a
				return nil
			default:
				return broke("%T in a clone", answer)
			}
		}
	})
	if err != nil {
		return link.Cloned{}, nil, err
	}
	return got, named, nil
}
