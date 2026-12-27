package run

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"path"
	"slices"
	"strings"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// The places of the run VM (on configureRun).
const (
	// ShareMount is where the share is mounted.
	ShareMount = "/mnt/share"
	// LocalFolders holds the empty folders bound over VM-local folders:
	// /var/lib/aviary/local/<name>.
	LocalFolders = "/var/lib/aviary/local"
	// VirtiofsType is the file system type of the share.
	VirtiofsType = "virtiofs"
)

// VMLocalDepth is how many levels below the project root a VM-local folder is
// looked for.
const VMLocalDepth = 3

// Host is what the setup of a run VM needs from the kernel and the file
// system. The real one is in host_linux.go; tests use a fake.
type Host interface {
	// Mount mounts a file system with the flags.
	Mount(source, target, fstype string, flags MountFlags) error
	// Bind bind-mounts the folder source onto the folder target.
	Bind(source, target string) error
	// MkdirAll makes a folder and its parents, root-owned, with the mode.
	MkdirAll(p string, mode fs.FileMode) error
	// MkdirOwned makes one folder whose parent exists, owned by uid and gid.
	MkdirOwned(p string, mode fs.FileMode, uid, gid int) error
	// ReadDir lists a folder in name order. An entry's Type tells a link
	// from a folder: a link is never followed.
	ReadDir(p string) ([]fs.DirEntry, error)
	// IsDir reports whether p is a folder itself, not a link to one. A path
	// that does not exist is false with no error.
	IsDir(p string) (bool, error)
}

// MountFlags are the mount flags a Host passes on (MS_NOSUID, MS_NODEV).
type MountFlags struct {
	NoSuid bool
	NoDev  bool
}

// String is the flags as findmnt shows them.
func (f MountFlags) String() string {
	var out []string
	if f.NoSuid {
		out = append(out, "nosuid")
	}
	if f.NoDev {
		out = append(out, "nodev")
	}
	return strings.Join(out, ",")
}

// ShareFlags are the share's mount flags. The share holds files of the Mac
// that the VM sees as root:root with the Mac's modes, so a setuid bit or a
// device node from there is never honoured. A plain bind of the
// share, the workspace's, takes these flags from it. Nothing in the guest or
// the image needs a setuid file or a device node from the share.
var ShareFlags = MountFlags{NoSuid: true, NoDev: true}

// ErrSkipTarget is wrapped in the error of a VM-local target that is not a
// plain folder, or is absent: it is skipped and the run goes on.
var ErrSkipTarget = errors.New("not a plain folder")

// LocalBinder is the part of a Host that binds an empty VM-local folder over a
// folder of the project. A Host that lacks it cannot bind VM-local folders.
type LocalBinder interface {
	// BindLocal resolves rel below root without following a link at any
	// component (the folder is made first when create is set and nothing is
	// there), then makes the folder local, owned by uid and gid, and binds it
	// onto the resolved folder. A target that is a link, a file or absent gives
	// an error that wraps ErrSkipTarget; nothing is made or bound then.
	BindLocal(root, rel string, create bool, local string, uid, gid int) error
}

// VolumeBinder is the part of a Host that binds a further folder read-only. A Host that lacks it cannot bind further folders.
type VolumeBinder interface {
	// MakeMountPoint makes the folder p and its parents, root-owned, without
	// following a link at any component. A link on the way is an error.
	MakeMountPoint(p string) error
	// BindReadOnly bind-mounts the folder source onto the folder target, then
	// remounts the bind read-only with nosuid and nodev. When the remount
	// fails, the bind is taken off again before the error is returned. The
	// bind is not recursive: a mount below source is not carried over.
	BindReadOnly(source, target string) error
	// Unmount takes off the mount at target.
	Unmount(target string) error
}

// refusedMountRoots are places a folder may not be mounted on, at or below,
// nor above. The host chooses the mount path; the guest does not let it hide
// the system. The list is proto.RefusedMountRoots, which the message checks
// use too.
var refusedMountRoots = proto.RefusedMountRoots

// checkMountPath refuses a workspace mount path that would cover the system,
// the share, the guest's own state or the agent's home. A further folder has
// a stricter rule, proto.MountPathRefusal.
func checkMountPath(p, home string) error {
	p = path.Clean(p)
	if p == "/" {
		return errors.New("the mount path is the root folder")
	}
	for _, r := range append([]string{home}, refusedMountRoots...) {
		if within(p, r) || within(r, p) {
			return fmt.Errorf("the mount path %s overlaps %s", p, r)
		}
	}
	return nil
}

