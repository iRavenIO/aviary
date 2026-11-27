// Package rosetta mounts the Rosetta share and registers its runtime for
// x86-64 Linux binaries (spec 8.2 Rosetta row).
package rosetta

import (
	"context"
	"fmt"
	"os"
	"path"
	"path/filepath"
	"strings"
)

// Tag is the tag of the virtio file system device (spec 8.2).
const Tag = "rosetta"

// Spec is silent: the mount point and who registers the runtime. The guest
// mounts the share at the folder Apple's documentation uses and registers the
// runtime itself, by writing to the binfmt_misc register file.
const (
	MountPoint  = "/media/rosetta"
	Interpreter = MountPoint + "/rosetta"
	binfmtDir   = "/proc/sys/fs/binfmt_misc"
	binfmtName  = "rosetta"
)

// The ELF header of an x86-64 executable, and the bytes of it that matter.
// The flags are C (use the credentials of the binary) and F (open the
// interpreter at registration, so it works inside any mount namespace).
const (
	magic = `\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x3e\x00`
	mask  = `\xff\xff\xff\xff\xff\xfe\xfe\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff`
	flags = "CF"
)

// Runner runs a command.
type Runner interface {
	Run(ctx context.Context, name string, args ...string) ([]byte, error)
}

// Setup does the work. Root stands for "/".
type Setup struct {
	Root   string
	Runner Runner
}

// Result says what Setup did.
type Result struct {
	Present    bool // the VM has a device with the tag
	Mounted    bool
	Registered bool
}

func (s *Setup) abs(p string) string { return filepath.Join(s.Root, filepath.FromSlash(p)) }

// Presence is what sysfs says about the rosetta device.
type Presence int

const (
	// Absent: no virtio file system device, or every device names another
	// tag.
	Absent Presence = iota
	// Tagged: a device names the rosetta tag.
	Tagged
	// Untagged: there is a virtio file system device, but the kernel does
	// not say its tag. Linux lists the tag in sysfs from 6.9 on; the
	// kernel of Ubuntu 24.04 is 6.8 (found at approval point B3, 27
	// November 2026). Only a mount can tell then.
	Untagged
)

// Presence looks for a virtio file system device with the tag.
func (s *Setup) Presence() Presence {
	devices, _ := filepath.Glob(s.abs("/sys/bus/virtio/drivers/virtiofs/virtio*"))
	found := Absent
	for _, d := range devices {
		b, err := os.ReadFile(filepath.Join(d, "tag"))
		if err != nil {
			found = Untagged
			continue
		}
		if strings.Trim(string(b), "\x00\r\n \t") == Tag {
			return Tagged
		}
	}
	return found
}

// Run mounts the share read-only and registers the runtime. Without the
// device it does nothing and returns no error. When the kernel does not say
// the tag, a mount that fails means the device is another share, which is
// not an error either.
func (s *Setup) Run(ctx context.Context) (Result, error) {
	var res Result
	presence := s.Presence()
	if presence == Absent {
		return res, nil
	}
	mountPoint := s.abs(MountPoint)
	_, statErr := os.Stat(mountPoint)
	if err := os.MkdirAll(mountPoint, 0o755); err != nil {
		return res, err
	}
	if _, err := s.Runner.Run(ctx, "mount", "-t", "virtiofs", "-o", "ro", Tag, MountPoint); err != nil {
		if presence == Untagged {
			if statErr != nil {
				_ = os.Remove(mountPoint)
			}
			return res, nil
		}
		res.Present = true
		return res, fmt.Errorf("mount rosetta share: %w", err)
	}
	res.Present = true
	res.Mounted = true
	if _, err := os.Stat(s.abs(Interpreter)); err != nil {
		return res, fmt.Errorf("rosetta share has no runtime at %s: %w", Interpreter, err)
	}

	register := s.abs(path.Join(binfmtDir, "register"))
	if _, err := os.Stat(register); err != nil {
		// binfmt_misc is not mounted yet.
		if _, err := s.Runner.Run(ctx, "mount", "-t", "binfmt_misc", "binfmt_misc", binfmtDir); err != nil {
			return res, fmt.Errorf("mount binfmt_misc: %w", err)
		}
	}
	if _, err := os.Stat(s.abs(path.Join(binfmtDir, binfmtName))); err == nil {
		// Already registered, for example after a restart of the service.
		res.Registered = true
		return res, nil
	}
	if err := os.WriteFile(register, []byte(RegisterString()), 0o200); err != nil {
		return res, fmt.Errorf("register rosetta: %w", err)
	}
	res.Registered = true
	return res, nil
}

// RegisterString is the line written to the binfmt_misc register file.
func RegisterString() string {
	return ":" + binfmtName + ":M::" + magic + ":" + mask + ":" + Interpreter + ":" + flags
}
