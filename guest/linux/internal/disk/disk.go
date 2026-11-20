// Package disk grows the root partition and its file system when the disk is
// larger than the partition (amendment B13: the guest grows them after a clone).
package disk

import (
	"context"
	"errors"
	"fmt"
	"regexp"
	"strings"
)

// Runner runs a command and returns its combined output and its exit code.
// A non-zero exit is reported as an *ExitError so that callers can read it.
type Runner interface {
	Run(ctx context.Context, name string, args ...string) ([]byte, error)
}

// ExitError is the error a Runner returns for a command that ran and failed.
type ExitError struct {
	Code   int
	Output string
}

func (e *ExitError) Error() string {
	return fmt.Sprintf("exit status %d: %s", e.Code, strings.TrimSpace(e.Output))
}

// Result says what Grow did.
type Result struct {
	Device     string // the root partition, for example /dev/vda1
	FSType     string
	Grown      bool // the partition got larger
	Resized    bool // the file system tool ran
	Partition  int
	ParentDisk string
}

var (
	plainPart = regexp.MustCompile(`^(/dev/[a-z]+)([0-9]+)$`)
	pPart     = regexp.MustCompile(`^(/dev/(?:nvme[0-9]+n[0-9]+|mmcblk[0-9]+))p([0-9]+)$`)
)

// splitPartition splits /dev/vda1 into /dev/vda and 1.
func splitPartition(dev string) (string, int, error) {
	for _, re := range []*regexp.Regexp{pPart, plainPart} {
		if m := re.FindStringSubmatch(dev); m != nil {
			var n int
			if _, err := fmt.Sscanf(m[2], "%d", &n); err != nil {
				return "", 0, err
			}
			return m[1], n, nil
		}
	}
	return "", 0, fmt.Errorf("root device %q is not a plain partition", dev)
}

// Grow makes the root partition fill the disk, then grows the file system. It
// does nothing harmful when the disk is not larger: growpart answers NOCHANGE
// and resize2fs finds nothing to do.
func Grow(ctx context.Context, r Runner) (Result, error) {
	var res Result
	out, err := r.Run(ctx, "findmnt", "-n", "-o", "SOURCE,FSTYPE", "/")
	if err != nil {
		return res, fmt.Errorf("findmnt: %w", err)
	}
	f := strings.Fields(string(out))
	if len(f) != 2 {
		return res, fmt.Errorf("findmnt: unexpected output %q", strings.TrimSpace(string(out)))
	}
	res.Device, res.FSType = f[0], f[1]
	parent, part, err := splitPartition(res.Device)
	if err != nil {
		return res, err
	}
	res.ParentDisk, res.Partition = parent, part

	gout, err := r.Run(ctx, "growpart", parent, fmt.Sprint(part))
	switch {
	case err == nil:
		res.Grown = strings.HasPrefix(strings.TrimSpace(string(gout)), "CHANGED")
	case isNoChange(err, gout):
		// The disk is not larger. Still run the file system step: an earlier
		// boot may have grown the partition and stopped before the resize.
	default:
		return res, fmt.Errorf("growpart: %w", err)
	}

	switch res.FSType {
	case "ext4", "ext3", "ext2":
		_, err = r.Run(ctx, "resize2fs", res.Device)
	case "xfs":
		_, err = r.Run(ctx, "xfs_growfs", "/")
	default:
		return res, fmt.Errorf("cannot grow a %q file system", res.FSType)
	}
	if err != nil {
		return res, fmt.Errorf("grow file system: %w", err)
	}
	res.Resized = true
	return res, nil
}

// isNoChange recognises growpart's "NOCHANGE" answer, which comes with exit 1.
func isNoChange(err error, out []byte) bool {
	var ee *ExitError
	text := string(out)
	if errors.As(err, &ee) {
		text += ee.Output
	}
	return strings.HasPrefix(strings.TrimSpace(text), "NOCHANGE")
}
