package run

import (
	"errors"
	"fmt"
	"path"
	"slices"
	"strings"
	"sync"
)

// Protected paths of a Direct mount run (shared folder plan, section 3; task
// W3). The project is the person's own folder, so the paths that run by
// themselves on the Mac (Git hooks, agent and editor settings) are made
// read-only in the VM before the agent starts:
//
//   - Each entry is resolved below the project root. A link on the way is
//     followed while it stays in the project; the object it reaches is
//     protected. An entry that leaves the project, does not exist or is the
//     project folder itself is not protected and is reported.
//   - Each folder between the project root and a protected object is bound
//     onto itself. A mount point cannot be renamed or removed (EBUSY), so the
//     agent cannot move `.git` aside and make a new `.git/hooks`.
//   - The object is bound onto itself, then made read-only (BindReadOnly).
//   - All of it is done twice: at the project path and at the share's
//     workspace folder, which the agent can reach too. Both are made private
//     mounts first, so a mount in one never shows up in the other.
//
// A `path` grant lifts the read-only bind of one object in both views; the
// folders bound onto themselves stay.
//
// The links are read by path, as root, before the agent starts: no process
// of the agent's user runs yet, so nothing of the agent can change a link
// between the lookup and the bind.

// MaxLinkHops bounds the links followed for one entry, as the kernel does
// (ELOOP after 40).
const MaxLinkHops = 40

// pathKind is what a lookup found at a path, without following a link.
type pathKind int

const (
	pathMissing pathKind = iota
	pathLink
	pathFolder
	pathOther // a file, or anything else that is not a folder or a link
)

// Protector is the part of a Host that makes protected paths read-only. A
// Host that lacks it cannot run a Direct mount run with protected paths.
type Protector interface {
	// Lookup tells what is at p without following a link at p. A path that
	// does not exist is pathMissing with no error.
	Lookup(p string) (pathKind, error)
	// LinkNames returns the names of the links directly inside the folder at
	// p, sorted. A folder that cannot be read is an error.
	LinkNames(p string) ([]string, error)
	// Readlink returns the target of the link at p.
	Readlink(p string) (string, error)
	// MakePrivate makes the mount at p a private mount: no mount event
	// propagates to or from it.
	MakePrivate(p string) error
	// BindReadOnly is VolumeBinder's.
	BindReadOnly(source, target string) error
	// Unmount is VolumeBinder's.
	Unmount(target string) error
}

// notProtected is one entry that was not protected, with the reason.
type notProtected struct {
	entry  string
	reason string
}

func (n notProtected) String() string {
	return fmt.Sprintf("not protected: %s (%s)", n.entry, n.reason)
}

// resolveProtected resolves the entry rel below root as the kernel would,
// and returns the object it reaches as a clean path
// relative to root with no link in it. reason is set, and obj empty, when
// the entry is not a clean relative path, leaves root, does not exist, is
// root itself or has too many links.
func resolveProtected(p Protector, root, rel string, followLinks bool) (obj, reason string, err error) {
	if !cleanRel(rel) {
		return "", "not a clean relative path", nil
	}
	var cur []string // the components below root resolved so far
	todo := strings.Split(rel, "/")
	hops := 0
	for len(todo) > 0 {
		c := todo[0]
		todo = todo[1:]
		switch c {
		case "", ".":
			continue
		case "..":
			if len(cur) == 0 {
				return "", "it leads outside the project", nil
			}
			cur = cur[:len(cur)-1]
			continue
		}
		next := path.Join(root, path.Join(cur...), c)
		kind, err := p.Lookup(next)
		if err != nil {
			return "", "", fmt.Errorf("look at %s: %w", next, err)
		}
		switch kind {
		case pathMissing:
			return "", "it does not exist", nil
		case pathLink:
			hops++
			if hops > MaxLinkHops {
				return "", "too many links", nil
			}
			if !followLinks {
				return "", "a link is on its path and a link cannot be pinned", nil
			}
			target, err := p.Readlink(next)
			if err != nil {
				return "", "", fmt.Errorf("read the link %s: %w", next, err)
			}
			if target == "" {
				return "", "it does not exist", nil
			}
			parts := strings.Split(target, "/")
			if path.IsAbs(target) {
				// An absolute link counts only when it names the project path
				// itself, component by component: the project path is the
				// Mac's path, so a link made on the Mac may name it.
				rootParts := strings.Split(strings.TrimPrefix(path.Clean(root), "/"), "/")
				parts = parts[1:]
				if len(parts) < len(rootParts) || !slices.Equal(parts[:len(rootParts)], rootParts) {
					return "", "a link leads outside the project", nil
				}
				parts = parts[len(rootParts):]
				cur = nil
			}
			todo = append(parts, todo...)
		case pathFolder:
			cur = append(cur, c)
		default:
			if len(todo) > 0 {
				// A file in the middle of the path, or with a slash after
				// it: the kernel says ENOTDIR.
				return "", "it does not exist", nil
			}
			cur = append(cur, c)
		}
	}
	if len(cur) == 0 {
		return "", "it is the project folder", nil
	}
	return path.Join(cur...), "", nil
}

