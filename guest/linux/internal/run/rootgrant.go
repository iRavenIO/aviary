package run

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/clean"
	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// Root on request (next version plan, stage R). The agent's user has no sudo
// rights. When the person allows a request of kind root, the guest agent
// (root) writes a sudoers file and the image's sudo front runs the real sudo.
//
// A grant "once" is for exactly the command the person saw (review B1): its
// own file Config.RootGrantPath + "-once-<n>" holds one rule naming the
// program and its arguments (rootcommand.go). It is one run (re-review
// R-S1): it ends as soon as the watcher sees the command start
// (rootwatch.go), when the front sends root-release with that command after
// it ends, or RootGrantExpiry after the grant, whichever is first. A grant "session" writes Config.RootGrantPath
// with the full line clean.RootGrantContent and ends with the run. Every
// file is removed when the agent ends, at Stop, when the guest process
// starts (RemoveRootGrants) and by clean.Clean before any image is saved.
//
// root-release comes from any process of the agent's user. It can only take
// rights away, so it needs no check.

// RootGrantExpiry is the longest a grant "once" lasts when the watcher never
// sees its command start.
const RootGrantExpiry = 60 * time.Second

// rootOnceInfix joins the session path and the number of a grant "once".
// sudo skips a file in sudoers.d whose name holds a dot, so the temporary
// files (".<name>.tmp") are never read.
const rootOnceInfix = "-once-"

// onceGrant is one open grant "once".
type onceGrant struct {
	file  string
	canon string
	stop  func() bool
	watch *onceWatch
	done  chan struct{} // closed when the grant is dropped
}

// rootGrants is the root grant state of one agent.
type rootGrants struct {
	path   string
	check  func(path string) error
	after  func(time.Duration, func()) func() bool
	log    func(format string, args ...any)
	owners []uint32
	procs  func() ([]RootProc, error)
	poll   time.Duration
	// agentUID and agentGID are the agent's user, for givesFullRoot.
	agentUID, agentGID uint32

	mu      sync.Mutex
	session bool
	once    map[int]*onceGrant // open grants "once", by number
	next    int
	ended   bool
}

func newRootGrants(cfg Config) *rootGrants {
	g := &rootGrants{
		path: cfg.RootGrantPath, check: cfg.RootGrantCheck, after: cfg.RootGrantAfter, log: cfg.Log,
		owners: rootOwners(), once: map[int]*onceGrant{}, procs: cfg.RootGrantProcs, poll: cfg.RootGrantPoll,
	}
	if g.after == nil {
		g.after = func(d time.Duration, f func()) func() bool { return time.AfterFunc(d, f).Stop }
	}
	if g.procs == nil {
		g.procs = func() ([]RootProc, error) { return readProcs("/proc") }
	}
	if g.poll <= 0 {
		g.poll = RootGrantPollEvery
	}
	return g
}

// command checks argv as the command of a request for root and marks it
// when allowing it once would give the agent full root.
func (g *rootGrants) command(argv []string) (*rootCommand, error) {
	c, err := parseRootCommand(argv, g.owners)
	if err != nil {
		return nil, err
	}
	c.full = givesFullRoot(c.argv, g.agentUID, g.agentGID)
	return c, nil
}

// grant writes the file for an allowed request. grant is
// proto.AccessGrantOnce, proto.AccessGrantSession or empty (once). A grant
// "once" needs cmd, and a cut command is never allowed once: the person did
// not see all of it.
func (g *rootGrants) grant(grant string, cmd *rootCommand) error {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.ended {
		return errors.New("the run has ended")
	}
	if g.path == "" {
		return errors.New("root grants are off")
	}
	if grant == proto.AccessGrantSession {
		if err := writeRootGrant(g.path, clean.RootGrantContent, g.check); err != nil {
			if !g.session {
				g.removeFile(g.path)
			}
			return err
		}
		g.session = true
		return nil
	}
	if cmd == nil {
		return errors.New("a grant once needs a command")
	}
	if cmd.cut {
		return errors.New("the command was cut, so it cannot be allowed once")
	}
	// The processes there before the rule exists do not count as the run.
	before, err := g.procs()
	if err != nil {
		g.log("root grant once: no process list, it ends on release or after %s: %v", RootGrantExpiry, err)
	}
	g.next++
	n := g.next
	file := fmt.Sprintf("%s%s%d", g.path, rootOnceInfix, n)
	if err := writeRootGrant(file, cmd.rule, g.check); err != nil {
		g.removeFile(file)
		return err
	}
	o := &onceGrant{file: file, canon: cmd.canon, watch: newOnceWatch(cmd.argv, before), done: make(chan struct{})}
	g.once[n] = o
	o.stop = g.after(RootGrantExpiry, func() { g.expire(n, o) })
	go g.watchOnce(n, o)
	return nil
}

// watchOnce looks at the processes every g.poll until the command of grant n
// starts, then drops the grant. It ends when the grant is dropped.
func (g *rootGrants) watchOnce(n int, o *onceGrant) {
	t := time.NewTicker(g.poll)
	defer t.Stop()
	for {
		select {
		case <-o.done:
			return
		case <-t.C:
		}
		if g.scanOnce(n, o) {
			return
		}
	}
}

// scanOnce looks once and drops grant n when its command has started. It
// reports whether the grant is gone.
func (g *rootGrants) scanOnce(n int, o *onceGrant) bool {
	procs, err := g.procs()
	if err != nil {
		return false
	}
	started := o.watch.started(procs)
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.once[n] != o {
		return true
	}
	if started {
		g.log("root grant once used: the command started, its rule is removed")
		g.dropLocked(n)
		return true
	}
	return false
}

