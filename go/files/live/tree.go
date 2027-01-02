package live

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"path"
	"runtime"
	"slices"
	"strings"
	"syscall"
	"time"

	"github.com/iRavenIO/aviary/go/files/exclude"
)

const (
	// mostEntries are the files and folders of one tree.
	mostEntries = 500_000
	// MostFile is the largest file that goes over.
	MostFile = 4 << 30
	// quiet is how long ago the last write to a file must be, so that none goes over that is just written. One that is
	// written all the time goes over after mostBusy.
	quiet    = 700 * time.Millisecond
	mostBusy = 4 * time.Second
)

// Tree is the folder of one side. One goroutine uses it at a time.
type Tree struct {
	root *os.Root
	list exclude.List
	arch string
	seen map[string]seen
	gits map[string]gitSeen
	now  func() time.Time
}

// stamp is what changes when a file is written.
type stamp struct {
	dev, ino             uint64
	size, written, other int64
	mode                 fs.FileMode
}

type seen struct {
	stamp stamp
	entry Entry
	// again: the file was written at the time of the look, and a later write may leave no trace in its stamp.
	again bool
	// busy is since when it is written all the time.
	busy  time.Time
	token bool
}

// Look is what a Tree holds at one time.
type Look struct {
	Entries map[string]Entry
	// Members are the files of each folder `.git`.
	Members map[string][]Member
	// unclear are things of which nothing is known now: they are written, or cannot be read.
	unclear map[string]string
	closed  []string
}

// Unclear says why nothing is known about the thing at p now, or "".
func (l *Look) Unclear(p string) string {
	if why := l.unclear[p]; why != "" {
		return why
	}
	for _, c := range l.closed {
		if p == c || strings.HasPrefix(p, c+"/") || c == "." {
			return "it cannot be read"
		}
	}
	return ""
}

// NewTree opens the folder at dir. The files on list stay where they are.
func NewTree(dir string, list exclude.List) (*Tree, error) {
	root, err := os.OpenRoot(dir)
	if err != nil {
		return nil, err
	}
	return &Tree{root: root, list: list, arch: runtime.GOARCH, seen: map[string]seen{}, gits: map[string]gitSeen{}, now: time.Now}, nil
}

// Close gives the folder back.
func (t *Tree) Close() error { return t.root.Close() }

// Look reads the names, the sizes and the times of all files, and the content of those that changed.
func (t *Tree) Look(ctx context.Context) (*Look, error) {
	l := &Look{Entries: make(map[string]Entry, len(t.seen)), Members: map[string][]Member{}, unclear: map[string]string{}}
	next := make(map[string]seen, len(t.seen))
	if err := t.look(ctx, t.root, "", l, next); err != nil {
		return nil, err
	}
	maps.DeleteFunc(t.gits, func(p string, _ gitSeen) bool { return l.Entries[p].Kind != Git && l.unclear[p] == "" })
	t.seen = next
	return l, nil
}

func (t *Tree) look(ctx context.Context, folder *os.Root, at string, l *Look, next map[string]seen) error {
	names, err := namesIn(folder)
	if err != nil {
		if at == "" {
			return fmt.Errorf("live: %w", err)
		}
		l.closed = append(l.closed, at)
		return nil
	}
	for _, name := range names {
		if err := ctx.Err(); err != nil {
			return err
		}
		p := path.Join(at, name)
		if strings.HasPrefix(name, hidden) || isGit(name) && name != git || t.list.Name(p) != "" {
			continue
		}
		info, err := folder.Lstat(name)
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil || checkPath(p) != nil {
			l.closed = append(l.closed, p)
			continue
		}
		if len(l.Entries) >= mostEntries {
			return refuse(NotAllowed, "the folder has more than %d files", mostEntries)
		}
		switch info.Mode().Type() {
		case fs.ModeDir:
			sub, err := enter(folder, name)
			if err != nil {
				l.closed = append(l.closed, p)
				continue
			}
			if name == git {
				err = t.lookGit(ctx, sub, p, l)
			} else {
				l.Entries[p] = Entry{Path: p, Kind: Folder}
				err = t.look(ctx, sub, p, l, next)
			}
			_ = sub.Close()
			if err != nil {
				return err
			}
		case fs.ModeSymlink:
			target, err := folder.Readlink(name)
			if name == git {
				continue // the data of Git of this folder is at another place, and stays there
			}
			if err != nil || len(target) > mostLink {
				l.closed = append(l.closed, p)
				continue
			}
			l.Entries[p] = Entry{Path: p, Kind: Link, Target: target}
		case 0:
			if name == git {
				continue
			}
			s, why := t.file(folder, name, p, info)
			next[p] = s
			if why != "" {
				l.unclear[p] = why
				continue
			}
			l.Entries[p] = s.entry
		default: // a socket, a pipe or a device stays where it is
		}
	}
	return nil
}

