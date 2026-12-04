//go:build !linux

package run

import "syscall"

// hangUpSession has no /proc to find the session's members on this system.
// The guest is Linux; here the SIGHUP to the shell's process group and the
// SIGKILL of the session after ShellHangupWait remain.
func hangUpSession(int) {}

// signalMember signals pid. This system has no pidfd; the guest is Linux.
func signalMember(_ string, pid, _ int, sig syscall.Signal) error {
	return syscall.Kill(pid, sig)
}
