// Package clean does the cleanup of spec 8.4 step 7 before an image is sealed.
package clean

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path"
	"path/filepath"
	"strings"
)

// Spec is silent: where the build's CA certificate is installed. The guest
// puts it in the system store under this name (task 15 uses the same name).
const BuildCAPath = "/usr/local/share/ca-certificates/aviary-build-ca.crt"

// RootGrantPath is the sudoers file the guest agent writes when the person
// allows root in a run (next version plan, stage R). RootGrantContent is its
// one fixed line. A saved image must never hold it: Clean removes it, and the
// session check refuses an image that still has it.
const (
	RootGrantPath    = "/etc/sudoers.d/aviary-run"
	RootGrantContent = AgentUser + " ALL=(ALL) NOPASSWD: ALL\n"
)

// StatePath is the guest's own state folder, deleted whole (spec 8.4 step 7).
const StatePath = "/var/lib/aviary"

// MachineIDPath is emptied so that every clone gets its own id.
const MachineIDPath = "/etc/machine-id"

// Runner runs a command.
type Runner interface {
	Run(ctx context.Context, name string, args ...string) ([]byte, error)
}

// Cleaner cleans a root file system. Root stands for "/": it is "/" in the
// guest and a temporary folder in tests.
type Cleaner struct {
	Root string
	// Runner refreshes the certificate store after the build CA is removed.
	// It may be nil.
	Runner Runner
}

// Result says what was done.
type Result struct {
	Removed []string // paths removed, as seen in the guest
}

// historyNames are the shell and tool histories, and per-run state, removed from every home.
var historyNames = []string{
	".bash_history", ".zsh_history", ".sh_history", ".history", ".python_history",
	".node_repl_history", ".lesshst", ".psql_history", ".mysql_history", ".viminfo",
	// The pre-seeded Claude Code state of a run holds a placeholder's tail. A
	// run writes it at its own start, so no image keeps one.
	".claude.json",
}

// emptyDirs are folders whose content is removed and which stay in place.
// Spec is silent: the exact lists of package caches and logs.
var emptyDirs = []string{
	"/tmp",
	"/var/tmp",
	"/var/cache/apt",
	"/var/lib/apt/lists",
	"/var/cache/debconf",
	"/root/.cache",
	"/var/log",
}

// Clean removes the build's traces. projectPath is the absolute path of the
// project on the Mac; when it is not empty and any path under it exists in the
// image, Clean returns an error, because the share is mounted there. Clean
// does every step it can and joins the errors.
func (c *Cleaner) Clean(ctx context.Context, projectPath string) (Result, error) {
	var res Result
	var errs []error
	if projectPath != "" && (!path.IsAbs(projectPath) || path.Clean(projectPath) == "/") {
		return res, fmt.Errorf("project path %q must be absolute and not the root", projectPath)
	}

	if removed, err := c.removeFile(BuildCAPath); err != nil {
		errs = append(errs, err)
	} else if removed {
		res.Removed = append(res.Removed, BuildCAPath)
		if c.Runner != nil {
			if _, err := c.Runner.Run(ctx, "update-ca-certificates", "--fresh"); err != nil {
				errs = append(errs, fmt.Errorf("update-ca-certificates: %w", err))
			}
		}
	}

	// A root grant of a run never reaches an image: the session file and
	// every grant "once" beside it (RootGrantPath + "-once-<n>").
	grants := []string{RootGrantPath}
	if entries, err := os.ReadDir(c.abs(path.Dir(RootGrantPath))); err == nil {
		for _, e := range entries {
			if strings.HasPrefix(e.Name(), path.Base(RootGrantPath)+"-once-") {
				grants = append(grants, path.Join(path.Dir(RootGrantPath), e.Name()))
			}
		}
	}
	for _, g := range grants {
		if removed, err := c.removeFile(g); err != nil {
			errs = append(errs, err)
		} else if removed {
			res.Removed = append(res.Removed, g)
		}
	}

	for _, home := range c.homes() {
		for _, n := range historyNames {
			p := path.Join(home, n)
			if removed, err := c.removeFile(p); err != nil {
				errs = append(errs, err)
			} else if removed {
				res.Removed = append(res.Removed, p)
			}
		}
	}

	for _, d := range emptyDirs {
		removed, err := c.emptyDir(d)
		res.Removed = append(res.Removed, removed...)
		if err != nil {
			errs = append(errs, err)
		}
	}

	if err := os.RemoveAll(c.abs(StatePath)); err != nil {
		errs = append(errs, err)
	} else {
		res.Removed = append(res.Removed, StatePath)
	}

	// An empty file, not a missing one: systemd then makes a new id at the boot.
	if err := os.WriteFile(c.abs(MachineIDPath), nil, 0o444); err != nil {
		if os.IsNotExist(err) {
			if err = os.MkdirAll(filepath.Dir(c.abs(MachineIDPath)), 0o755); err == nil {
				err = os.WriteFile(c.abs(MachineIDPath), nil, 0o444)
			}
		}
		if err != nil {
			errs = append(errs, err)
		}
	}

	if projectPath != "" {
		if _, err := os.Lstat(c.abs(projectPath)); err == nil {
			errs = append(errs, fmt.Errorf("the image contains %s, the project path: a step created it", projectPath))
		} else if !os.IsNotExist(err) {
			errs = append(errs, err)
		}
	}
	return res, errors.Join(errs...)
}

func (c *Cleaner) abs(guestPath string) string {
	return filepath.Join(c.Root, filepath.FromSlash(guestPath))
}

// homes lists /root and every folder in /home.
func (c *Cleaner) homes() []string {
	homes := []string{"/root"}
	entries, err := os.ReadDir(c.abs("/home"))
	if err != nil {
		return homes
	}
	for _, e := range entries {
		if e.IsDir() {
			homes = append(homes, path.Join("/home", e.Name()))
		}
	}
	return homes
}

// removeFile removes one file or link. A missing file is not an error.
func (c *Cleaner) removeFile(guestPath string) (bool, error) {
	err := os.Remove(c.abs(guestPath))
	if err == nil {
		return true, nil
	}
	if os.IsNotExist(err) {
		return false, nil
	}
	return false, err
}

// emptyDir removes everything inside a folder and keeps the folder. A folder
// that is missing or is not a real folder (a link) is left alone, so a link
// cannot lead the removal outside the image.
func (c *Cleaner) emptyDir(guestPath string) ([]string, error) {
	dir := c.abs(guestPath)
	info, err := os.Lstat(dir)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, nil
		}
		return nil, err
	}
	if !info.IsDir() {
		return nil, nil
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil, err
	}
	var removed []string
	var errs []error
	for _, e := range entries {
		if err := os.RemoveAll(filepath.Join(dir, e.Name())); err != nil {
			errs = append(errs, err)
			continue
		}
		removed = append(removed, strings.TrimSuffix(guestPath, "/")+"/"+e.Name())
	}
	return removed, errors.Join(errs...)
}