// file gives what is known of a file, or why nothing is.
func (t *Tree) file(folder *os.Root, name, p string, info fs.FileInfo) (seen, string) {
	old, known := t.seen[p]
	s := seen{stamp: stampOf(info)}
	if known && !old.again && old.busy.IsZero() && old.stamp == s.stamp {
		if old.token {
			return old, "it holds a token"
		}
		return old, ""
	}
	now := t.now()
	if age := now.Sub(info.ModTime()); age < quiet && age > -quiet {
		if s.busy = old.busy; s.busy.IsZero() {
			s.busy = now
		}
		if now.Sub(s.busy) < mostBusy {
			return s, "it is written just now"
		}
	}
	if info.Size() > MostFile {
		return s, "it is too large"
	}
	sum, size, err := sumOf(folder, name)
	after, lost := folder.Lstat(name)
	if err != nil || lost != nil || stampOf(after) != s.stamp || size != info.Size() {
		if s.busy.IsZero() {
			s.busy = now
		}
		if err != nil && !errors.Is(err, fs.ErrNotExist) {
			return s, "it cannot be read"
		}
		return s, "it is written just now"
	}
	s.again = now.Sub(info.ModTime()) < 2*time.Second
	if !s.again {
		s.busy = time.Time{}
	}
	s.entry = Entry{Path: p, Kind: File, Mode: uint32(info.Mode().Perm()), Size: size, Sum: sum}
	if exclude.MayHoldToken(p) && t.list.Reason(p, func() (io.ReadCloser, error) { return openFile(folder, name) }) != "" {
		s.token = true
		return s, "it holds a token"
	}
	return s, ""
}

func stampOf(info fs.FileInfo) stamp {
	s := stamp{size: info.Size(), written: info.ModTime().UnixNano(), mode: info.Mode()}
	if sys, is := info.Sys().(*syscall.Stat_t); is {
		s.dev, s.ino, s.other = uint64(sys.Dev), sys.Ino, changeTime(sys) //nolint:unconvert // it is signed on a Mac
	}
	return s
}

func namesIn(folder *os.Root) ([]string, error) {
	f, err := folder.Open(".")
	if err != nil {
		return nil, err
	}
	defer func() { _ = f.Close() }()
	names, err := f.Readdirnames(-1)
	slices.Sort(names)
	return names, err
}

// enter opens the folder name in folder, and never another one that a link leads to.
func enter(folder *os.Root, name string) (*os.Root, error) {
	info, err := folder.Lstat(name)
	if err != nil {
		return nil, err
	}
	if !info.IsDir() {
		return nil, refuse(Changed, "%s is no folder", name)
	}
	sub, err := folder.OpenRoot(name)
	if err != nil {
		return nil, err
	}
	now, err := sub.Stat(".")
	if err != nil || !os.SameFile(info, now) {
		_ = sub.Close()
		return nil, refuse(Changed, "%s is another folder now", name)
	}
	return sub, nil
}

