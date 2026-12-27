//go:build unix

package remote

import (
	"os"
	"syscall"
)

// mapped gives the bytes of a file without a copy in memory. They are gone after end. Nobody may make the file shorter until
// then; only the daemon and this helper write in its folder.
func mapped(f *os.File, size int64) (data []byte, end func(), err error) {
	if size == 0 {
		return nil, func() {}, nil
	}
	data, err = syscall.Mmap(int(f.Fd()), 0, int(size), syscall.PROT_READ, syscall.MAP_PRIVATE)
	return data, func() { _ = syscall.Munmap(data) }, err
}
