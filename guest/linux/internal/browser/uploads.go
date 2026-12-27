package browser

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

// Staged copies of the files a page is given.
//
// The agent owns the project folder and can write the download folder, so a
// checked path could be swapped for a link before Chromium reads it. After
// the checks, root copies each chosen file from the descriptor it checked
// into UploadDir/<n>/<name>: the folders root:browser 0750, the file 0640.
// The agent cannot write or replace them; Chromium (group browser) reads
// them. Copies go when the page closes, when the same file input gets new
// files, and when the run ends.

const (
	// UploadDir is the run's staging folder for chosen files.
	UploadDir = "/var/lib/aviary-browser/uploads"
	// UploadBytesMax is how many bytes of chosen files are staged at once in
	// a run; a file over it is refused. 256 MiB.
	UploadBytesMax = 256 << 20
	// StageWait is how long the copy of chosen files may take before the
	// answer is refused, so a stalled file system does not stop the host
	// channel. 10 seconds.
	StageWait = 10 * time.Second
)

var errStageSlow = errors.New("browser: the chosen files could not be read in time")

// uploads keeps the staged copies of a run.
type uploads struct {
	mu       sync.Mutex
	dir      string
	owner    func() (uid, gid int, err error)
	ready    bool
	seq      int
	size     map[string]int64    // staged folder -> bytes
	byTarget map[string][]string // page -> staged folders
	byNode   map[string][]string // page/node -> staged folders
	agent    map[string]bool     // staged folders of the agent
	// totals are the staged bytes of the person [0] and of the agent [1]:
	// each has its own UploadBytesMax, so the agent cannot use up the
	// person's.
	totals [2]int64
}

func newUploads(dir string, owner func() (int, int, error)) *uploads {
	return &uploads{dir: dir, owner: owner, size: map[string]int64{}, byTarget: map[string][]string{},
		byNode: map[string][]string{}, agent: map[string]bool{}}
}

// uploadOwner is root and the group browser.
func uploadOwner() (uid, gid int, err error) {
	_, gid, err = profileOwner()
	return 0, gid, err
}

// chosenFile is what the checks need to know of the run.
type chosenFile struct {
	roots  []string
	owners []int // uids a chosen file may have; empty takes any (tests)
	agent  bool  // the agent chose (its own budget)
}

// stageWithin stages paths, giving up after StageWait. A copy that ends
// later is removed.
func (u *uploads) stageWithin(paths []string, c chosenFile) (staged, dirs []string, err error) {
	type result struct {
		staged, dirs []string
		err          error
	}
	ch := make(chan result, 1)
	go func() {
		s, d, err := u.stage(paths, c)
		ch <- result{s, d, err}
	}()
	t := time.NewTimer(StageWait)
	defer t.Stop()
	select {
	case r := <-ch:
		return r.staged, r.dirs, r.err
	case <-t.C:
		// Accepted: a copy stalled on a file system keeps its
		// goroutine and its counted bytes until the read ends; then it is
		// removed.
		go func() { u.drop((<-ch).dirs) }()
		return nil, nil, errStageSlow
	}
}

// stage checks and copies every path; on any error nothing is kept.
func (u *uploads) stage(paths []string, c chosenFile) (staged, dirs []string, err error) {
	defer func() {
		if err != nil {
			u.drop(dirs)
			staged, dirs = nil, nil
		}
	}()
	for _, p := range paths {
		f, err := openChosen(p, c)
		if err != nil {
			return staged, dirs, err
		}
		out, dir, err := u.copyIn(f, filepath.Base(p), c.agent)
		_ = f.Close()
		if dir != "" {
			dirs = append(dirs, dir)
		}
		if err != nil {
			return staged, dirs, err
		}
		staged = append(staged, out)
	}
	return staged, dirs, nil
}

