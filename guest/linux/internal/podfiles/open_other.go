//go:build unix && !linux

package podfiles

import "golang.org/x/sys/unix"

// throughOnly is a stand-in for the tests on a Mac.
const throughOnly = unix.O_RDONLY
