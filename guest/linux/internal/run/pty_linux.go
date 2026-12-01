//go:build linux

package run

import (
	"fmt"
	"os"

	"golang.org/x/sys/unix"
)

// ptys opens pseudo-terminals through /dev/ptmx.
type ptys struct{}

func (ptys) Open(rows, columns uint16, uid, gid int) (*os.File, *os.File, error) {
	master, err := os.OpenFile("/dev/ptmx", os.O_RDWR|unix.O_NOCTTY, 0)
	if err != nil {
		return nil, nil, err
	}
	if err := control(master, func(fd int) error {
		return unix.IoctlSetPointerInt(fd, unix.TIOCSPTLCK, 0)
	}); err != nil {
		_ = master.Close()
		return nil, nil, fmt.Errorf("unlock the pty: %w", err)
	}
	var n int
	if err := control(master, func(fd int) (err error) {
		n, err = unix.IoctlGetInt(fd, unix.TIOCGPTN)
		return err
	}); err != nil {
		_ = master.Close()
		return nil, nil, fmt.Errorf("number of the pty: %w", err)
	}
	slave, err := os.OpenFile(fmt.Sprintf("/dev/pts/%d", n), os.O_RDWR|unix.O_NOCTTY, 0)
	if err != nil {
		_ = master.Close()
		return nil, nil, err
	}
	fail := func(err error) (*os.File, *os.File, error) {
		_ = master.Close()
		_ = slave.Close()
		return nil, nil, err
	}
	// The agent opens its own terminal by name (tty, ssh): it must own it.
	if err := unix.Fchown(int(slave.Fd()), uid, gid); err != nil {
		return fail(fmt.Errorf("give the pty to the agent: %w", err))
	}
	if err := unix.Fchmod(int(slave.Fd()), 0o620); err != nil {
		return fail(err)
	}
	if err := (ptys{}).Resize(master, rows, columns); err != nil {
		return fail(err)
	}
	return master, slave, nil
}

func (ptys) Resize(master *os.File, rows, columns uint16) error {
	return control(master, func(fd int) error {
		return unix.IoctlSetWinsize(fd, unix.TIOCSWINSZ, &unix.Winsize{Row: rows, Col: columns})
	})
}

// Foreground reads the foreground group of the slave through the master
// (TIOCGPGRP on a master reports the slave's).
func (ptys) Foreground(master *os.File) (int, error) {
	var pgrp int
	err := control(master, func(fd int) (err error) {
		pgrp, err = unix.IoctlGetInt(fd, unix.TIOCGPGRP)
		return err
	})
	return pgrp, err
}

// control runs f on the descriptor of the master. It does not use Fd, which
// would put the master in blocking mode and stop a close from ending a read.
func control(master *os.File, f func(fd int) error) error {
	rc, err := master.SyscallConn()
	if err != nil {
		return err
	}
	var inner error
	if err := rc.Control(func(fd uintptr) { inner = f(int(fd)) }); err != nil {
		return err
	}
	return inner
}
