package run

import (
	"errors"
	"fmt"
	"io/fs"
	"path"
	"slices"
	"strings"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// The places of the run VM (spec 14.5 on configureRun).
const (
	// ShareMount is where the share is mounted.
	ShareMount = "/mnt/share"
	// LocalFolders holds the empty folders bound over VM-local folders:
	// /var/lib/aviary/local/<n>.
	LocalFolders = "/var/lib/aviary/local"
	// VirtiofsType is the file system type of the share.
	VirtiofsType = "virtiofs"
)

// VMLocalDepth is how many levels below the project root a VM-local folder is
// looked for (spec 9.4).
const VMLocalDepth = 3

// Host is what the setup of a run VM needs from the kernel and the file
// system. The real one is in host_linux.go; tests use a fake.
type Host interface {
	// Mount mounts a file system.
	Mount(source, target, fstype string) error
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

// refusedMountRoots are places a project may not be mounted on, at or below,
// nor above. The host chooses the mount path; the guest does not let it hide
// the system.
var refusedMountRoots = []string{
	"/bin", "/boot", "/dev", "/etc", "/lib", "/lib64", "/proc", "/run", "/sbin", "/sys", "/usr",
	"/var/lib/aviary", ShareMount,
}

// checkMountPath refuses a mount path that would cover the system, the share,
// the guest's own state or the agent's home.
func checkMountPath(p, home string) error {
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

// within reports whether p is root or below it, by whole components.
func within(p, root string) bool {
	return p == root || strings.HasPrefix(p, strings.TrimSuffix(root, "/")+"/")
}

// localTarget is one folder to bind an empty VM-local folder over: its path
// relative to the project root, and whether the folder has to be made first.
type localTarget struct {
	rel    string
	create bool
}

// planVMLocal decides where the VM-local folders go (spec 9.4).
//
//   - Each entry of folders is a candidate; BindLocal skips one that is
//     absent or not a plain folder.
//   - An entry at the root, one name with no slash, is made when it is absent.
//     Making it is a write to the share, which the specification asks for at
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

// configure does the file system part of configureRun: the share, the project
// path, the VM-local folders. The home files come after, in Configure.
func configure(h Host, m proto.ConfigureRun, log func(string, ...any)) error {
	if err := checkMountPath(m.MountPath, m.GuestUser.Home); err != nil {
		return err
	}
	if err := h.MkdirAll(ShareMount, 0o755); err != nil {
		return fmt.Errorf("make %s: %w", ShareMount, err)
	}
	if err := h.Mount(m.ShareTag, ShareMount, VirtiofsType); err != nil {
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
		local := path.Join(LocalFolders, fmt.Sprint(n+1))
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
