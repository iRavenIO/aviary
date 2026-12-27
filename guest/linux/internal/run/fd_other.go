//go:build !linux

package run

// fdDirectory lists this process's open descriptors. Only the tests on a
// development machine use it; the guest is Linux.
const fdDirectory = "/dev/fd"
