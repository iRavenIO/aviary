//go:build !linux

package main

import (
	"fmt"
	"syscall"
)

// keepOutOfDumps turns core files off. A keeper pod is Linux; this is what the
// tests use elsewhere.
func keepOutOfDumps() error {
	if err := syscall.Setrlimit(syscall.RLIMIT_CORE, &syscall.Rlimit{}); err != nil {
		return fmt.Errorf("core files off: %w", err)
	}
	return nil
}
