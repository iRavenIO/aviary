//go:build unix

package run

import (
	"errors"
	"fmt"
	"os"
	"strings"

	"golang.org/x/sys/unix"
)

// openFolderBeneath opens the folder rel below the folder root and follows no
// link at any component: each component is opened with O_NOFOLLOW from the
// descriptor of the one before. With create set, the last component is made
// first (mkdirat), and a name that already exists there is not an error here.
//
// rel is a clean relative path. A component that is a link, a file or absent
// gives an error that wraps ErrSkipTarget. The result is checked with fstat to
// be a folder.
func openFolderBeneath(root, rel string, create bool) (*os.File, error) {
	return openBeneath(root, rel, create, false)
}

// makeFoldersBeneath is openFolderBeneath that makes every missing component
// of rel, not only the last, with mode 0755. A link at any component is still
// an error that wraps ErrSkipTarget.
func makeFoldersBeneath(root, rel string) (*os.File, error) {
	return openBeneath(root, rel, true, true)
}

func openBeneath(root, rel string, create, createAll bool) (*os.File, error) {
	comps := strings.Split(rel, "/")
	for _, c := range comps {
		if c == "" || c == "." || c == ".." {
			return nil, fmt.Errorf("the VM-local path %q is not clean", rel)
		}
	}
	const flags = unix.O_RDONLY | unix.O_DIRECTORY | unix.O_NOFOLLOW | unix.O_CLOEXEC
	fd, err := unix.Open(root, flags, 0)
	if err != nil {
		return nil, fmt.Errorf("open %s: %w", root, err)
	}
	for i, c := range comps {
		if create && (createAll || i == len(comps)-1) {
			if err := unix.Mkdirat(fd, c, 0o755); err != nil && !errors.Is(err, unix.EEXIST) {
				_ = unix.Close(fd)
				return nil, fmt.Errorf("make %s: %w", rel, err)
			}
		}
		next, err := unix.Openat(fd, c, flags, 0)
		_ = unix.Close(fd)
		if err != nil {
			if errors.Is(err, unix.ENOENT) || errors.Is(err, unix.ENOTDIR) ||
				errors.Is(err, unix.ELOOP) || errors.Is(err, unix.EMLINK) {
				return nil, fmt.Errorf("%w: %s (%v)", ErrSkipTarget, rel, err)
			}
			return nil, fmt.Errorf("open %s: %w", rel, err)
		}
		fd = next
	}
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		_ = unix.Close(fd)
		return nil, err
	}
	if st.Mode&unix.S_IFMT != unix.S_IFDIR {
		_ = unix.Close(fd)
		return nil, fmt.Errorf("%w: %s is not a folder", ErrSkipTarget, rel)
	}
	return os.NewFile(uintptr(fd), rel), nil
}