// bindVolumes binds each further folder of the share read-only onto its
// mount path, in order. The mount point is made as the
// workspace's is. On a failure the volumes bound so far are taken off again,
// so none is left half done, and the error names the folder.
func bindVolumes(h Host, m proto.ConfigureRun) error {
	if len(m.Volumes) == 0 {
		return nil
	}
	vb, ok := h.(VolumeBinder)
	if !ok {
		return errors.New("this guest cannot bind further folders")
	}
	// The message was checked already; these are checked again here, where
	// the mounts are made, so no mount ever covers the system.
	for i, v := range m.Volumes {
		if v.Subpath != proto.VolumeSubpath(i) {
			return fmt.Errorf("the further folder %s has the sub-folder %q", v.MountPath, v.Subpath)
		}
		if why := proto.MountPathRefusal(v.MountPath, m.GuestUser.Home); why != "" {
			return fmt.Errorf("the further folder %s %s", v.MountPath, why)
		}
		if proto.Overlaps(v.MountPath, m.MountPath) {
			return fmt.Errorf("the further folder %s overlaps the project path %s", v.MountPath, m.MountPath)
		}
		for _, o := range m.Volumes[:i] {
			if proto.Overlaps(v.MountPath, o.MountPath) {
				return fmt.Errorf("the further folders %s and %s overlap", o.MountPath, v.MountPath)
			}
		}
	}
	var bound []string
	undo := func() {
		for i := len(bound) - 1; i >= 0; i-- {
			_ = vb.Unmount(bound[i])
		}
	}
	for _, v := range m.Volumes {
		source := path.Join(ShareMount, v.Subpath)
		isDir, err := h.IsDir(source)
		if err != nil || !isDir {
			undo()
			return fmt.Errorf("the further folder %s is not a folder in the share (%s)", v.MountPath, source)
		}
		if err := vb.MakeMountPoint(v.MountPath); err != nil {
			undo()
			return fmt.Errorf("make %s: %w", v.MountPath, err)
		}
		if err := vb.BindReadOnly(source, v.MountPath); err != nil {
			undo()
			return fmt.Errorf("bind the further folder %s read-only: %w", v.MountPath, err)
		}
		bound = append(bound, v.MountPath)
	}
	// The share's volumes folder is bound read-only onto itself, last, so the
	// agent cannot change a clone through /mnt/share either. The
	// binds above are at the Mac's paths, outside the share, so no mount lies
	// below this one and its read-only flag covers the whole folder.
	volumes := path.Join(ShareMount, proto.VolumesFolder)
	if err := vb.BindReadOnly(volumes, volumes); err != nil {
		undo()
		return fmt.Errorf("make %s read-only: %w", volumes, err)
	}
	return nil
}

// within reports whether p is root or below it, by whole components of the
// cleaned paths.
func within(p, root string) bool {
	p, root = path.Clean(p), path.Clean(root)
	return p == root || root == "/" || strings.HasPrefix(p, strings.TrimSuffix(root, "/")+"/")
}

// localTarget is one folder to bind an empty VM-local folder over: its path
// relative to the project root, and whether the folder has to be made first.
type localTarget struct {
	rel    string
	create bool
}

// planVMLocal decides where the VM-local folders go.
//
//   - Each entry of folders is a candidate; BindLocal skips one that is
//     absent or not a plain folder.
//   - An entry at the root, one name with no slash, is made when it is absent.
//     Making it is a write to the share, which is wanted at
//     the root only.
//   - Every folder below the root, up to VMLocalDepth levels deep, whose name is
//     the last name of an entry, is a target. A target is not searched, and
//     a link is never followed or bound over.
//
// workspace is the folder of the share that holds the project.
func planVMLocal(h Host, workspace string, folders []string) ([]localTarget, error) {
	names := map[string]bool{}
	targets := map[string]localTarget{}
	for _, f := range folders {
		names[path.Base(f)] = true
		// Whether f is a plain folder is decided at the bind, without following
		// a link (BindLocal); here every entry is a candidate.
		targets[f] = localTarget{rel: f, create: !strings.Contains(f, "/")}
	}
	if err := discover(h, workspace, "", 1, names, targets); err != nil {
		return nil, err
	}
	out := make([]localTarget, 0, len(targets))
	for _, t := range targets {
		out = append(out, t)
	}
	slices.SortFunc(out, func(a, b localTarget) int { return strings.Compare(a.rel, b.rel) })
	// A target below another one is hidden by it: drop it. Compared by whole
	// components against every kept target.
	kept := out[:0]
	for _, t := range out {
		hidden := false
		for _, k := range kept {
			if strings.HasPrefix(t.rel, k.rel+"/") {
				hidden = true
				break
			}
		}
		if !hidden {
			kept = append(kept, t)
		}
	}
	return kept, nil
}

