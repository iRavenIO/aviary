package pod

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"syscall"
)

// closeFolders takes the folders of root in which everybody may write out of everybody's hands: /run, and all below /etc.
// The cluster makes them like that. It comes before the first program, so nobody can have put anything there.
func closeFolders(root string) error {
	shut := func(path string, entry fs.DirEntry) error {
		info, err := entry.Info()
		if err != nil || !info.IsDir() || info.Mode().Perm()&0o022 == 0 {
			return err
		}
		// A folder of an image that cannot be written is closed already.
		if err := os.Chmod(path, 0o755); err != nil && !errors.Is(err, syscall.EROFS) {
			return fmt.Errorf("the folder %s stays open: %w", path, err)
		}
		return nil
	}
	run := filepath.Join(root, "run")
	info, err := os.Lstat(run)
	if err != nil {
		return err
	}
	if err := shut(run, fs.FileInfoToDirEntry(info)); err != nil {
		return err
	}
	return filepath.WalkDir(filepath.Join(root, "etc"), func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		return shut(path, entry)
	})
}