// cleanRel reports whether rel is a clean relative path: not empty, not
// absolute, no empty, "." or ".." component. The message checks refuse
// anything else already; this runs as root, so it checks again.
func cleanRel(rel string) bool {
	if rel == "" || path.IsAbs(rel) || path.Clean(rel) != rel {
		return false
	}
	for _, c := range strings.Split(rel, "/") {
		if c == "" || c == "." || c == ".." {
			return false
		}
	}
	return true
}

// ancestorsOf returns the folders strictly between the root and obj, as
// paths relative to the root, shallowest first.
func ancestorsOf(obj string) []string {
	parts := strings.Split(obj, "/")
	out := make([]string, 0, len(parts)-1)
	for i := 1; i < len(parts); i++ {
		out = append(out, path.Join(parts[:i]...))
	}
	return out
}

// protection is the protected paths of one run: which entry reached which
// object, which objects are read-only now, and the two views they are bound
// in.
type protection struct {
	mu      sync.Mutex
	p       Protector
	views   []string          // the project path, then the share's workspace
	entries map[string]string // entry -> object, both relative
	active  map[string]bool   // objects bound read-only now
	skipped []notProtected
	// viewsReady is set once the views were made private; bound holds the
	// folders bound onto themselves (relative), so a later pass never binds
	// one again on top of the binds below it (desktop SSH plan, D5b).
	viewsReady bool
	bound      map[string]bool
	// scan is the scan of a run of several roots that made this protection
	// (the first root's); nil otherwise.
	scan *rootScan
}

// protectPaths protects the entries in each view (see the top of this file).
// The first view is the project path, where the entries are resolved. A
// failed mount is an error: the run must not start half protected.
func protectPaths(h Host, p Protector, views []string, entries []string) (*protection, error) {
	pr := &protection{p: p, views: views, entries: map[string]string{}, active: map[string]bool{},
		bound: map[string]bool{}}
	if err := pr.extend(h, entries); err != nil {
		return nil, err
	}
	return pr, nil
}

// extend protects further entries, as protectPaths does for the first ones. A
// view already private is not made private again, and an entry or folder
// already protected is not bound again: a new bind onto a folder would hide
// the binds below it.
func (pr *protection) extend(h Host, entries []string) error {
	pr.mu.Lock()
	defer pr.mu.Unlock()
	p, views := pr.p, pr.views
	var objs []string
	for _, e := range entries {
		// A link at or above the entry cannot be pinned (a bind mount follows
		// the link, and the agent can remove the link itself), so the entry
		// is reported, not protected (review S1).
		obj, reason, err := resolveProtected(p, views[0], e, false)
		if err != nil {
			return err
		}
		if reason != "" {
			pr.skipped = append(pr.skipped, notProtected{entry: e, reason: reason})
			continue
		}
		pr.entries[e] = obj
		if !slices.Contains(objs, obj) && !pr.active[obj] && !pr.coversActive(obj) {
			objs = append(objs, obj)
		}
		// A link inside a protected folder (a hook that links to a script in
		// the project) makes its target run: protect the target too, or
		// report it (review S1).
		for _, t := range pr.linkTargets(views[0], obj) {
			if !slices.Contains(objs, t) && !pr.active[t] && !pr.coversActive(t) {
				objs = append(objs, t)
			}
		}
	}
	if len(objs) == 0 {
		return nil
	}
	// Shallowest first, so a deeper object is bound on top of a shallower
	// one and stays visible.
	slices.SortFunc(objs, compareDepth)
	var ancestors []string
	for _, o := range objs {
		for _, a := range ancestorsOf(o) {
			if !slices.Contains(ancestors, a) && !pr.bound[a] {
				ancestors = append(ancestors, a)
			}
		}
	}
	slices.SortFunc(ancestors, compareDepth)
	for i, v := range views {
		// The project path is a mount point already (the workspace bind);
		// the workspace folder of the share is not, so it is bound onto
		// itself first: MS_PRIVATE on a folder that is not a mount point
		// fails with EINVAL (seen in the w-direct scenario).
		if !pr.viewsReady {
			if i > 0 {
				if err := h.Bind(v, v); err != nil {
					return fmt.Errorf("bind %s onto itself: %w", v, err)
				}
			}
			if err := p.MakePrivate(v); err != nil {
				return fmt.Errorf("make %s a private mount: %w", v, err)
			}
		}
		for _, a := range ancestors {
			t := path.Join(v, a)
			if err := h.Bind(t, t); err != nil {
				return fmt.Errorf("bind %s onto itself: %w", t, err)
			}
		}
		for _, o := range objs {
			t := path.Join(v, o)
			if err := p.BindReadOnly(t, t); err != nil {
				return fmt.Errorf("make %s read-only: %w", t, err)
			}
		}
	}
	pr.viewsReady = true
	for _, a := range ancestors {
		pr.bound[a] = true
	}
	for _, o := range objs {
		pr.active[o] = true
	}
	return nil
}

