// Package manifest collects the facts the host stores in an image manifest
// (spec 8.6): the installed packages and the files with setuid or setgid bits.
package manifest

import (
	"context"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
)

// Runner runs a command and returns its standard output.
type Runner interface {
	Run(ctx context.Context, name string, args ...string) ([]byte, error)
}

// Package is one installed package.
type Package struct {
	Name         string `json:"name"`
	Version      string `json:"version"`
	Architecture string `json:"architecture"`
}

// SpecialFile is a file with a setuid or setgid bit.
type SpecialFile struct {
	Path   string `json:"path"`
	Mode   string `json:"mode"`
	Setuid bool   `json:"setuid"`
	Setgid bool   `json:"setgid"`
}

// Manifest is what collectManifest reports.
type Manifest struct {
	Packages []Package     `json:"packages"`
	Setuid   []SpecialFile `json:"setuid"`
}

// Collector gathers a manifest. Root is the folder that stands for "/"; it is
// "/" in the guest and a temporary folder in tests.
type Collector struct {
	Root   string
	Runner Runner
	// SameDevice tells whether two files are on the same file system. The
	// default compares device numbers. Tests replace it.
	SameDevice func(root, other fs.FileInfo) bool
}

const dpkgFormat = "${Package}\t${Version}\t${Architecture}\n"

// Collect returns the packages and the setuid files.
func (c *Collector) Collect(ctx context.Context) (Manifest, error) {
	pkgs, err := c.Packages(ctx)
	if err != nil {
		return Manifest{}, err
	}
	files, err := c.SetuidFiles(ctx)
	if err != nil {
		return Manifest{}, err
	}
	return Manifest{Packages: pkgs, Setuid: files}, nil
}

// Packages lists the installed packages from dpkg-query, sorted by name.
func (c *Collector) Packages(ctx context.Context) ([]Package, error) {
	out, err := c.Runner.Run(ctx, "dpkg-query", "-W", "-f="+dpkgFormat)
	if err != nil {
		return nil, fmt.Errorf("dpkg-query: %w", err)
	}
	return ParsePackages(string(out))
}

// ParsePackages parses the output of dpkg-query with the format above.
func ParsePackages(out string) ([]Package, error) {
	pkgs := []Package{}
	for i, line := range strings.Split(out, "\n") {
		if line == "" {
			continue
		}
		f := strings.Split(line, "\t")
		if len(f) != 3 || f[0] == "" {
			return nil, fmt.Errorf("dpkg-query line %d: want 3 fields, got %q", i+1, line)
		}
		pkgs = append(pkgs, Package{Name: f[0], Version: f[1], Architecture: f[2]})
	}
	sort.Slice(pkgs, func(i, j int) bool {
		if pkgs[i].Name != pkgs[j].Name {
			return pkgs[i].Name < pkgs[j].Name
		}
		return pkgs[i].Architecture < pkgs[j].Architecture
	})
	return pkgs, nil
}

// SetuidFiles walks the root file system and returns every regular file with
// a setuid or setgid bit. It does not enter other mounts (so /proc, /sys and
// /dev are skipped) and does not follow symbolic links. Paths are reported as
// seen inside the guest, with a leading slash.
func (c *Collector) SetuidFiles(ctx context.Context) ([]SpecialFile, error) {
	same := c.SameDevice
	if same == nil {
		same = sameDevice
	}
	rootInfo, err := os.Lstat(c.Root)
	if err != nil {
		return nil, err
	}
	files := []SpecialFile{}
	walkErr := filepath.WalkDir(c.Root, func(p string, d fs.DirEntry, err error) error {
		if cerr := ctx.Err(); cerr != nil {
			return cerr
		}
		if err != nil {
			// A file that vanished or cannot be read is skipped.
			if d != nil && d.IsDir() {
				return fs.SkipDir
			}
			return nil
		}
		info, err := d.Info()
		if err != nil {
			return nil
		}
		if d.IsDir() {
			if p != c.Root && !same(rootInfo, info) {
				return fs.SkipDir
			}
			return nil
		}
		m := info.Mode()
		if !m.IsRegular() || m&(fs.ModeSetuid|fs.ModeSetgid) == 0 {
			return nil
		}
		rel, err := filepath.Rel(c.Root, p)
		if err != nil {
			return nil
		}
		files = append(files, SpecialFile{
			Path:   "/" + filepath.ToSlash(rel),
			Mode:   fmt.Sprintf("%04o", uint32(m.Perm())|specialBits(m)),
			Setuid: m&fs.ModeSetuid != 0,
			Setgid: m&fs.ModeSetgid != 0,
		})
		return nil
	})
	if walkErr != nil {
		return nil, walkErr
	}
	sort.Slice(files, func(i, j int) bool { return files[i].Path < files[j].Path })
	return files, nil
}

// specialBits returns the Unix setuid (04000) and setgid (02000) bits.
func specialBits(m fs.FileMode) uint32 {
	var b uint32
	if m&fs.ModeSetuid != 0 {
		b |= 0o4000
	}
	if m&fs.ModeSetgid != 0 {
		b |= 0o2000
	}
	return b
}