// release ends one grant "once" for cmd, or every grant "once" when cmd is
// nil. A session grant stays.
func (g *rootGrants) release(cmd *rootCommand) {
	g.mu.Lock()
	defer g.mu.Unlock()
	for _, n := range g.sortedOnce() {
		o := g.once[n]
		if cmd != nil && o.canon != cmd.canon {
			continue
		}
		g.dropLocked(n)
		if cmd != nil {
			return
		}
	}
}

// expire ends grant n when its timer fires; a timer of a grant already gone
// does nothing.
func (g *rootGrants) expire(n int, o *onceGrant) {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.once[n] != o {
		return
	}
	g.log("root grant expired after %s", RootGrantExpiry)
	g.dropLocked(n)
}

// end removes every file and takes no grant from then on.
func (g *rootGrants) end() {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.ended = true
	g.session = false
	for _, n := range g.sortedOnce() {
		g.dropLocked(n)
	}
	if err := RemoveRootGrants(g.path); err != nil {
		g.log("cannot remove the root grants: %v", err)
	}
}

func (g *rootGrants) sortedOnce() []int {
	ns := make([]int, 0, len(g.once))
	for n := range g.once {
		ns = append(ns, n)
	}
	sort.Ints(ns)
	return ns
}

func (g *rootGrants) dropLocked(n int) {
	o := g.once[n]
	delete(g.once, n)
	if o.stop != nil {
		o.stop()
	}
	if o.done != nil {
		close(o.done)
	}
	g.removeFile(o.file)
}

func (g *rootGrants) removeFile(path string) {
	_ = os.Remove(tempGrantPath(path))
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		g.log("cannot remove the root grant: %v", err)
	}
}

// tempGrantPath is the name a grant file is written under before it is
// renamed: a dotted name, which sudo skips.
func tempGrantPath(path string) string {
	return filepath.Join(filepath.Dir(path), "."+filepath.Base(path)+".tmp")
}

// RemoveRootGrants removes the session file at path, every grant "once"
// beside it and their temporary files. A missing file is not an error. The
// guest calls it when its process starts (review N1), so a grant left by a
// crash or an earlier boot never outlives it.
func RemoveRootGrants(path string) error {
	if path == "" {
		return nil
	}
	dir, base := filepath.Dir(path), filepath.Base(path)
	entries, err := os.ReadDir(dir)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	var errs []error
	for _, e := range entries {
		name := e.Name()
		if name == base || strings.HasPrefix(name, base+rootOnceInfix) ||
			(strings.HasPrefix(name, "."+base) && strings.HasSuffix(name, ".tmp")) {
			if err := os.Remove(filepath.Join(dir, name)); err != nil && !errors.Is(err, os.ErrNotExist) {
				errs = append(errs, err)
			}
		}
	}
	return errors.Join(errs...)
}

// writeRootGrant writes content to path atomically, mode 0440,
// owner root when the guest runs as root. The folder must be a real folder
// (not a link), owned by root when the guest runs as root and writable by no
// one else. check, when set, validates the temporary file (visudo -cf)
// before it is renamed into place.
func writeRootGrant(path, content string, check func(string) error) error {
	dir := filepath.Dir(path)
	info, err := os.Lstat(dir)
	if err != nil {
		return err
	}
	if !info.IsDir() {
		return fmt.Errorf("%s is not a folder", dir)
	}
	if info.Mode().Perm()&0o022 != 0 {
		return fmt.Errorf("%s may be written by others", dir)
	}
	root := os.Geteuid() == 0
	if st, ok := info.Sys().(*syscall.Stat_t); root && (!ok || st.Uid != 0) {
		return fmt.Errorf("%s is not owned by root", dir)
	}
	tmp := tempGrantPath(path)
	if err := os.Remove(tmp); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_EXCL|syscall.O_NOFOLLOW, 0o440)
	if err != nil {
		return err
	}
	ok := false
	defer func() {
		if !ok {
			_ = os.Remove(tmp)
		}
	}()
	err = writeGrantFile(f, content, root)
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		return err
	}
	if check != nil {
		if err := check(tmp); err != nil {
			return fmt.Errorf("the sudoers check refused the grant: %w", err)
		}
	}
	if err := os.Rename(tmp, path); err != nil {
		return err
	}
	ok = true
	return verifyRootGrant(path, content)
}

func writeGrantFile(f *os.File, content string, root bool) error {
	if root {
		if err := f.Chown(0, 0); err != nil {
			return err
		}
	}
	// The umask may have cut the mode given to OpenFile.
	if err := f.Chmod(0o440); err != nil {
		return err
	}
	if _, err := f.WriteString(content); err != nil {
		return err
	}
	return f.Sync()
}

// verifyRootGrant reads the file back: a regular file of mode 0440 with
// exactly content. Anything else is removed.
func verifyRootGrant(path, content string) error {
	info, err := os.Lstat(path)
	if err == nil && (!info.Mode().IsRegular() || info.Mode().Perm() != 0o440) {
		err = fmt.Errorf("%s is not a regular file of mode 0440", path)
	}
	if err == nil {
		var got []byte
		got, err = os.ReadFile(path)
		if err == nil && !bytes.Equal(got, []byte(content)) {
			err = fmt.Errorf("%s does not hold the grant line", path)
		}
	}
	if err != nil {
		_ = os.Remove(path)
	}
	return err
}

// VisudoCheck runs visudo -cf on path when visudo is installed; without it
// the fixed content is the check.
func VisudoCheck(path string) error {
	visudo, err := exec.LookPath("/usr/sbin/visudo")
	if err != nil {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, visudo, "-cf", path).CombinedOutput()
	if err != nil {
		return fmt.Errorf("%v: %s", err, bytes.TrimSpace(out))
	}
	return nil
}
