package run

import (
	"context"
	"fmt"
	"io/fs"
	"path"
	"slices"
	"strings"
	"sync"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// The protect scan of a Direct mount run of several roots (desktop SSH plan,
// D5b). The person's folders hold many Git repositories and agent or editor
// settings, not one project, so the paths W protects at the root of one
// project are looked for below every root, and each one found is made
// read-only with the same functions (protect.go). The scan runs once at
// configure, before the agent starts, and then every ScanInterval, so a
// repository the agent clones is protected at the next pass.

const (
	// ScanDepth is how many levels below a root are looked at.
	ScanDepth = 6
	// DefaultScanInterval is the time between two passes.
	DefaultScanInterval = 30 * time.Second
	// MaxScanEntries is the most protected entries over all roots; past it
	// nothing more is added.
	MaxScanEntries = 2000
	// maxScanDirs bounds the folders one pass reads in one root, so a huge
	// tree cannot keep a pass running for long. Each root has its own
	// budget: the first roots cannot use up the later ones'.
	maxScanDirs = 20000
)

// scanSkipNames are folders a pass never enters. A `.git` folder is entered
// by no one: its objects hold no repository.
var scanSkipNames = map[string]bool{"node_modules": true, ".git": true, ".Trash": true}

// scanSkipSuffixes are package folders of the Mac: huge, and holding no
// project.
var scanSkipSuffixes = []string{".app", ".photoslibrary", ".bundle", ".framework", ".xcarchive"}

func scanSkipped(name string) bool {
	if scanSkipNames[name] {
		return true
	}
	for _, s := range scanSkipSuffixes {
		if strings.HasSuffix(name, s) {
			return true
		}
	}
	return false
}

// MountLister is the part of a Host that tells the mount points: a folder that
// is a mount point of something else (not a bind of the scan's own) is not
// entered. A Host without it enters every folder.
type MountLister interface {
	// MountPoints returns the mount points of the system, as clean paths.
	MountPoints() (map[string]bool, error)
}

// scanRoot is one root of the scan: its guest path, the share's folder that
// holds it, and its protection.
type scanRoot struct {
	mountPath string
	share     string
	pr        *protection
}

// rootScan finds repositories and settings folders below the roots and
// protects them.
type rootScan struct {
	// mu serialises the passes and the grants of a writable folder: both
	// change the mounts and the records below.
	mu sync.Mutex
	// writable holds the folders bound read-write over a root's read-only
	// view, by root index and relative folder: they are mount points that the
	// scan still enters.
	writable map[string]bool
	h        Host
	p        Protector
	roots    []scanRoot
	// entries are the protected paths the host sent, relative to a folder.
	entries []string
	// first holds the first path component of each entry that is not below
	// `.git`: the names that make a folder a settings folder.
	first map[string]bool
	seen  map[string]bool // root index and entry
	total int
	// lastAdded is the number of entries the last protectDir call protected.
	lastAdded int
	// capped is set once the cap was reached and logged.
	capped bool
	// incomplete is the roots whose last pass stopped at the folder budget,
	// by mount path.
	incomplete map[string]bool
	// dirBudget is the folders one pass reads in one root.
	dirBudget int
	log       func(string, ...any)
}

// newRootScan makes the scan of the roots of m. The protected entries are
// m.ProtectedPaths.
func newRootScan(h Host, p Protector, m proto.ConfigureRun, log func(string, ...any)) (*rootScan, error) {
	s := &rootScan{h: h, p: p, entries: m.ProtectedPaths, first: map[string]bool{},
		seen: map[string]bool{}, incomplete: map[string]bool{}, dirBudget: maxScanDirs, log: log,
		writable: map[string]bool{}}
	for i, r := range m.DirectRoots {
		for _, w := range r.Writable {
			if rel, ok := relBelow(r.MountPath, w); ok {
				s.writable[writableKey(i, rel)] = true
			}
		}
	}
	for _, e := range m.ProtectedPaths {
		c, _, _ := strings.Cut(e, "/")
		if c != ".git" {
			s.first[c] = true
		}
	}
	for _, r := range m.DirectRoots {
		share := path.Join(ShareMount, r.Subpath)
		pr, err := protectPaths(h, p, []string{r.MountPath, share}, nil)
		if err != nil {
			return nil, err
		}
		s.roots = append(s.roots, scanRoot{mountPath: r.MountPath, share: share, pr: pr})
	}
	return s, nil
}

// passCounts are what one pass saw, for its one log line.
type passCounts struct {
	dirs, repos, settings, added int
}

// Incomplete returns the mount paths of the roots whose last pass stopped at
// the folder budget: what lies deeper in them is not protected.
func (s *rootScan) Incomplete() []string {
	var out []string
	for _, r := range s.roots {
		if s.incomplete[r.mountPath] {
			out = append(out, r.mountPath)
		}
	}
	return out
}

// pass walks every root once and protects what is new. An error is a failed
// mount: at configure the run must not start half protected.
func (s *rootScan) pass() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.passLocked()
}

