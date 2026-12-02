package tree

import (
	"errors"
	"io"
	"os"
	"strings"

	"gitlab.com/koushamad/aviary/helpers/av-diff/internal/wire"
)

// entry is one path below a tree that is not a folder.
type entry struct {
	Info
	// excluded is the reason an entry of the head tree matches an excluded pattern.
	excluded string
	target   string // symlink target, read with readlink
}

// side is one walked tree.
type side struct {
	root    *os.Root
	entries map[string]*entry
	// dirs holds what lstat said about each folder walked, so a folder opened again later
	// can be checked to be the same one.
	dirs  map[string]Info
	count int
	// ignoreFiles holds the `.gitignore` files of the base tree and `.git/info/exclude`.
	ignoreFiles map[string][]byte
}

type walker struct {
	opts    *Options
	limits  wire.Limits
	ex      *excluder
	vmLocal map[string]bool
	aviary  map[string]bool
	head    bool
	s       *side
}

// maxIgnoreFileBytes bounds one `.gitignore`. Spec is silent: a larger one is not read.
const maxIgnoreFileBytes = 1 << 20

func splitPath(p string) (dir, name string) {
	i := strings.LastIndexByte(p, '/')
	if i < 0 {
		return "", p
	}
	return p[:i], p[i+1:]
}

// openDir opens a folder of the tree as its own root and checks that it is the folder lstat
// saw. Every later lookup in it is one name, so no part of a path is ever resolved through
// a link.
func (s *side) openDir(rel string) (*os.Root, error) {
	want, ok := s.dirs[rel]
	if !ok {
		return nil, ErrChanged
	}
	name := rel
	if name == "" {
		name = "."
	}
	r, err := s.root.OpenRoot(name)
	if err != nil {
		return nil, err
	}
	fi, err := r.Stat(".")
	if err != nil {
		_ = r.Close()
		return nil, err
	}
	got, err := infoOf(fi)
	if err != nil || got.Type != Dir || (rel != "" && (got.Dev != want.Dev || got.Ino != want.Ino)) {
		_ = r.Close()
		return nil, ErrChanged
	}
	return r, nil
}

func (w *walker) walk() error {
	type dirJob struct {
		rel      string
		excluded string
	}
	w.s.dirs[""] = Info{Type: Dir}
	stack := []dirJob{{rel: ""}}
	for len(stack) > 0 {
		job := stack[len(stack)-1]
		stack = stack[:len(stack)-1]
		dir, err := w.s.openDir(job.rel)
		if err != nil {
			return err
		}
		subdirs, err := w.walkDir(dir, job.rel, job.excluded)
		_ = dir.Close()
		if err != nil {
			return err
		}
		for _, d := range subdirs {
			stack = append(stack, dirJob(d))
		}
	}
	if !w.head {
		return w.readGitExclude()
	}
	return nil
}

type subdir struct{ rel, excluded string }

func (w *walker) walkDir(dir *os.Root, rel, excludedAbove string) ([]subdir, error) {
	names, err := w.readNames(dir)
	if err != nil {
		return nil, err
	}
	var subdirs []subdir
	for _, name := range names {
		full := name
		if rel != "" {
			full = rel + "/" + name
		}
		if len(full) > w.limits.MaxPathBytes {
			return nil, &wire.LimitError{Limit: wire.LimitPathBytes, Max: w.limits.MaxPathBytes}
		}
		in, err := Lstat(dir, name)
		if err != nil {
			return nil, err
		}
		if in.Type == Absent {
			return nil, ErrChanged
		}
		if strings.EqualFold(name, ".git") || w.aviary[full] || (in.Type == Dir && w.vmLocal[name]) {
			continue
		}
		w.s.count++
		if w.s.count > w.limits.MaxFiles {
			return nil, &wire.LimitError{Limit: wire.LimitFiles, Max: w.limits.MaxFiles}
		}
		excluded := excludedAbove
		if excluded == "" {
			excluded = w.ex.match(name, full, in.Type == Dir)
		}
		if excluded == "" && in.Type == Regular && authFileNames[strings.ToLower(name)] {
			if excluded, err = w.authReason(dir, name, in); err != nil {
				return nil, err
			}
		}
		if excluded != "" && !w.head {
			continue
		}
		if in.Type == Dir {
			w.s.dirs[full] = in
			subdirs = append(subdirs, subdir{rel: full, excluded: excluded})
			continue
		}
		e := &entry{Info: in, excluded: excluded}
		if in.Type == Symlink {
			if e.target, err = dir.Readlink(name); err != nil {
				return nil, err
			}
		}
		if !w.head && in.Type == Regular && name == ".gitignore" {
			if err := w.keepIgnoreFile(dir, name, full, in); err != nil {
				return nil, err
			}
		}
		w.s.entries[full] = e
	}
	return subdirs, nil
}

// readNames lists one folder in batches, so a huge folder meets the file limit early.
func (w *walker) readNames(dir *os.Root) ([]string, error) {
	f, err := dir.Open(".")
	if err != nil {
		return nil, err
	}
	defer func() { _ = f.Close() }()
	var names []string
	for {
		batch, err := f.Readdirnames(1024)
		names = append(names, batch...)
		if w.s.count+len(names) > 2*w.limits.MaxFiles+1024 {
			return nil, &wire.LimitError{Limit: wire.LimitFiles, Max: w.limits.MaxFiles}
		}
		if errors.Is(err, io.EOF) || (err == nil && len(batch) == 0) {
			return names, nil
		}
		if err != nil {
			return nil, err
		}
	}
}

func (w *walker) authReason(dir *os.Root, name string, in Info) (string, error) {
	content, ok, err := readSmall(dir, name, in, maxAuthFileBytes)
	if err != nil {
		return "", err
	}
	if !ok || w.opts.Checks.HoldsToken == nil || w.opts.Checks.HoldsToken(name, content) {
		return authFileReason, nil
	}
	return "", nil
}

func (w *walker) keepIgnoreFile(dir *os.Root, name, full string, in Info) error {
	content, ok, err := readSmall(dir, name, in, maxIgnoreFileBytes)
	if err != nil || !ok {
		return err
	}
	w.s.ignoreFiles[full] = content
	return nil
}

// readGitExclude reads `.git/info/exclude` of the base tree, through real folders only.
func (w *walker) readGitExclude() error {
	const rel = ".git/info/exclude"
	in, err := LstatPath(w.s.root, rel)
	if err != nil || in.Type != Regular {
		return err
	}
	content, ok, err := readSmall(w.s.root, rel, in, maxIgnoreFileBytes)
	if err != nil || !ok {
		return err
	}
	w.s.ignoreFiles[rel] = content
	return nil
}