func discover(h Host, workspace, rel string, depth int, names map[string]bool, targets map[string]localTarget) error {
	entries, err := h.ReadDir(path.Join(workspace, rel))
	if err != nil {
		return err
	}
	for _, e := range entries {
		if !e.IsDir() { // a link or a file
			continue
		}
		sub := path.Join(rel, e.Name())
		if names[e.Name()] {
			targets[sub] = localTarget{rel: sub}
			continue
		}
		if depth < VMLocalDepth {
			if err := discover(h, workspace, sub, depth+1, names, targets); err != nil {
				return err
			}
		}
	}
	return nil
}

// localFolder is the VM-local folder of the workspace folder rel.
func localFolder(rel string) string {
	sum := sha256.Sum256([]byte(rel))
	return path.Join(LocalFolders, hex.EncodeToString(sum[:8]))
}

// configure does the file system part of configureRun: the share, the project
// path, the VM-local folders. The home files come after, in Configure.
func configure(h Host, m proto.ConfigureRun, log func(string, ...any)) error {
	_, err := setUpFiles(h, m, log)
	return err
}

// setUpFiles is configure, and returns the protected paths of a Direct mount
// run (protect.go); nil for an isolated run.
func setUpFiles(h Host, m proto.ConfigureRun, log func(string, ...any)) (*protection, error) {
	if m.FilesystemMode == proto.FilesystemModeDirect {
		return setUpDirect(h, m, log)
	}
	return nil, setUpIsolated(h, m, log)
}

// setUpDirect mounts the share and binds its workspace onto the project path,
// as an isolated run does, but binds nothing into the project: no VM-local
// folder. Then it makes the protected paths
// read-only, before the agent starts.
func setUpDirect(h Host, m proto.ConfigureRun, log func(string, ...any)) (*protection, error) {
	if err := checkMountPath(m.MountPath, m.GuestUser.Home); err != nil {
		return nil, err
	}
	if len(m.VMLocalFolders) > 0 {
		return nil, errors.New("a direct run has no VM-local folders")
	}
	if err := h.MkdirAll(ShareMount, 0o755); err != nil {
		return nil, fmt.Errorf("make %s: %w", ShareMount, err)
	}
	if err := h.Mount(m.ShareTag, ShareMount, VirtiofsType, ShareFlags); err != nil {
		return nil, fmt.Errorf("mount the share: %w", err)
	}
	if len(m.DirectRoots) > 0 {
		return setUpDirectRoots(h, m, log)
	}
	workspace := path.Join(ShareMount, m.WorkspaceSubpath)
	if err := h.MkdirAll(m.MountPath, 0o755); err != nil {
		return nil, fmt.Errorf("make %s: %w", m.MountPath, err)
	}
	if err := h.Bind(workspace, m.MountPath); err != nil {
		return nil, fmt.Errorf("bind the workspace onto %s: %w", m.MountPath, err)
	}
	if err := bindVolumes(h, m); err != nil {
		return nil, err
	}
	if len(m.ProtectedPaths) == 0 {
		return nil, nil
	}
	p, ok := h.(Protector)
	if !ok {
		return nil, errors.New("this guest cannot protect paths")
	}
	pr, err := protectPaths(h, p, []string{m.MountPath, workspace}, m.ProtectedPaths)
	if err != nil {
		return nil, err
	}
	for _, line := range pr.notProtectedLines() {
		log("%s", line)
	}
	return pr, nil
}