// openFile opens a plain file and follows no link.
func openFile(folder *os.Root, name string) (*os.File, error) {
	info, err := folder.Lstat(name)
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() {
		return nil, refuse(Changed, "%s is no file", name)
	}
	f, err := folder.OpenFile(name, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	now, err := f.Stat()
	if err != nil || !os.SameFile(info, now) {
		_ = f.Close()
		return nil, refuse(Changed, "%s is another file now", name)
	}
	return f, nil
}

func sumOf(folder *os.Root, name string) (string, int64, error) {
	f, err := openFile(folder, name)
	if err != nil {
		return "", 0, err
	}
	defer func() { _ = f.Close() }()
	h := sha256.New()
	n, err := io.Copy(h, f)
	return hex.EncodeToString(h.Sum(nil)), n, err
}

// parent opens the folder that p is in. With add it makes the folders that are missing.
func (t *Tree) parent(p string, add bool) (*os.Root, string, error) {
	if err := checkPath(p); err != nil {
		return nil, "", err
	}
	folder, err := t.root.OpenRoot(".")
	if err != nil {
		return nil, "", err
	}
	parts := strings.Split(p, "/")
	for _, name := range parts[:len(parts)-1] {
		if add {
			if err := folder.Mkdir(name, 0o755); err != nil && !errors.Is(err, fs.ErrExist) {
				_ = folder.Close()
				return nil, "", err
			}
		}
		sub, err := enter(folder, name)
		_ = folder.Close()
		if errors.Is(err, fs.ErrNotExist) {
			return nil, "", refuse(Changed, "the folder of %s is gone", p)
		}
		if err != nil {
			return nil, "", err
		}
		folder = sub
	}
	return folder, parts[len(parts)-1], nil
}

// at reads the thing name in folder as an entry at p. nil: nothing is there.
func (t *Tree) at(folder *os.Root, name, p string) (*Entry, error) {
	info, err := folder.Lstat(name)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	e := Entry{Path: p}
	switch info.Mode().Type() {
	case 0:
		e.Kind, e.Mode = File, uint32(info.Mode().Perm())
		e.Sum, e.Size, err = sumOf(folder, name)
	case fs.ModeSymlink:
		e.Kind = Link
		e.Target, err = folder.Readlink(name)
	case fs.ModeDir:
		if path.Base(p) != git {
			e.Kind = Folder
			break
		}
		sub, err := enter(folder, name)
		if err != nil {
			return nil, err
		}
		defer func() { _ = sub.Close() }()
		g, _, err := t.readGit(context.Background(), sub, &gitSeen{})
		if err != nil {
			return nil, err
		}
		e = gitEntry(p, g.list(), g.means)
	default:
		return nil, refuse(Changed, "%s is no file", p)
	}
	return &e, err
}

// Open gives the content of the file e. An error at its end says that it is another one by now.
func (t *Tree) Open(e Entry) (io.ReadCloser, error) {
	folder, name, err := t.parent(e.Path, false)
	if err != nil {
		return nil, err
	}
	defer func() { _ = folder.Close() }()
	f, err := openFile(folder, name)
	if err != nil {
		return nil, err
	}
	return &checked{f: f, left: e.Size, sum: e.Sum}, nil
}

// Put makes the thing e. was is what the other side expects in its place. content is that of a file.
func (t *Tree) Put(e Entry, was *Entry, content io.Reader) error {
	if err := e.check(); err != nil {
		return err
	}
	if e.Kind == Git {
		return refuse(NotAllowed, "a folder of Git comes in another way")
	}
	folder, name, err := t.parent(e.Path, true)
	if err != nil {
		return err
	}
	defer func() { _ = folder.Close() }()
	made := hidden + rand.Text()
	defer func() { _ = folder.Remove(made) }() // after a good step it is the old thing, or nothing
	switch e.Kind {
	case Folder:
		if was == nil {
			err = folder.Mkdir(name, 0o755)
			if errors.Is(err, fs.ErrExist) {
				if info, lost := folder.Lstat(name); lost == nil && info.IsDir() && !t.clash(e.Path) {
					return nil
				}
				return refuse(Changed, "%s is there already", e.Path)
			}
			return err
		}
		err = folder.Mkdir(made, 0o755)
	case Link:
		err = folder.Symlink(e.Target, made)
	case File:
		err = write(folder, made, e, content)
	}
	if err != nil {
		return err
	}
	return t.place(folder, made, name, e, was, nil)
}

func write(folder *os.Root, made string, e Entry, content io.Reader) error {
	f, err := folder.OpenFile(made, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	h := sha256.New()
	n, err := io.Copy(io.MultiWriter(f, h), io.LimitReader(content, e.Size+1))
	if err == nil {
		err = f.Chmod(fs.FileMode(e.Mode))
	}
	if shut := f.Close(); err == nil {
		err = shut
	}
	if err == nil && (n != e.Size || hex.EncodeToString(h.Sum(nil)) != e.Sum) {
		err = refuse(Changed, "what came for %s is not what was named", e.Path)
	}
	return err
}

// place puts made in the place of name in one step, when was is there. After it made is the old thing. also is asked about an
// old folder `.git`, for what was is not about.
func (t *Tree) place(folder *os.Root, made, name string, e Entry, was *Entry, also func(old *os.Root) bool) error {
	dir, err := folder.Open(".")
	if err != nil {
		return err
	}
	defer func() { _ = dir.Close() }()
	changed := refuse(Changed, "%s is another one by now", e.Path)
	if was == nil {
		err := renameIn(dir, t.arch, made, name, flagOnlyNew)
		if noSuchCall(err) { // a disk without this step: a small race stays
			if _, lost := folder.Lstat(name); lost == nil {
				return changed
			}
			err = folder.Rename(made, name)
		}
		if errors.Is(err, fs.ErrExist) {
			return changed
		}
		return err
	}
	err = renameIn(dir, t.arch, made, name, flagExchange)
	if noSuchCall(err) {
		if there, lost := t.at(folder, name, e.Path); lost != nil || !same(there, was) {
			return changed
		}
		if was.Kind == Folder || was.Kind == Git || e.Kind == Folder || e.Kind == Git {
			old := hidden + rand.Text()
			if err := folder.Rename(name, old); err != nil {
				return err
			}
			if err := folder.Rename(made, name); err != nil {
				return errors.Join(err, folder.Rename(old, name))
			}
			return folder.Rename(old, made)
		}
		return folder.Rename(made, name)
	}
	if errors.Is(err, fs.ErrNotExist) {
		return changed
	}
	if err != nil {
		return err
	}
	there, err := t.at(folder, made, e.Path)
	full := false
	if err == nil && there != nil && there.Kind == Folder {
		full = !empty(folder, made)
	}
	if err == nil && same(there, was) && !full {
		if also == nil || was.Kind != Git {
			return nil
		}
		if old, lost := enter(folder, made); lost == nil {
			good := also(old)
			_ = old.Close()
			if good {
				return nil
			}
		}
	}
	// It was another one, so the step is taken back.
	if back := renameIn(dir, t.arch, made, name, flagExchange); back != nil {
		return t.keep(folder, made, name, back)
	}
	if mine, lost := t.at(folder, made, e.Path); lost != nil || !same(mine, &e) {
		return t.keep(folder, made, name, lost) // somebody wrote into the new one in this moment
	}
	if full {
		return refuse(NotEmpty, "%s still has something in it", e.Path)
	}
	return changed
}

// keep gives a name that a person sees to what would be lost.
func (t *Tree) keep(folder *os.Root, made, name string, why error) error {
	kept := name + ".aviary-" + strings.ToLower(rand.Text()[:8])
	if err := folder.Rename(made, kept); err != nil {
		return errors.Join(why, err)
	}
	return refuse(Changed, "%s changed in the same moment, and one version is %s now", name, kept)
}

// clash says whether the disk has another thing at p, whose name it takes for the same: README and readme on a Mac.
func (t *Tree) clash(p string) bool {
	folder, name, err := t.parent(p, false)
	if err != nil {
		return false
	}
	defer func() { _ = folder.Close() }()
	if _, err := folder.Lstat(name); err != nil {
		return false
	}
	names, err := namesIn(folder)
	return err == nil && !slices.Contains(names, name)
}

func noSuchCall(err error) bool {
	return errors.Is(err, syscall.ENOSYS) || errors.Is(err, syscall.EINVAL) || errors.Is(err, syscall.ENOTSUP)
}

func empty(folder *os.Root, name string) bool {
	sub, err := enter(folder, name)
	if err != nil {
		return false
	}
	defer func() { _ = sub.Close() }()
	names, err := namesIn(sub)
	return err == nil && len(names) == 0
}

// Delete takes away the thing was.
func (t *Tree) Delete(was Entry) error {
	folder, name, err := t.parent(was.Path, false)
	if err != nil {
		return err
	}
	defer func() { _ = folder.Close() }()
	if was.Kind == Folder {
		if info, err := folder.Lstat(name); errors.Is(err, fs.ErrNotExist) {
			return nil
		} else if err != nil || !info.IsDir() {
			return refuse(Changed, "%s is another one by now", was.Path)
		}
		err := folder.Remove(name)
		if errors.Is(err, syscall.ENOTEMPTY) || errors.Is(err, fs.ErrExist) {
			return refuse(NotEmpty, "%s still has something in it", was.Path)
		}
		return err
	}
	dir, err := folder.Open(".")
	if err != nil {
		return err
	}
	defer func() { _ = dir.Close() }()
	old := hidden + rand.Text()
	if err := folder.Rename(name, old); err != nil {
		if errors.Is(err, fs.ErrNotExist) {
			return nil
		}
		return err
	}
	if there, err := t.at(folder, old, was.Path); err != nil || !same(there, &was) {
		err = renameIn(dir, t.arch, old, name, flagOnlyNew)
		if noSuchCall(err) {
			err = folder.Rename(old, name)
		}
		if err != nil {
			return t.keep(folder, old, name, err)
		}
		return refuse(Changed, "%s is another one by now", was.Path)
	}
	return folder.RemoveAll(old)
}

// Sweep takes away what a side that was killed left behind.
func (t *Tree) Sweep(ctx context.Context) error { return sweep(ctx, t.root, 0) }

func sweep(ctx context.Context, folder *os.Root, depth int) error {
	names, err := namesIn(folder)
	if err != nil || depth > mostDepth {
		return nil // what cannot be read has nothing of ours
	}
	for _, name := range names {
		if err := ctx.Err(); err != nil {
			return err
		}
		if strings.HasPrefix(name, hidden) {
			_ = folder.RemoveAll(name)
			continue
		}
		if sub, err := enter(folder, name); err == nil && name != git {
			err := sweep(ctx, sub, depth+1)
			_ = sub.Close()
			if err != nil {
				return err
			}
		}
	}
	return nil
}

// checked reads the content of a file that was named with its size and its sum.
type checked struct {
	f    *os.File
	left int64
	sum  string
	hash interface {
		io.Writer
		Sum([]byte) []byte
	}
}

func (c *checked) Read(p []byte) (int, error) {
	if c.hash == nil {
		c.hash = sha256.New()
	}
	n, err := c.f.Read(p)
	_, _ = c.hash.Write(p[:n])
	if c.left -= int64(n); c.left < 0 || err == io.EOF && (c.left != 0 || hex.EncodeToString(c.hash.Sum(nil)) != c.sum) {
		return 0, refuse(Changed, "it is another file by now")
	}
	return n, err
}

func (c *checked) Close() error { return c.f.Close() }
