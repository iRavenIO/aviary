// Package archive turns the archives of the run API into files for the machine, and files of the machine into such
// archives. An archive is a tar in gzip, and a tar alone can be read too. The one that comes in is from a caller and
// hostile; so is everything that comes out of the machine.
package archive

import (
	"archive/tar"
	"compress/gzip"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"

	"github.com/iRavenIO/aviary/go/link"
)

var (
	// ErrArchive says that the archive holds what is not taken, or cannot be read. Its text names no path, since a
	// path is the caller's.
	ErrArchive = errors.New("the archive is refused")
	// ErrTooLarge says that there is more than the limit.
	ErrTooLarge = errors.New("the files are larger than the limit")
)

// Why an archive is refused. Each of them is an ErrArchive too.
var (
	ErrPath      = refused("a name that is absolute, leads out, is too long or too deep")
	ErrLink      = refused("a link that can lead out")
	ErrHardLink  = refused("a hard link")
	ErrKind      = refused("something that is no file, folder or link")
	ErrTwice     = refused("a path that comes twice, or one below a file or a link")
	ErrCase      = refused("two paths that differ in case only")
	ErrUnread    = refused("it cannot be read as a tar in gzip")
	ErrUnreadTar = refused("it cannot be read as a tar")
)

func refused(why string) error { return fmt.Errorf("%w: %s", ErrArchive, why) }

// Spool holds the bytes of files one after another in one file of its own. The file loses its name as soon as it is
// open, so it is gone on every way out, also when this process is killed.
type Spool struct {
	f    *os.File
	size int64
	most int64
	at   map[string]section
}

type section struct{ from, size int64 }

// NewSpool makes an empty spool in dir for at most this many bytes.
func NewSpool(dir string, most int64) (*Spool, error) {
	f, err := os.CreateTemp(dir, "spool-")
	if err != nil {
		return nil, err
	}
	if err := os.Remove(f.Name()); err != nil {
		_ = f.Close()
		return nil, err
	}
	return &Spool{f: f, most: most, at: map[string]section{}}, nil
}

// Close gives the space back.
func (s *Spool) Close() error { return s.f.Close() }

// Left is how many bytes still fit.
func (s *Spool) Left() int64 { return s.most - s.size }

// Add keeps what r gives, up to its end, under a name.
func (s *Spool) Add(name string, r io.Reader) (int64, error) {
	from := s.size
	n, err := io.Copy(s.f, io.LimitReader(r, s.Left()+1))
	s.size += n
	if err != nil {
		return n, err
	}
	if s.size > s.most {
		return n, ErrTooLarge
	}
	s.at[name] = section{from, n}
	return n, nil
}

// Open gives what was kept under a name.
func (s *Spool) Open(name string) (*io.SectionReader, error) {
	at, there := s.at[name]
	if !there {
		return nil, os.ErrNotExist
	}
	return io.NewSectionReader(s.f, at.from, at.size), nil
}

// Most is what an archive may hold.
type Most struct {
	Bytes   int64 // of all files, unpacked
	Entries int   // of any kind
	Names   int64 // the bytes of all names and targets
	// Cases lets two names differ in case only. It is for an archive that never comes to a Mac.
	Cases bool
}

// DefaultMost are the limits of the link, which takes no more.
func DefaultMost() Most {
	return Most{Bytes: link.MaxFileBytes, Entries: link.MaxFileEntries - 1, Names: link.MaxFileNames}
}

// Unpack reads a tar in gzip into the spool and gives its list. The list holds regular files, folders, and links that
// stay inside; an archive with anything else is refused as a whole. The list keeps the limits of package link: a path
// of 4096 bytes, 255 in a part, 128 parts. Every limit is counted while it unpacks, also for what the headers take.
func Unpack(ctx context.Context, r io.Reader, to *Spool, most Most) (*link.Tree, error) {
	zipped, err := gzip.NewReader(during{ctx, r})
	if err != nil {
		return nil, unread(ctx, err, ErrUnread)
	}
	return take(ctx, zipped, to, most, 0, ErrUnread)
}

// UnpackTar is Unpack for a tar without gzip. It has no check sum, so it must have the mark at its end, or nobody could
// see that it was cut between two entries.
func UnpackTar(ctx context.Context, r io.Reader, to *Spool, most Most) (*link.Tree, error) {
	return take(ctx, during{ctx, r}, to, most, 1024, ErrUnreadTar)
}