// setUpIsolated is the file system part of an isolated run.
func setUpIsolated(h Host, m proto.ConfigureRun, log func(string, ...any)) error {
	if err := checkMountPath(m.MountPath, m.GuestUser.Home); err != nil {
		return err
	}
	if err := h.MkdirAll(ShareMount, 0o755); err != nil {
		return fmt.Errorf("make %s: %w", ShareMount, err)
	}
	if err := h.Mount(m.ShareTag, ShareMount, VirtiofsType, ShareFlags); err != nil {
		return fmt.Errorf("mount the share: %w", err)
	}
	workspace := path.Join(ShareMount, m.WorkspaceSubpath)
	// Look for the folders before the project path is bound: the share's own
	// path is not covered by what is bound later.
	targets, err := planVMLocal(h, workspace, m.VMLocalFolders)
	if err != nil {
		return fmt.Errorf("look for VM-local folders: %w", err)
	}
	if err := h.MkdirAll(m.MountPath, 0o755); err != nil {
		return fmt.Errorf("make %s: %w", m.MountPath, err)
	}
	if err := h.Bind(workspace, m.MountPath); err != nil {
		return fmt.Errorf("bind the workspace onto %s: %w", m.MountPath, err)
	}
	if err := bindVolumes(h, m); err != nil {
		return err
	}
	if len(targets) == 0 {
		return nil
	}
	lb, ok := h.(LocalBinder)
	if !ok {
		return errors.New("this guest cannot bind VM-local folders")
	}
	if err := h.MkdirAll(LocalFolders, 0o755); err != nil {
		return fmt.Errorf("make %s: %w", LocalFolders, err)
	}
	n := 0
	for _, t := range targets {
		// Named after the folder it covers, not by its place in the list: on a
		// disk that boots again each gets its own content back.
		local := localFolder(t.rel)
		// The mount point is made in the project path, which is the share's
		// workspace, for names at the root only.
		err := lb.BindLocal(m.MountPath, t.rel, t.create, local, int(m.GuestUser.UID), int(m.GuestUser.GID))
		if errors.Is(err, ErrSkipTarget) {
			log("VM-local folder %s skipped: %v", t.rel, err)
			continue
		}
		if err != nil {
			return fmt.Errorf("bind a local folder over %s: %w", t.rel, err)
		}
		log("VM-local folder %s bound", t.rel)
		n++
	}
	return nil
}

// setUpDirectRoots is the file system part of a Direct mount run of several
// roots: each share folder root<N> is bound read-write
// onto its Mac path, in order, as the workspace is bound in setUpDirect. The
// share is mounted already. A mount path that is a link, or a folder that is
// not empty, is refused: the bind would hide what the image holds there. On a
// failure the roots bound so far are taken off again. The read-only binds of
// the protected paths are made by the scan (protectscan.go), here once, before
// the agent starts, and then on a timer. The returned protection is the first
// root's, which the access requests use.
func setUpDirectRoots(h Host, m proto.ConfigureRun, log func(string, ...any)) (*protection, error) {
	p, ok := h.(Protector)
	if !ok {
		return nil, errors.New("this guest cannot bind several Mac folders")
	}
	// The message was checked already; checked again here, where the mounts
	// are made, so no mount ever covers the system.
	if len(m.DirectRoots) > proto.MaxDirectRoots {
		return nil, errors.New("too many Mac folders")
	}
	for i, r := range m.DirectRoots {
		if r.Subpath != proto.DirectRootSubpath(i) {
			return nil, fmt.Errorf("the Mac folder %s has the sub-folder %q", r.MountPath, r.Subpath)
		}
		if path.Clean(r.MountPath) != r.MountPath || !path.IsAbs(r.MountPath) ||
			!strings.HasPrefix(r.MountPath, proto.DirectRootsBase) || len(r.MountPath) <= len(proto.DirectRootsBase) {
			return nil, fmt.Errorf("the Mac folder %s is not a clean path below /Users/", r.MountPath)
		}
		if err := checkMountPath(r.MountPath, m.GuestUser.Home); err != nil {
			return nil, err
		}
		for _, o := range m.DirectRoots[:i] {
			if proto.Overlaps(r.MountPath, o.MountPath) {
				return nil, fmt.Errorf("the Mac folders %s and %s overlap", o.MountPath, r.MountPath)
			}
		}
	}
	for _, r := range m.DirectRoots {
		if err := checkFreeMountPoint(h, p, r.MountPath); err != nil {
			return nil, err
		}
	}
	// The share and every bind of it are private mounts. Binds of one
	// virtiofs mount are peers of each other by default, and a bind or a
	// remount at one root would then reach the other roots' mounts: a grant
	// for one folder left another root read-write (seen in the VM).
	if err := p.MakePrivate(ShareMount); err != nil {
		return nil, fmt.Errorf("make %s a private mount: %w", ShareMount, err)
	}
	var bound []string
	undo := func() {
		for i := len(bound) - 1; i >= 0; i-- {
			_ = p.Unmount(bound[i])
		}
	}
	for _, r := range m.DirectRoots {
		source := path.Join(ShareMount, r.Subpath)
		isDir, err := h.IsDir(source)
		if err != nil || !isDir {
			undo()
			return nil, fmt.Errorf("the Mac folder %s is not a folder in the share (%s)", r.MountPath, source)
		}
		if err := h.MkdirAll(r.MountPath, 0o755); err != nil {
			undo()
			return nil, fmt.Errorf("make %s: %w", r.MountPath, err)
		}
		// Read-only by default: the share stays
		// read-write under /mnt/share, and a folder the person allowed is
		// bound read-write over this view below. A root that is writable
		// itself is bound read-write.
		bind := p.BindReadOnly
		if slices.Contains(r.Writable, r.MountPath) {
			bind = h.Bind
		}
		if err := bind(source, r.MountPath); err != nil {
			undo()
			return nil, fmt.Errorf("bind the Mac folder onto %s: %w", r.MountPath, err)
		}
		bound = append(bound, r.MountPath)
		if err := p.MakePrivate(r.MountPath); err != nil {
			undo()
			return nil, fmt.Errorf("make %s a private mount: %w", r.MountPath, err)
		}
		for _, w := range sortedWritable(r) {
			if w == r.MountPath {
				continue
			}
			if err := bindWritable(h, p, r, w); err != nil {
				undo()
				return nil, err
			}
			bound = append(bound, w)
			log("Mac folder %s is writable", w)
		}
	}
	var started []string
	for _, r := range m.DirectRoots {
		started = append(started, r.Writable...)
	}
	auditRoots(h, m.DirectRoots, started, log, true)
	if len(m.ProtectedPaths) == 0 {
		return nil, nil
	}
	scan, err := newRootScan(h, p, m, log)
	if err != nil {
		undo()
		return nil, err
	}
	if err := scan.pass(); err != nil {
		undo()
		return nil, err
	}
	scan.roots[0].pr.scan = scan
	return scan.roots[0].pr, nil
}

