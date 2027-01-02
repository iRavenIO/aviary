// Package nodump keeps the memory of a helper with a key out of every file and every other process.
package nodump

import (
	"fmt"

	"golang.org/x/sys/unix"
)

// Set turns core files off and marks the process as not dumpable, so
// no key that it reads later is written to the node's disk, and no other process
// of its user reads its memory. It holds for every thread.
func Set() error {
	if err := unix.Setrlimit(unix.RLIMIT_CORE, &unix.Rlimit{}); err != nil {
		return fmt.Errorf("core files off: %w", err)
	}
	if err := unix.Prctl(unix.PR_SET_DUMPABLE, 0, 0, 0, 0); err != nil {
		return fmt.Errorf("not dumpable: %w", err)
	}
	return nil
}