// take answers with broken when r cannot be read, or has fewer than mark bytes behind its last entry.
func take(ctx context.Context, r io.Reader, to *Spool, most Most, mark int64, broken error) (*link.Tree, error) {
	// Each entry has a header of 512 bytes, fills its last block, and can have a second header for a long name.
	plain := &atMost{r: r, left: most.Bytes + int64(most.Entries+20)*2048 + 2*most.Names}
	in := tar.NewReader(plain)
	var folders, others []link.Entry
	var names int64
	for n := 0; ; n++ {
		before := plain.left
		h, err := in.Next()
		if errors.Is(err, io.EOF) {
			if before-plain.left < mark {
				return nil, broken
			}
			break
		}
		if err != nil {
			return nil, unread(ctx, err, broken)
		}
		names += int64(len(h.Name) + len(h.Linkname))
		if n >= most.Entries || names > most.Names {
			return nil, ErrTooLarge
		}
		if h.Typeflag == tar.TypeXGlobalHeader {
			continue // of git archive: a comment
		}
		path := strings.TrimSuffix(strings.TrimPrefix(h.Name, "./"), "/")
		if h.Typeflag == tar.TypeDir && (path == "" || path == ".") {
			continue // the folder itself
		}
		if !link.ValidPath(path) {
			return nil, ErrPath
		}
		e := link.Entry{Path: path}
		switch h.Typeflag {
		case tar.TypeReg:
			if h.Size > to.Left() {
				return nil, ErrTooLarge
			}
			e.Kind, e.Executable = link.FileEntry, h.Mode&0o100 != 0
			if e.Size, err = to.Add(path, in); err != nil {
				return nil, unread(ctx, err, broken)
			}
		case tar.TypeSymlink:
			e.Kind, e.Target = link.LinkEntry, h.Linkname
			if !link.ValidTarget(path, h.Linkname) {
				return nil, ErrLink
			}
		case tar.TypeDir:
			e.Kind = link.FolderEntry
			folders = append(folders, e)
			continue
		case tar.TypeLink:
			return nil, ErrHardLink
		default:
			return nil, ErrKind
		}
		others = append(others, e)
	}
	// Up to the end, so that the check sum of the whole archive was compared.
	if _, err := io.Copy(io.Discard, plain); err != nil {
		return nil, unread(ctx, err, broken)
	}
	return list(folders, others, most.Bytes, most.Cases)
}

func list(folders, others []link.Entry, bytes int64, cases bool) (*link.Tree, error) {
	t := link.NewTree(bytes)
	names := link.CaseNames{}
	seen := map[string]bool{}
	add := func(e link.Entry) error {
		if err := t.Add(e); errors.Is(err, link.ErrTooLarge) {
			return ErrTooLarge
		} else if err != nil {
			return ErrTwice
		}
		if !cases && names.Clash(e.Path) {
			return ErrCase
		}
		return nil
	}
	// A folder can come after what is in it, and more than once. Neither does harm.
	for _, e := range folders {
		if seen[e.Path] {
			continue
		}
		// So can one that a deeper folder has named.
		for i := range len(e.Path) + 1 {
			if parent := e.Path[:i]; (i == len(e.Path) || e.Path[i] == '/') && !seen[parent] {
				seen[parent] = true
				if err := add(link.Entry{Path: parent, Kind: link.FolderEntry}); err != nil {
					return nil, err
				}
			}
		}
	}
	for _, e := range others {
		if err := add(e); err != nil {
			return nil, err
		}
	}
	return t, nil
}

// unread says why reading ended: the caller gave up, a limit, or the archive itself, which is broken.
func unread(ctx context.Context, err, broken error) error {
	var disk *os.PathError
	switch {
	case ctx.Err() != nil:
		return ctx.Err()
	case errors.Is(err, ErrTooLarge), errors.Is(err, ErrArchive), errors.As(err, &disk):
		return err
	}
	return broken
}

type during struct {
	ctx context.Context
	r   io.Reader
}

func (d during) Read(p []byte) (int, error) {
	if err := d.ctx.Err(); err != nil {
		return 0, err
	}
	return d.r.Read(p)
}

type atMost struct {
	r    io.Reader
	left int64
}

func (a *atMost) Read(p []byte) (int, error) {
	if a.left <= 0 {
		return 0, ErrTooLarge
	}
	n, err := a.r.Read(p[:min(int64(len(p)), a.left)])
	a.left -= int64(n)
	return n, err
}

// Writer writes an archive. Nothing in it depends on the time or on this machine.
type Writer struct {
	zip *gzip.Writer
	tar *tar.Writer
}

// NewWriter begins an archive on w.
func NewWriter(w io.Writer) *Writer {
	z := gzip.NewWriter(w)
	return &Writer{zip: z, tar: tar.NewWriter(z)}
}

// Entry writes one entry under a path of its own. content is for a file and gives e.Size bytes.
func (w *Writer) Entry(path string, e link.Entry, content io.Reader) error {
	h := &tar.Header{Name: path, Mode: 0o644, Format: tar.FormatPAX}
	switch e.Kind {
	case link.FileEntry:
		h.Typeflag, h.Size = tar.TypeReg, e.Size
		if e.Executable {
			h.Mode = 0o755
		}
	case link.FolderEntry:
		h.Typeflag, h.Name, h.Mode = tar.TypeDir, path+"/", 0o755
	case link.LinkEntry:
		h.Typeflag, h.Linkname, h.Mode = tar.TypeSymlink, e.Target, 0o777
	default:
		return errors.New("archive: an entry of no kind")
	}
	if err := w.tar.WriteHeader(h); err != nil {
		return err
	}
	if e.Kind != link.FileEntry {
		return nil
	}
	_, err := io.CopyN(w.tar, content, e.Size)
	return err
}

// Close ends the archive.
func (w *Writer) Close() error { return errors.Join(w.tar.Close(), w.zip.Close()) }