func (s *rootScan) passLocked() error {
	var mounts map[string]bool
	if ml, ok := s.h.(MountLister); ok {
		mounts, _ = ml.MountPoints()
	}
	var c passCounts
	for i := range s.roots {
		if err := s.scanRoot(i, mounts, &c); err != nil {
			s.log("protect scan: %v", err)
			return err
		}
	}
	s.log("protect scan: %d roots, %d folders read, %d repositories, %d settings folders, %d entries added, %d protected",
		len(s.roots), c.dirs, c.repos, c.settings, c.added, s.total)
	if inc := s.Incomplete(); len(inc) > 0 {
		s.log("protect scan: INCOMPLETE, stopped at %d folders in %d roots (%s): folders further down are not protected",
			s.dirBudget, len(inc), strings.Join(inc, ", "))
	}
	return nil
}

// scanRoot walks root i breadth first to ScanDepth.
func (s *rootScan) scanRoot(i int, mounts map[string]bool, c *passCounts) error {
	root := s.roots[i]
	s.dropGone(i, mounts)
	delete(s.incomplete, root.mountPath)
	budget := 0
	type item struct {
		rel   string
		depth int
	}
	queue := []item{{"", 0}}
	for len(queue) > 0 {
		it := queue[0]
		queue = queue[1:]
		if budget >= s.dirBudget {
			s.incomplete[root.mountPath] = true
			return nil
		}
		budget++
		dir := path.Join(root.mountPath, it.rel)
		list, err := s.h.ReadDir(dir)
		c.dirs++
		if err != nil {
			continue // a folder that vanished or cannot be read
		}
		names := make(map[string]bool, len(list))
		for _, e := range list {
			names[e.Name()] = true
		}
		hasGit := names[".git"]
		hasSettings := false
		for n := range names {
			if s.first[n] {
				hasSettings = true
				break
			}
		}
		if hasGit {
			c.repos++
		} else if hasSettings {
			c.settings++
		}
		// The root's own entries are protected too, but through the same
		// path as the others, so a `.claude` made later is found.
		if hasGit || hasSettings {
			if err := s.protectDir(i, it.rel, names, hasGit); err != nil {
				return err
			}
			c.added += s.lastAdded
		}
		if it.depth >= ScanDepth {
			continue
		}
		for _, e := range list {
			n := e.Name()
			if !e.IsDir() || e.Type()&fs.ModeSymlink != 0 || scanSkipped(n) {
				continue
			}
			child := path.Join(it.rel, n)
			if mounts != nil && mounts[path.Join(root.mountPath, child)] && !s.ownMount(i, child) && !s.writable[writableKey(i, child)] {
				continue
			}
			queue = append(queue, item{child, it.depth + 1})
		}
	}
	return nil
}

func writableKey(i int, rel string) string { return fmt.Sprintf("%d\x00%s", i, rel) }

// grantWritable makes the folder rel of root i writable: bind runs the
// read-write bind, then the protected paths at and below rel, which the new
// mount hides, are forgotten and protected again in the same step, so a
// protected path stays read-only inside a writable folder. rel is "" for the
// root itself. A failed bind changes nothing.
func (s *rootScan) grantWritable(i int, rel string, bind func() error) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	// What is protected now is known first, so a folder inside a protected
	// path is refused: a read-write bind there would open a hole in it.
	if err := s.passLocked(); err != nil {
		return err
	}
	if rel != "" && s.roots[i].pr.under(rel) {
		return fmt.Errorf("%s is inside a protected path and stays read-only", path.Join(s.roots[i].mountPath, rel))
	}
	if err := bind(); err != nil {
		return err
	}
	s.writable[writableKey(i, rel)] = true
	gone := s.roots[i].pr.forget(func(r string) bool { return rel == "" || within(r, rel) })
	for _, e := range gone {
		key := fmt.Sprintf("%d\x00%s", i, e)
		if s.seen[key] {
			delete(s.seen, key)
			s.total--
		}
	}
	return s.passLocked()
}

