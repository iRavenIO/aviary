//go:build !linux

package confine

import (
	"fmt"
	"runtime"
)

// Supported always fails here: only Linux has the filter.
func Supported() error {
	return fmt.Errorf("%w: system %s", ErrUnsupported, runtime.GOOS)
}

// Apply always fails here. On a Mac the daemon closes a helper in with a
// sandbox profile instead.
func Apply(Helper) error { return Supported() }