// copyIn copies f into a new staged folder and returns the copy's path and
// the folder.
func (u *uploads) copyIn(f *os.File, name string, agent bool) (path, dir string, err error) {
	st, err := f.Stat()
	if err != nil {
		return "", "", err
	}
	n := st.Size()
	u.mu.Lock()
	if err := u.prepareLocked(); err != nil {
		u.mu.Unlock()
		return "", "", err
	}
	who := 0
	if agent {
		who = 1
	}
	if n > UploadBytesMax || u.totals[who]+n > UploadBytesMax {
		u.mu.Unlock()
		return "", "", errors.New("browser: the chosen files are too large")
	}
	u.seq++
	dir = filepath.Join(u.dir, strconv.Itoa(u.seq))
	u.size[dir] = n
	u.agent[dir] = agent
	u.totals[who] += n
	u.mu.Unlock()
	uid, gid, err := u.owner()
	if err != nil {
		return "", dir, err
	}
	base, err := openDirNoFollow(u.dir)
	if err != nil {
		return "", dir, err
	}
	defer func() { _ = base.Close() }()
	sub, err := ownedAt(int(base.Fd()), filepath.Base(dir), uid, gid, 0o750)
	if err != nil {
		return "", dir, err
	}
	defer func() { _ = unix.Close(sub) }()
	fd, err := unix.Openat(sub, name, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0o600)
	if err != nil {
		return "", dir, err
	}
	out := os.NewFile(uintptr(fd), name)
	err = func() error {
		if err := chownMode(fd, uid, gid, 0o640); err != nil {
			return err
		}
		// The copy holds what the checked descriptor reads, at most the size
		// that was counted.
		_, err := io.Copy(out, io.LimitReader(f, n))
		return err
	}()
	if cerr := out.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		return "", dir, err
	}
	return filepath.Join(dir, name), dir, nil
}

// prepareLocked makes the staging folder once per run, empty. u.mu is held.
func (u *uploads) prepareLocked() error {
	if u.ready {
		return nil
	}
	if err := os.RemoveAll(u.dir); err != nil {
		return err
	}
	parent, err := openDirNoFollow(filepath.Dir(u.dir))
	if err != nil {
		return err
	}
	defer func() { _ = parent.Close() }()
	uid, gid, err := u.owner()
	if err != nil {
		return err
	}
	fd, err := ownedAt(int(parent.Fd()), filepath.Base(u.dir), uid, gid, 0o750)
	if err != nil {
		return err
	}
	_ = unix.Close(fd)
	u.ready = true
	return nil
}

// ownedAt makes the folder name in dirfd and gives it its owner and mode.
// It returns the folder, opened without following a link.
func ownedAt(dirfd int, name string, uid, gid int, mode uint32) (int, error) {
	if err := unix.Mkdirat(dirfd, name, 0o700); err != nil {
		return -1, fmt.Errorf("browser: make %s: %w", name, err)
	}
	fd, err := unix.Openat(dirfd, name, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return -1, err
	}
	if err := chownMode(fd, uid, gid, mode); err != nil {
		_ = unix.Close(fd)
		return -1, err
	}
	return fd, nil
}

// chownMode sets the owner (unless both are -1, in tests) and the mode.
func chownMode(fd, uid, gid int, mode uint32) error {
	if uid >= 0 || gid >= 0 {
		if err := unix.Fchown(fd, uid, gid); err != nil {
			return err
		}
	}
	return unix.Fchmod(fd, mode)
}

// keep files dirs under the page target, and under its file input node when
// node > 0; the input's earlier copies are removed.
func (u *uploads) keep(target string, node int64, dirs []string) {
	u.mu.Lock()
	defer u.mu.Unlock()
	for _, d := range dirs {
		if !slices.Contains(u.byTarget[target], d) {
			u.byTarget[target] = append(u.byTarget[target], d)
		}
	}
	if node <= 0 {
		return
	}
	k := nodeKey(target, node)
	var old []string
	for _, d := range u.byNode[k] {
		if !slices.Contains(dirs, d) {
			old = append(old, d)
		}
	}
	u.byNode[k] = slices.Clone(dirs)
	u.dropLocked(old)
}

// drop removes staged folders.
func (u *uploads) drop(dirs []string) {
	u.mu.Lock()
	defer u.mu.Unlock()
	u.dropLocked(dirs)
}

func (u *uploads) dropLocked(dirs []string) {
	for _, d := range dirs {
		n, ok := u.size[d]
		if !ok {
			continue
		}
		delete(u.size, d)
		if u.agent[d] {
			u.totals[1] -= n
		} else {
			u.totals[0] -= n
		}
		delete(u.agent, d)
		_ = os.RemoveAll(d)
		for t, list := range u.byTarget {
			u.byTarget[t] = slices.DeleteFunc(list, func(x string) bool { return x == d })
		}
		for k, list := range u.byNode {
			u.byNode[k] = slices.DeleteFunc(list, func(x string) bool { return x == d })
		}
	}
}