// forget drops every protected object and every folder bound onto itself for
// which gone says its mount is not there any more, and everything below a
// folder that is gone, and returns the entries that reached a dropped object.
// An object whose protection was lifted on purpose is not touched.
func (pr *protection) forget(gone func(rel string) bool) []string {
	pr.mu.Lock()
	defer pr.mu.Unlock()
	drop := map[string]bool{}
	for a := range pr.bound {
		if gone(a) {
			drop[a] = true
		}
	}
	for o, on := range pr.active {
		if on && gone(o) {
			drop[o] = true
		}
	}
	// What lies below a dropped folder went with it.
	for a := range drop {
		for b := range pr.bound {
			if strings.HasPrefix(b, a+"/") {
				drop[b] = true
			}
		}
		for o, on := range pr.active {
			if on && strings.HasPrefix(o, a+"/") {
				drop[o] = true
			}
		}
	}
	var entries []string
	for e, o := range pr.entries {
		if drop[o] {
			entries = append(entries, e)
			delete(pr.entries, e)
		}
	}
	for d := range drop {
		delete(pr.bound, d)
		if pr.active[d] {
			delete(pr.active, d)
		}
	}
	return entries
}

// coversActive reports whether a protected object lies below obj: a bind onto
// obj would hide it.
func (pr *protection) coversActive(obj string) bool {
	for a := range pr.active {
		if strings.HasPrefix(a, obj+"/") {
			return true
		}
	}
	return false
}

// linkTargets returns the objects that the links directly inside the
// protected folder obj reach, when they stay in the project. A link that
// cannot be resolved is added to the not-protected list. Only one level of
// the folder is read; it is not a folder or cannot be read: nothing.
func (pr *protection) linkTargets(root, obj string) []string {
	if k, err := pr.p.Lookup(path.Join(root, obj)); err != nil || k != pathFolder {
		return nil
	}
	names, err := pr.p.LinkNames(path.Join(root, obj))
	if err != nil {
		return nil
	}
	var out []string
	for _, name := range names {
		rel := path.Join(obj, name)
		t, reason, err := resolveProtected(pr.p, root, rel, true)
		if err != nil || reason != "" {
			if reason == "" {
				reason = "it cannot be read"
			}
			pr.skipped = append(pr.skipped, notProtected{entry: rel, reason: "a link inside a protected folder: " + reason})
			continue
		}
		out = append(out, t)
	}
	return out
}

// compareDepth orders paths by their number of components, then by name.
func compareDepth(a, b string) int {
	if d := strings.Count(a, "/") - strings.Count(b, "/"); d != 0 {
		return d
	}
	return strings.Compare(a, b)
}

// object returns the protected object a request's target names: an entry,
// or the object an entry reached. It is empty when target names nothing
// protected now.
func (pr *protection) object(target string) string {
	if pr == nil {
		return ""
	}
	pr.mu.Lock()
	defer pr.mu.Unlock()
	return pr.objectLocked(target)
}

func (pr *protection) objectLocked(target string) string {
	if obj, ok := pr.entries[target]; ok && pr.active[obj] {
		return obj
	}
	if pr.active[target] {
		return target
	}
	return ""
}

// fixedProtected are the paths a grant never lifts, whatever alias or case
// the request uses (review S2): they are what runs on the Mac by itself.
var fixedProtected = []string{".git/hooks", ".git/config", ".claude"}

// entryFor returns the active protected entry that target equals or lies
// under, comparing path components (not string prefixes); the longest wins.
// It is empty when target is under no active entry.
func (pr *protection) entryFor(target string) string {
	if pr == nil || !cleanRel(target) {
		return ""
	}
	pr.mu.Lock()
	defer pr.mu.Unlock()
	best := ""
	for e, obj := range pr.entries {
		if pr.active[obj] && within(target, e) && len(e) > len(best) {
			best = e
		}
	}
	return best
}

