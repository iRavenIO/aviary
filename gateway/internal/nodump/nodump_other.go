//go:build !linux

package nodump

import (
	"fmt"
	"syscall"
)

// Set turns core files off. A keeper pod is Linux; this is what the
// tests use elsewhere.
func Set() error {
	if err := syscall.Setrlimit(syscall.RLIMIT_CORE, &syscall.Rlimit{}); err != nil {
		return fmt.Errorf("core files off: %w", err)
	}
	return nil
}