// dropTarget removes the copies of a page that closed.
func (u *uploads) dropTarget(target string) {
	u.mu.Lock()
	defer u.mu.Unlock()
	u.dropLocked(slices.Clone(u.byTarget[target]))
	delete(u.byTarget, target)
	for k := range u.byNode {
		if strings.HasPrefix(k, target+"/") {
			delete(u.byNode, k)
		}
	}
}

// dropAll removes every copy and the staging folder: the run ended or
// Chromium stopped.
func (u *uploads) dropAll() {
	u.mu.Lock()
	defer u.mu.Unlock()
	if u.ready {
		_ = os.RemoveAll(u.dir)
	}
	u.ready = false
	u.size, u.byTarget, u.byNode, u.totals = map[string]int64{}, map[string][]string{}, map[string][]string{}, [2]int64{}
	u.agent = map[string]bool{}
}

// openChosen checks one chosen path (chooserPath's rules) and returns the
// file, opened without following a link: a regular file with one link, on
// the file system of its folder, owned by one of c.owners.
func openChosen(p string, c chosenFile) (*os.File, error) {
	if !filepath.IsAbs(p) || filepath.Clean(p) != p || slices.Contains(strings.Split(p, "/"), "..") {
		return nil, errors.New("browser: the chosen path is not clean")
	}
	for _, root := range c.roots {
		if root == "" {
			continue
		}
		rel, ok := strings.CutPrefix(p, strings.TrimSuffix(root, "/")+"/")
		if !ok || rel == "" {
			continue
		}
		return openFileUnder(root, rel, c.owners)
	}
	return nil, errors.New("browser: the chosen path is outside the project folder and the download folder")
}

// openFileUnder opens rel under the folder root without following a link
// in root or rel, staying on root's file system, and refuses
// anything but a regular file with one link and an allowed
// owner.
func openFileUnder(root, rel string, owners []int) (*os.File, error) {
	dir, err := openDirNoFollow(root)
	if err != nil {
		return nil, fmt.Errorf("browser: the chosen path's folder: %w", err)
	}
	fd, err := unix.Dup(int(dir.Fd()))
	_ = dir.Close()
	if err != nil {
		return nil, err
	}
	var rst unix.Stat_t
	if err := unix.Fstat(fd, &rst); err != nil {
		_ = unix.Close(fd)
		return nil, err
	}
	parts := strings.Split(rel, "/")
	for _, part := range parts[:len(parts)-1] {
		next, err := unix.Openat(fd, part, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		_ = unix.Close(fd)
		if err != nil {
			return nil, fmt.Errorf("browser: the chosen path: %w", err)
		}
		fd = next
		var st unix.Stat_t
		if err := unix.Fstat(fd, &st); err != nil || st.Dev != rst.Dev {
			_ = unix.Close(fd)
			return nil, errors.New("browser: the chosen path leaves its folder's file system")
		}
	}
	last, err := unix.Openat(fd, parts[len(parts)-1], unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	_ = unix.Close(fd)
	if err != nil {
		return nil, fmt.Errorf("browser: the chosen path: %w", err)
	}
	f := os.NewFile(uintptr(last), rel)
	st, err := f.Stat()
	if err != nil {
		_ = f.Close()
		return nil, err
	}
	sys, _ := st.Sys().(*syscall.Stat_t)
	switch {
	case !st.Mode().IsRegular():
		err = errors.New("browser: the chosen path is not a regular file")
	case sys == nil || uint64(sys.Dev) != uint64(rst.Dev): //nolint:unconvert // int32 on darwin
		err = errors.New("browser: the chosen path leaves its folder's file system")
	case links(st) != 1:
		err = errors.New("browser: the chosen file has more than one link")
	case len(owners) > 0 && !slices.Contains(owners, int(sys.Uid)):
		err = errors.New("browser: the chosen file has another owner")
	}
	if err != nil {
		_ = f.Close()
		return nil, err
	}
	return f, nil
}
