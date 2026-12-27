package run

import (
	"bytes"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
)

// Containers off. When the run's feature switch turns
// containers off, configureRun carries containersOff. The guest then leaves
// out the user's Podman socket (Runner.Start skips the UserManager) and, at
// configure, before the agent exists, makes every container program root-only:
// owner root, mode 0700, so the agent's user can neither run nor read (copy)
// them. Nothing is restored: the VM is made for this one run.
//
// Root obtained later through an access request (a root grant) can still run
// podman and docker; the switch takes containers from the agent's user, not
// from a person who grants root.
//
// A static podman or crun the agent downloads needs the subordinate ids of
// /etc/subuid and /etc/subgid, mapped by the setuid newuidmap and newgidmap
//. So both helpers are locked too, and the agent's lines are
// removed from both files. What stays possible is a plain user namespace with
// a single-id mapping (unshare --user), which needs neither.

// ContainerPrograms are the programs of the base image (podman, podman-docker,
// docker-compose-v2) and the runtimes they call. A path that is not there is
// skipped.
var ContainerPrograms = []string{
	"/usr/bin/podman",
	"/usr/bin/docker",
	"/usr/bin/docker-compose",
	"/usr/libexec/docker/cli-plugins/docker-compose",
	"/usr/bin/podman-compose",
	"/usr/bin/crun",
	"/usr/bin/runc",
	"/usr/bin/conmon",
	"/usr/bin/newuidmap",
	"/usr/bin/newgidmap",
}

// SubordinateIDFiles are the files of subordinate id ranges.
var SubordinateIDFiles = []string{"/etc/subuid", "/etc/subgid"}

// subordinateIDMode is the mode of /etc/subuid and /etc/subgid.
const subordinateIDMode fs.FileMode = 0o644

// containerProgramMode is the mode of a locked container program.
const containerProgramMode fs.FileMode = 0o700

// ContainerFS is the part of the file system the lock uses. Stat, Chown and
// Chmod follow a symbolic link, so a link's target is locked; the paths are
// system paths only root can change, and the agent has not started yet.
type ContainerFS interface {
	Stat(path string) (fs.FileInfo, error)
	Chown(path string, uid, gid int) error
	Chmod(path string, mode fs.FileMode) error
	ReadFile(path string) ([]byte, error)
	// WriteFileAtomic replaces path with data, owned by root with mode, so a
	// reader sees the old file or the new one, never a part.
	WriteFileAtomic(path string, data []byte, mode fs.FileMode) error
}

// osContainerFS is the system's ContainerFS.
type osContainerFS struct{}

func (osContainerFS) Stat(path string) (fs.FileInfo, error)     { return os.Stat(path) }
func (osContainerFS) Chown(path string, uid, gid int) error     { return os.Chown(path, uid, gid) }
func (osContainerFS) Chmod(path string, mode fs.FileMode) error { return os.Chmod(path, mode) }
func (osContainerFS) ReadFile(path string) ([]byte, error)      { return os.ReadFile(path) }

func (osContainerFS) WriteFileAtomic(path string, data []byte, mode fs.FileMode) error {
	tmp, err := os.CreateTemp(filepath.Dir(path), "."+filepath.Base(path)+".aviary-")
	if err != nil {
		return err
	}
	name := tmp.Name()
	defer func() { _ = os.Remove(name) }() // after the rename there is nothing to remove
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Chown(0, 0); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Chmod(mode); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return os.Rename(name, path)
}

// LockContainers is the whole lock of containersOff: the programs of paths
// become root-only and the user's subordinate id ranges are removed from
// idFiles. Any failure is returned, so configureRun fails closed.
func LockContainers(fsys ContainerFS, paths, idFiles []string, user string, uid int64) error {
	if fsys == nil {
		fsys = osContainerFS{}
	}
	if err := LockContainerPrograms(fsys, paths); err != nil {
		return err
	}
	for _, f := range idFiles {
		if err := dropSubordinateIDs(fsys, f, user, uid); err != nil {
			return fmt.Errorf("containers off: %s: %w", f, err)
		}
	}
	return nil
}

// dropSubordinateIDs rewrites file without the lines of user, by name or by
// uid (the first field of "name:start:count"). Other lines stay as they are.
// A missing file is skipped; a file with no such line is left untouched.
func dropSubordinateIDs(fsys ContainerFS, file, user string, uid int64) error {
	data, err := fsys.ReadFile(file)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	id := strconv.FormatInt(uid, 10)
	lines := bytes.SplitAfter(data, []byte("\n"))
	kept := make([]byte, 0, len(data))
	dropped := false
	for _, line := range lines {
		owner, _, _ := bytes.Cut(bytes.TrimLeft(line, " \t"), []byte(":"))
		if o := string(owner); (user != "" && o == user) || o == id {
			dropped = true
			continue
		}
		kept = append(kept, line...)
	}
	if !dropped {
		return nil
	}
	return fsys.WriteFileAtomic(file, kept, subordinateIDMode)
}

// LockContainerPrograms makes each program of paths that exists owned by
// root and mode 0700. A program that is missing is skipped; any other failure
// is returned, so configureRun fails closed rather than leave a program usable.
func LockContainerPrograms(fsys ContainerFS, paths []string) error {
	if fsys == nil {
		fsys = osContainerFS{}
	}
	for _, p := range paths {
		info, err := fsys.Stat(p)
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil {
			return fmt.Errorf("containers off: %s: %w", p, err)
		}
		if info.IsDir() {
			return fmt.Errorf("containers off: %s is a folder", p)
		}
		// Owner first: chown may clear set-id bits, and the mode is set last.
		if err := fsys.Chown(p, 0, 0); err != nil {
			return fmt.Errorf("containers off: %s: %w", p, err)
		}
		if err := fsys.Chmod(p, containerProgramMode); err != nil {
			return fmt.Errorf("containers off: %s: %w", p, err)
		}
	}
	return nil
}