// fixed reports whether the object obj is, or lies in, a fixed path or the
// object a fixed entry reaches. Names compare without regard to case, as the
// Mac's volume does.
func (pr *protection) fixed(obj string) bool {
	if pr == nil {
		return false
	}
	pr.mu.Lock()
	defer pr.mu.Unlock()
	return pr.fixedLocked(obj)
}

func (pr *protection) fixedLocked(obj string) bool {
	lo := strings.ToLower(obj)
	for _, f := range fixedProtected {
		for _, c := range []string{f, pr.entries[f]} {
			if c != "" && within(lo, strings.ToLower(c)) {
				return true
			}
		}
	}
	return false
}

// viewState is what a failed lift needs to undo: which mounts of one view
// are on now.
type viewState struct {
	objOn   bool
	belowOn map[string]bool
}

// lift takes the read-only bind of the object target names off, in each
// view. A target that names nothing protected does nothing and is false. A
// fixed path is never lifted (an error). A protected object below it is bound
// on the lifted one, so it is taken off first and bound read-only again after;
// the folders bound onto themselves stay. The lift is all or nothing: on a
// failure every view is put back as it was (review S7), and the protection
// stays as it was.
func (pr *protection) lift(target string) (bool, error) {
	if pr == nil {
		return false, nil
	}
	pr.mu.Lock()
	defer pr.mu.Unlock()
	obj := pr.objectLocked(target)
	if obj == "" {
		return false, nil
	}
	if pr.fixedLocked(obj) {
		return false, fmt.Errorf("%s is a fixed protected path and is never lifted", obj)
	}
	var below []string
	for o := range pr.active {
		if o != obj && within(o, obj) {
			below = append(below, o)
		}
	}
	slices.SortFunc(below, compareDepth)
	states := make([]viewState, len(pr.views))
	for i := range states {
		states[i] = viewState{objOn: true, belowOn: map[string]bool{}}
		for _, o := range below {
			states[i].belowOn[o] = true
		}
	}
	var failure error
	for i, v := range pr.views {
		failure = pr.liftView(v, obj, below, &states[i])
		if failure != nil {
			// Put every view touched back, this one included.
			var errs []error
			for k := 0; k <= i; k++ {
				errs = append(errs, pr.restoreView(pr.views[k], obj, below, &states[k]))
			}
			return false, fmt.Errorf("lift the protection of %s: %w", obj, errors.Join(append([]error{failure}, errs...)...))
		}
	}
	delete(pr.active, obj)
	return true, nil
}

// liftView lifts obj in one view, stopping at the first error.
func (pr *protection) liftView(v, obj string, below []string, st *viewState) error {
	for i := len(below) - 1; i >= 0; i-- {
		if err := pr.p.Unmount(path.Join(v, below[i])); err != nil {
			return err
		}
		st.belowOn[below[i]] = false
	}
	if err := pr.p.Unmount(path.Join(v, obj)); err != nil {
		return err
	}
	st.objOn = false
	for _, o := range below {
		t := path.Join(v, o)
		if err := pr.p.BindReadOnly(t, t); err != nil {
			return err
		}
		st.belowOn[o] = true
	}
	return nil
}

// restoreView makes one view read-only again as it was before the lift. A
// mount that is on over a lifted object is taken off first, so the object's
// bind goes underneath.
func (pr *protection) restoreView(v, obj string, below []string, st *viewState) error {
	var errs []error
	if !st.objOn {
		for i := len(below) - 1; i >= 0; i-- {
			if st.belowOn[below[i]] {
				if err := pr.p.Unmount(path.Join(v, below[i])); err != nil {
					errs = append(errs, err)
					continue
				}
				st.belowOn[below[i]] = false
			}
		}
		t := path.Join(v, obj)
		if err := pr.p.BindReadOnly(t, t); err != nil {
			errs = append(errs, err)
		} else {
			st.objOn = true
		}
	}
	for _, o := range below {
		if !st.belowOn[o] {
			t := path.Join(v, o)
			if err := pr.p.BindReadOnly(t, t); err != nil {
				errs = append(errs, err)
			}
		}
	}
	return errors.Join(errs...)
}

// notProtectedLines returns the entries that were not protected, one line
// each: "not protected: <path> (<reason>)".
func (pr *protection) notProtectedLines() []string {
	if pr == nil {
		return nil
	}
	out := make([]string, 0, len(pr.skipped))
	for _, s := range pr.skipped {
		out = append(out, s.String())
	}
	return out
}
