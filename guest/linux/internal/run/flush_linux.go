//go:build linux

package run

import (
	"bufio"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// procFlush is the real FlushOps: /proc, kill and syncfs.
type procFlush struct{ dir string }

func systemFlushOps() FlushOps { return procFlush{dir: "/proc"} }

// Processes gives every process but process 1.
func Processes() ([]ProcInfo, error) { return procFlush{dir: "/proc"}.Processes() }

// Processes implements FlushOps. A process that ends during the scan is left
// out.
func (p procFlush) Processes() ([]ProcInfo, error) {
	entries, err := os.ReadDir(p.dir)
	if err != nil {
		return nil, err
	}
	var out []ProcInfo
	for _, e := range entries {
		pid, err := strconv.Atoi(e.Name())
		if err != nil || pid <= 1 {
			continue
		}
		info, ok := readProc(filepath.Join(p.dir, e.Name()))
		if !ok {
			continue
		}
		info.Pid = pid
		out = append(out, info)
	}
	return out, nil
}

// readProc reads the state, process group, session and start time from stat
// and the real user id from status.
func readProc(dir string) (ProcInfo, bool) {
	b, err := os.ReadFile(filepath.Join(dir, "stat"))
	if err != nil {
		return ProcInfo{}, false
	}
	st, ok := parseStat(string(b))
	if !ok {
		return ProcInfo{}, false
	}
	f, err := os.Open(filepath.Join(dir, "status"))
	if err != nil {
		return ProcInfo{}, false
	}
	defer func() { _ = f.Close() }()
	s := bufio.NewScanner(f)
	for s.Scan() {
		rest, found := strings.CutPrefix(s.Text(), "Uid:")
		if !found {
			continue
		}
		fields := strings.Fields(rest)
		if len(fields) == 0 {
			return ProcInfo{}, false
		}
		uid, err := strconv.Atoi(fields[0])
		if err != nil {
			return ProcInfo{}, false
		}
		return ProcInfo{Pgrp: st.Pgrp, Session: st.Session, UID: uid, State: st.State, Start: st.Start}, true
	}
	return ProcInfo{}, false
}

// StartTime implements FlushOps.
func (p procFlush) StartTime(pid int) (uint64, error) {
	b, err := os.ReadFile(filepath.Join(p.dir, strconv.Itoa(pid), "stat"))
	if err != nil {
		return 0, err
	}
	st, ok := parseStat(string(b))
	if !ok {
		return 0, unix.ESRCH
	}
	return st.Start, nil
}

// Now implements FlushOps.
func (procFlush) Now() time.Time { return time.Now() }

// Stop implements FlushOps.
func (procFlush) Stop(pid int) error {
	if pid <= 1 || pid == os.Getpid() {
		return unix.EPERM
	}
	return unix.Kill(pid, unix.SIGSTOP)
}

// Syncfs implements FlushOps.
func (procFlush) Syncfs(p string) error {
	fd, err := unix.Open(p, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return err
	}
	defer func() { _ = unix.Close(fd) }()
	return unix.Syncfs(fd)
}
