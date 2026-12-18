package run

import (
	"context"
	"fmt"
	"os"
	"path"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// The Desktop watcher (desktop SSH plan, 9.4). Every direct root of a run is
// read-only. The folder where a Claude Desktop session works becomes writable
// when the person allows it: the watcher looks, every second, for processes of
// the agent's user whose program lies below ~/.claude/remote/ (Desktop's
// Claude Code), reads their working folder, and for a folder under a root that
// is not writable yet it raises one access request of kind path, once per
// folder per run. The host's answer comes back through the function set with
// Runner.OnAccessRequest, as for every request.

const (
	// DefaultDesktopWatchInterval is the time between two looks at /proc.
	DefaultDesktopWatchInterval = time.Second
	// MaxDesktopAsks is the most folders one run asks about: a process that
	// walks through folders cannot make the person answer without end.
	MaxDesktopAsks = 32
	// desktopRemoteDir is the folder, below the agent's home, that holds
	// Desktop's Claude Code.
	desktopRemoteDir = "/.claude/remote/"
	// DesktopReasonPrefix starts the reason of the request; the folder
	// follows. The host reads it to tell this request from a request for a
	// protected path.
	DesktopReasonPrefix = "Claude Desktop wants to change files in "
)

// ProcView is the part of /proc the watcher reads. A process that is gone
// between two calls is an error, which the watcher skips.
type ProcView interface {
	// PIDs lists the process ids.
	PIDs() ([]int, error)
	// Owner is the user id that owns the process.
	Owner(pid int) (int, error)
	// Exe is the target of /proc/<pid>/exe.
	Exe(pid int) (string, error)
	// Cwd is the target of /proc/<pid>/cwd.
	Cwd(pid int) (string, error)
}

type osProc struct{}

func (osProc) PIDs() ([]int, error) {
	list, err := os.ReadDir("/proc")
	if err != nil {
		return nil, err
	}
	var out []int
	for _, e := range list {
		if n, err := strconv.Atoi(e.Name()); err == nil && n > 0 {
			out = append(out, n)
		}
	}
	return out, nil
}

func (osProc) Owner(pid int) (int, error) {
	fi, err := os.Stat("/proc/" + strconv.Itoa(pid))
	if err != nil {
		return 0, err
	}
	st, ok := fi.Sys().(*syscall.Stat_t)
	if !ok {
		return 0, fmt.Errorf("no owner for process %d", pid)
	}
	return int(st.Uid), nil
}

func (osProc) Exe(pid int) (string, error) { return os.Readlink("/proc/" + strconv.Itoa(pid) + "/exe") }
func (osProc) Cwd(pid int) (string, error) { return os.Readlink("/proc/" + strconv.Itoa(pid) + "/cwd") }

// desktopWatch is the watcher and the grant of the writable folders of one run.
type desktopWatch struct {
	r        *Runner
	h        Host
	p        Protector
	roots    []proto.DirectRoot
	scan     *rootScan // nil when the run protects no paths
	uid      int
	remote   string // exe prefix
	proc     ProcView
	interval time.Duration
	log      func(string, ...any)

	mu       sync.Mutex
	writable []string        // guest folders that are read-write now
	asked    map[string]bool // folders asked about, whatever the answer
}

// newDesktopWatch returns the watcher of the run m, nil when the host cannot
// bind (no Protector).
func newDesktopWatch(r *Runner, m proto.ConfigureRun, pr *protection) *desktopWatch {
	p, ok := r.cfg.Host.(Protector)
	if !ok {
		return nil
	}
	d := &desktopWatch{r: r, h: r.cfg.Host, p: p, roots: m.DirectRoots, uid: int(m.GuestUser.UID),
		remote: path.Join(m.GuestUser.Home, desktopRemoteDir) + "/", proc: r.cfg.Proc,
		interval: r.cfg.DesktopWatchInterval, log: r.cfg.Log, asked: map[string]bool{}}
	if pr != nil {
		d.scan = pr.scan
	}
	if d.proc == nil {
		d.proc = osProc{}
	}
	if d.interval <= 0 {
		d.interval = DefaultDesktopWatchInterval
	}
	if d.log == nil {
		d.log = func(string, ...any) {}
	}
	for _, root := range d.roots {
		d.writable = append(d.writable, root.Writable...)
	}
	return d
}

func (d *desktopWatch) run(ctx context.Context) {
	t := time.NewTicker(d.interval)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			d.look(ctx)
		}
	}
}