// sortedWritable returns the writable folders of root r, shallowest first.
func sortedWritable(r proto.DirectRoot) []string {
	out := slices.Clone(r.Writable)
	slices.SortFunc(out, compareDepth)
	return out
}

// bindWritable binds the share's folder for the guest folder w of root r
// read-write over the root's read-only view. w must be a clean path at or
// below the root, and every component of it must be a real folder in the share
// (a link is never followed: its target would be read in the guest, not on the
// Mac). It is the same step at the start of a run and when a person allows a
// folder later.
func bindWritable(h Host, p Protector, r proto.DirectRoot, w string) error {
	rel, ok := relBelow(r.MountPath, w)
	if !ok {
		return fmt.Errorf("the writable folder %s is not in %s", w, r.MountPath)
	}
	source := path.Join(ShareMount, r.Subpath, rel)
	cur := path.Join(ShareMount, r.Subpath)
	for _, c := range strings.Split(rel, "/") {
		if c == "" {
			continue
		}
		cur = path.Join(cur, c)
		k, err := p.Lookup(cur)
		if err != nil {
			return fmt.Errorf("look at %s: %w", cur, err)
		}
		if k != pathFolder {
			return fmt.Errorf("the writable folder %s is not a folder in the share (%s)", w, cur)
		}
	}
	if err := h.Bind(source, w); err != nil {
		return fmt.Errorf("bind %s read-write onto %s: %w", source, w, err)
	}
	if err := p.MakePrivate(w); err != nil {
		return fmt.Errorf("make %s a private mount: %w", w, err)
	}
	return nil
}

// relBelow returns w relative to root ("" for the root itself) when w is a
// clean absolute path at or below root.
func relBelow(root, w string) (string, bool) {
	if !path.IsAbs(w) || path.Clean(w) != w || !within(w, root) {
		return "", false
	}
	return strings.TrimPrefix(strings.TrimPrefix(w, root), "/"), true
}

// checkFreeMountPoint refuses a mount path that is a link, or that exists as
// a folder that is not empty (or is not a folder). A path that does not exist
// is free; its parents are made root-owned later.
func checkFreeMountPoint(h Host, p Protector, mountPath string) error {
	kind, err := p.Lookup(mountPath)
	if err != nil {
		return fmt.Errorf("look at %s: %w", mountPath, err)
	}
	switch kind {
	case pathMissing:
		return nil
	case pathFolder:
	case pathLink:
		return fmt.Errorf("the Mac folder's path %s is a link in the guest", mountPath)
	default:
		return fmt.Errorf("the Mac folder's path %s is not a folder in the guest", mountPath)
	}
	entries, err := h.ReadDir(mountPath)
	if err != nil {
		return fmt.Errorf("read %s: %w", mountPath, err)
	}
	if len(entries) > 0 {
		return fmt.Errorf("the Mac folder's path %s is a folder in the guest that is not empty", mountPath)
	}
	return nil
}
