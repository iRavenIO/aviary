//go:build linux

package run

import (
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"syscall"

	"golang.org/x/sys/unix"
)

// hangUpSession sends SIGHUP to every process of the session sid, found in
// /proc: a background job of the shell in another process group gets it too.
// It never signals its own process.
func hangUpSession(sid int) {
	if sid <= 1 {
		return
	}
	pids, err := sessionMembers("/proc", sid)
	if err != nil {
		return
	}
	for _, pid := range withoutPid(pids, os.Getpid()) {
		_ = signalMember("/proc", pid, sid, syscall.SIGHUP)
	}
}

// signalMember signals pid only while it is still a member of session sid.
// A pidfd holds the process, so a pid that ended and was reused after the
// /proc listing is never signalled: the check reads the stat of the process
// the pidfd holds, and the signal goes through the pidfd.
func signalMember(dir string, pid, sid int, sig syscall.Signal) error {
	fd, err := unix.PidfdOpen(pid, 0)
	if errors.Is(err, unix.ESRCH) {
		return nil
	}
	if err != nil {
		return err
	}
	defer func() { _ = unix.Close(fd) }()
	b, err := os.ReadFile(filepath.Join(dir, strconv.Itoa(pid), "stat"))
	if err != nil {
		return nil // the process ended
	}
	if s, ok := statSession(string(b)); !ok || s != sid {
		return nil
	}
	if err := unix.PidfdSendSignal(fd, sig, nil, 0); err != nil && !errors.Is(err, unix.ESRCH) {
		return err
	}
	return nil
}

// WaitExited waits until the process ended and leaves it a zombie: its pid,
// process group and session id stay taken until Wait collects it.
func (p *execProcess) WaitExited() error {
	for {
		var info unix.Siginfo
		err := unix.Waitid(unix.P_PID, p.cmd.Process.Pid, &info, unix.WEXITED|unix.WNOWAIT, nil)
		if !errors.Is(err, unix.EINTR) {
			return err
		}
	}
}