// rootOf returns the index of the root that holds dir.
func (d *desktopWatch) rootOf(dir string) int {
	for i, r := range d.roots {
		if within(dir, r.MountPath) {
			return i
		}
	}
	return -1
}

func (d *desktopWatch) isWritable(dir string) bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	return slices.ContainsFunc(d.writable, func(w string) bool { return within(dir, w) })
}

// look is one look at /proc: it asks about each new working folder, one at a
// time.
func (d *desktopWatch) look(ctx context.Context) {
	pids, err := d.proc.PIDs()
	if err != nil {
		return
	}
	for _, pid := range pids {
		if ctx.Err() != nil {
			return
		}
		cwd, ok := d.desktopCwd(pid)
		if !ok {
			continue
		}
		d.mu.Lock()
		skip := d.asked[cwd] || len(d.asked) >= MaxDesktopAsks
		if !skip {
			d.asked[cwd] = true
		}
		d.mu.Unlock()
		if skip {
			continue
		}
		d.ask(ctx, cwd)
	}
	d.audit(false)
}

// desktopCwd returns the working folder of pid when it is a process of the
// agent's user that runs a program of Desktop's Claude Code, in a root folder
// that is not writable yet.
func (d *desktopWatch) desktopCwd(pid int) (string, bool) {
	if uid, err := d.proc.Owner(pid); err != nil || uid != d.uid {
		return "", false
	}
	exe, err := d.proc.Exe(pid)
	if err != nil || !strings.HasPrefix(path.Clean(exe), d.remote) {
		return "", false
	}
	cwd, err := d.proc.Cwd(pid)
	if err != nil || !path.IsAbs(cwd) || path.Clean(cwd) != cwd {
		return "", false
	}
	if d.rootOf(cwd) < 0 || d.isWritable(cwd) {
		return "", false
	}
	return cwd, true
}

// ask raises the request for dir and, when it is allowed, makes it writable.
func (d *desktopWatch) ask(ctx context.Context, dir string) {
	id, err := accessID()
	if err != nil {
		return
	}
	msg := proto.AccessRequest{ID: id, Kind: proto.AccessKindPath, Target: dir, Reason: DesktopReasonPrefix + dir}
	if msg.Validate() != nil {
		d.log("desktop folder %q is not asked about: the request is not valid", dir)
		return
	}
	d.r.mu.Lock()
	f := d.r.onAccess
	d.r.mu.Unlock()
	if f == nil {
		d.mu.Lock()
		delete(d.asked, dir) // no way to ask yet: look again at the next pass
		d.mu.Unlock()
		return
	}
	wait := d.r.cfg.AccessWait
	if wait <= 0 {
		wait = DefaultAccessWait
	}
	actx, cancel := context.WithTimeout(ctx, wait)
	allowed, _ := f(actx, msg)
	cancel()
	if !allowed {
		d.log("desktop folder %s stays read-only", dir)
		return
	}
	if err := d.makeWritable(dir); err != nil {
		d.log("desktop folder %s could not be made writable: %v", dir, err)
		return
	}
	d.log("desktop folder %s is writable for this run", dir)
	d.audit(true)
}

// MountFlagReader is the part of a Host that reads the mount table.
type MountFlagReader interface {
	// MountOptions returns the options (such as "ro,nosuid,nodev,relatime") of
	// each mount at p, oldest first; the last is the one a process sees. No
	// mount at p is an empty list.
	MountOptions(p string) ([]string, error)
}

