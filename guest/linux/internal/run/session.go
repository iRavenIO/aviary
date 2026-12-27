package run

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
)

// SessionKiller kills every process of a session. The real one scans /proc.
type SessionKiller interface {
	KillSession(sid int) error
}

// ProcSessions kills the processes whose session id is sid, found by scanning
// Dir (/proc). A process that forks while the scan runs is found by the next
// round.
type ProcSessions struct{ Dir string }

// KillSession implements SessionKiller. It never kills its own process.
func (p ProcSessions) KillSession(sid int) error {
	if sid <= 1 {
		return nil
	}
	var first error
	for round := 0; round < 5; round++ {
		pids, err := sessionMembers(p.Dir, sid)
		if err != nil {
			return err
		}
		pids = withoutPid(pids, os.Getpid())
		if len(pids) == 0 {
			return first
		}
		for _, pid := range pids {
			if err := signalMember(p.Dir, pid, sid, syscall.SIGKILL); err != nil && err != syscall.ESRCH && first == nil {
				first = err
			}
		}
	}
	return first
}

func withoutPid(pids []int, pid int) []int {
	out := pids[:0]
	for _, p := range pids {
		if p != pid {
			out = append(out, p)
		}
	}
	return out
}

// sessionMembers lists the pids in dir whose stat says session sid.
func sessionMembers(dir string, sid int) ([]int, error) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil, err
	}
	var out []int
	for _, e := range entries {
		pid, err := strconv.Atoi(e.Name())
		if err != nil || pid <= 1 {
			continue
		}
		b, err := os.ReadFile(filepath.Join(dir, e.Name(), "stat"))
		if err != nil {
			continue // the process ended
		}
		if s, ok := statSession(string(b)); ok && s == sid {
			out = append(out, pid)
		}
	}
	return out, nil
}

// statSession reads the session id from a /proc/<pid>/stat line:
// "pid (comm) state ppid pgrp session ...". The name may hold spaces and
// brackets, so the fields start after the last closing bracket.
func statSession(line string) (int, bool) {
	i := strings.LastIndexByte(line, ')')
	if i < 0 {
		return 0, false
	}
	f := strings.Fields(line[i+1:])
	if len(f) < 4 {
		return 0, false
	}
	s, err := strconv.Atoi(f[3])
	return s, err == nil
}
