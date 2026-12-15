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
// following links, and returns the object it reaches as a clean path
// relative to root with no link in it. reason is set, and obj empty, when
// the entry is not a clean relative path, leaves root, does not exist, is
// root itself or has too many links.
func resolveProtected(p Protector, root, rel string) (obj, reason string, err error) {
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
}

// protectPaths protects the entries in each view (see the top of this file).
// The first view is the project path, where the entries are resolved. A
// failed mount is an error: the run must not start half protected.
func protectPaths(h Host, p Protector, views []string, entries []string) (*protection, error) {
	pr := &protection{p: p, views: views, entries: map[string]string{}, active: map[string]bool{}}
	var objs []string
	for _, e := range entries {
		obj, reason, err := resolveProtected(p, views[0], e)
		if err != nil {
			return nil, err
		}
		if reason != "" {
			pr.skipped = append(pr.skipped, notProtected{entry: e, reason: reason})
			continue
		}
		pr.entries[e] = obj
		if !slices.Contains(objs, obj) {
			objs = append(objs, obj)
		}
	}
	if len(objs) == 0 {
		return pr, nil
	}
	// Shallowest first, so a deeper object is bound on top of a shallower
	// one and stays visible.
	slices.SortFunc(objs, compareDepth)
	var ancestors []string
	for _, o := range objs {
		for _, a := range ancestorsOf(o) {
			if !slices.Contains(ancestors, a) {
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
		if i > 0 {
			if err := h.Bind(v, v); err != nil {
				return nil, fmt.Errorf("bind %s onto itself: %w", v, err)
			}
		}
		if err := p.MakePrivate(v); err != nil {
			return nil, fmt.Errorf("make %s a private mount: %w", v, err)
		}
		for _, a := range ancestors {
			t := path.Join(v, a)
			if err := h.Bind(t, t); err != nil {
				return nil, fmt.Errorf("bind %s onto itself: %w", t, err)
			}
		}
		for _, o := range objs {
			t := path.Join(v, o)
			if err := p.BindReadOnly(t, t); err != nil {
				return nil, fmt.Errorf("make %s read-only: %w", t, err)
			}
		}
	}
	for _, o := range objs {
		pr.active[o] = true
	}
	return pr, nil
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

// lift takes the read-only bind of the object target names off, in each
// view. A target that names nothing protected does nothing and is false.
// A protected object below it is bound on the lifted one, so it is taken off
// first and bound read-only again after; the folders bound onto themselves
// stay.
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
	var below []string
	for o := range pr.active {
		if o != obj && within(o, obj) {
			below = append(below, o)
		}
	}
	slices.SortFunc(below, compareDepth)
	var errs []error
	for _, v := range pr.views {
		for i := len(below) - 1; i >= 0; i-- {
			if err := pr.p.Unmount(path.Join(v, below[i])); err != nil {
				errs = append(errs, err)
			}
		}
		if err := pr.p.Unmount(path.Join(v, obj)); err != nil {
			errs = append(errs, err)
		}
		for _, o := range below {
			t := path.Join(v, o)
			if err := pr.p.BindReadOnly(t, t); err != nil {
				errs = append(errs, err)
			}
		}
	}
	if err := errors.Join(errs...); err != nil {
		return false, fmt.Errorf("lift the protection of %s: %w", obj, err)
	}
	delete(pr.active, obj)
	return true, nil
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