// topIsReadOnly reports whether the topmost mount, the last of opts, is
// read-only; false with no mount.
func topIsReadOnly(opts []string) bool {
	if len(opts) == 0 {
		return false
	}
	return slices.Contains(strings.Split(opts[len(opts)-1], ","), "ro")
}

// auditRoots reads the mount table for every root that is not writable as a
// whole and returns the indexes of the roots whose top mount is missing or
// read-write. verbose logs one line per root with the options as seen at its
// path (so a VM run shows them); a root at fault is always logged. Without a
// MountFlagReader nothing is checked.
func auditRoots(h Host, roots []proto.DirectRoot, writable []string, log func(string, ...any), verbose bool) []int {
	rd, ok := h.(MountFlagReader)
	if !ok || log == nil {
		return nil
	}
	var bad []int
	for i, r := range roots {
		if slices.Contains(writable, r.MountPath) {
			continue
		}
		opts, err := rd.MountOptions(r.MountPath)
		if err != nil {
			continue
		}
		if verbose {
			log("root %s mounts at its path: [%s]", r.MountPath, strings.Join(opts, " | "))
		}
		if !topIsReadOnly(opts) {
			log("root %s is not read-only (mounts: [%s]) but must be", r.MountPath, strings.Join(opts, " | "))
			bad = append(bad, i)
		}
	}
	return bad
}

// audit checks the roots and binds again, read-only, each one that lost its
// read-only mount, whatever the cause: no root may stay writable.
func (d *desktopWatch) audit(verbose bool) {
	d.mu.Lock()
	writable := slices.Clone(d.writable)
	d.mu.Unlock()
	for _, i := range auditRoots(d.h, d.roots, writable, d.log, verbose) {
		if err := d.repairRoot(i, writable); err != nil {
			d.log("root %s could not be made read-only again: %v", d.roots[i].MountPath, err)
			continue
		}
		d.log("root %s is read-only again", d.roots[i].MountPath)
	}
}

// repairRoot binds root i read-only again from its share folder, then the
// folders of it that are writable, and protects again what it holds.
func (d *desktopWatch) repairRoot(i int, writable []string) error {
	root := d.roots[i]
	bind := func() error {
		if err := d.p.BindReadOnly(path.Join(ShareMount, root.Subpath), root.MountPath); err != nil {
			return err
		}
		if err := d.p.MakePrivate(root.MountPath); err != nil {
			return err
		}
		below := slices.DeleteFunc(slices.Clone(writable), func(w string) bool { return !within(w, root.MountPath) })
		slices.SortFunc(below, compareDepth)
		for _, w := range below {
			if err := bindWritable(d.h, d.p, root, w); err != nil {
				return err
			}
		}
		return nil
	}
	if d.scan != nil {
		return d.scan.grantWritable(i, "", false, bind)
	}
	return bind()
}

// makeWritable binds the folder read-write over its root's read-only view and
// protects again what is protected inside it.
func (d *desktopWatch) makeWritable(dir string) error {
	i := d.rootOf(dir)
	if i < 0 {
		return fmt.Errorf("%s is in no root", dir)
	}
	root := d.roots[i]
	rel, ok := relBelow(root.MountPath, dir)
	if !ok {
		return fmt.Errorf("%s is not a clean path in %s", dir, root.MountPath)
	}
	bind := func() error {
		if err := bindWritable(d.h, d.p, root, dir); err != nil {
			return err
		}
		// A new mount hides the folders already made writable below it.
		d.mu.Lock()
		below := slices.Clone(d.writable)
		d.mu.Unlock()
		slices.SortFunc(below, compareDepth)
		for _, w := range below {
			if w != dir && within(w, dir) {
				if err := bindWritable(d.h, d.p, root, w); err != nil {
					return err
				}
			}
		}
		return nil
	}
	if d.scan != nil {
		if err := d.scan.grantWritable(i, rel, true, bind); err != nil {
			return err
		}
	} else if err := bind(); err != nil {
		return err
	}
	d.mu.Lock()
	d.writable = append(d.writable, dir)
	d.mu.Unlock()
	return nil
}
