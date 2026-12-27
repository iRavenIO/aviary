//go:build unix

package manifest

import (
	"io/fs"
	"syscall"
)

// sameDevice compares the device numbers of two files.
func sameDevice(a, b fs.FileInfo) bool {
	sa, ok1 := a.Sys().(*syscall.Stat_t)
	sb, ok2 := b.Sys().(*syscall.Stat_t)
	if !ok1 || !ok2 {
		return true
	}
	return uint64(sa.Dev) == uint64(sb.Dev) //nolint:unconvert // the type differs between systems
}