// dropGone forgets what is no longer a mount point (the Mac renamed a folder
// on the path, and the kernel detached the binds below it), so the paths are
// protected again when they come back. Only with a mount table.
func (s *rootScan) dropGone(i int, mounts map[string]bool) {
	if mounts == nil {
		return
	}
	root := s.roots[i]
	gone := root.pr.forget(func(rel string) bool { return !mounts[path.Join(root.mountPath, rel)] })
	for _, e := range gone {
		key := fmt.Sprintf("%d\x00%s", i, e)
		if s.seen[key] {
			delete(s.seen, key)
			s.total--
		}
	}
}

// ownMount reports whether the folder rel of root i is a bind of the scan's
// own, which is still entered.
func (s *rootScan) ownMount(i int, rel string) bool {
	pr := s.roots[i].pr
	pr.mu.Lock()
	defer pr.mu.Unlock()
	return pr.bound[rel] || pr.active[rel]
}

// protectDir protects the entries of the folder rel of root i that exist and
// are not protected already. names are the folder's own entries.
func (s *rootScan) protectDir(i int, rel string, names map[string]bool, hasGit bool) error {
	s.lastAdded = 0
	root := s.roots[i]
	var fresh []string
	for _, e := range s.entries {
		c, _, _ := strings.Cut(e, "/")
		if c == ".git" && !hasGit || !names[c] {
			continue
		}
		entry := path.Join(rel, e)
		key := fmt.Sprintf("%d\x00%s", i, entry)
		if s.seen[key] {
			continue
		}
		if !cleanRel(entry) || len(entry) > proto.RelativePathBytes {
			continue
		}
		kind, err := s.p.Lookup(path.Join(root.mountPath, entry))
		if err != nil {
			return fmt.Errorf("look at %s: %w", path.Join(root.mountPath, entry), err)
		}
		if kind == pathMissing {
			continue // looked for again at the next pass
		}
		if s.total+len(fresh) >= MaxScanEntries {
			if !s.capped {
				s.capped = true
				s.log("protect scan: %d protected entries, no more are added", MaxScanEntries)
			}
			break
		}
		fresh = append(fresh, entry)
	}
	if len(fresh) == 0 {
		return nil
	}
	if err := root.pr.extend(s.h, fresh); err != nil {
		return err
	}
	for _, e := range fresh {
		s.seen[fmt.Sprintf("%d\x00%s", i, e)] = true
	}
	s.total += len(fresh)
	s.lastAdded = len(fresh)
	return nil
}

// run does a pass every interval until ctx ends. A failed pass is logged and
// tried again at the next one.
func (s *rootScan) run(ctx context.Context, interval time.Duration) {
	if interval <= 0 {
		interval = DefaultScanInterval
	}
	t := time.NewTicker(interval)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			_ = s.pass()
		}
	}
}

// parseMountPoints returns the mount points in the text of /proc/self/mountinfo
// (field 5 of each line, with the octal escapes undone).
func parseMountPoints(data string) map[string]bool {
	out := map[string]bool{}
	for _, line := range strings.Split(data, "\n") {
		f := strings.Fields(line)
		if len(f) < 5 {
			continue
		}
		out[path.Clean(unescapeMountField(f[4]))] = true
	}
	return out
}

func unescapeMountField(s string) string {
	if !strings.Contains(s, `\`) {
		return s
	}
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		if s[i] == '\\' && i+3 < len(s) {
			v := 0
			ok := true
			for _, d := range []byte(s[i+1 : i+4]) {
				if d < '0' || d > '7' {
					ok = false
					break
				}
				v = v*8 + int(d-'0')
			}
			if ok {
				b.WriteByte(byte(v))
				i += 3
				continue
			}
		}
		b.WriteByte(s[i])
	}
	return b.String()
}

// under reports whether rel is, or lies below, an object that is protected now.
func (pr *protection) under(rel string) bool {
	pr.mu.Lock()
	defer pr.mu.Unlock()
	for o, on := range pr.active {
		if on && within(rel, o) {
			return true
		}
	}
	return false
}

// parseMountReadOnly reads the text of /proc/self/mountinfo: the options (field
// 6) of the last mount at p, which is the topmost.
func parseMountReadOnly(data, p string) (ro, found bool) {
	p = path.Clean(p)
	for _, line := range strings.Split(data, "\n") {
		f := strings.Fields(line)
		if len(f) < 6 || path.Clean(unescapeMountField(f[4])) != p {
			continue
		}
		found = true
		ro = slices.Contains(strings.Split(f[5], ","), "ro")
	}
	return ro, found
}
