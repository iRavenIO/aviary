//go:build linux

package run

import (
	"errors"
	"io/fs"
	"os"
	"syscall"
)

// Lookup implements Protector with Lstat: a link at p is not followed.
func (osHost) Lookup(p string) (pathKind, error) {
	st, err := os.Lstat(p)
	switch {
	case errors.Is(err, fs.ErrNotExist), errors.Is(err, syscall.ENOTDIR):
		return pathMissing, nil
	case err != nil:
		return pathMissing, err
	case st.Mode()&fs.ModeSymlink != 0:
		return pathLink, nil
	case st.IsDir():
		return pathFolder, nil
	default:
		return pathOther, nil
	}
}

// LinkNames implements Protector.
func (osHost) LinkNames(p string) ([]string, error) {
	list, err := os.ReadDir(p)
	if err != nil {
		return nil, err
	}
	var out []string
	for _, de := range list {
		if de.Type()&fs.ModeSymlink != 0 {
			out = append(out, de.Name())
		}
	}
	return out, nil
}

// Readlink implements Protector.
func (osHost) Readlink(p string) (string, error) { return os.Readlink(p) }

// MakePrivate implements Protector: MS_PRIVATE on the mount at p only, not
// on the mounts below it.
func (osHost) MakePrivate(p string) error {
	return syscall.Mount("", p, "", syscall.MS_PRIVATE, "")
}
