package run

import (
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// The flush of a checkpoint. Right
// before the host takes the final checkpoint of a run it sends flush. The
// guest stops what is left of the run's processes with SIGSTOP, so no file is
// caught half-written, then calls syncfs on the share and on the VM's own disk,
// and answers flushed.
// It never thaws: the host stops the VM after the checkpoint.

// flushTimeLimit bounds the freeze. The freeze repeats the process list and
// SIGSTOP until one full round finds no process of the run that still runs. A
// program that forks without end never gives a quiet round; at the limit the
// flush fails, so the host records an incomplete checkpoint. The
// host waits 5 seconds for the answer, so the limit leaves room for syncfs.
const flushTimeLimit = 2 * time.Second

// flushAnswerLimit is when the flush answers at the latest, counted from its
// start, with the sync of the VM's own disk done or not. It stays below the
// host's 5 seconds, so a slow disk never costs the answer.
const flushAnswerLimit = 4 * time.Second

// ProcInfo is one process as the flush sees it.
type ProcInfo struct {
	Pid     int
	Pgrp    int
	Session int
	// UID is the real user id.
	UID int
	// State is the state letter of /proc/<pid>/stat: R, S, D, T, t, Z, ...
	State byte
	// Start is the start time of /proc/<pid>/stat, in clock ticks after boot.
	// With Pid it names one process: a reused number has another start time.
	Start uint64
}

// FlushOps is what the flush needs from the kernel. The real one is in
// flush_linux.go; tests use a fake.
type FlushOps interface {
	// Processes lists the processes of the system.
	Processes() ([]ProcInfo, error)
	// StartTime reads the start time of the process pid now. It fails when
	// the process is gone.
	StartTime(pid int) (uint64, error)
	// Stop sends SIGSTOP to one process.
	Stop(pid int) error
	// Syncfs opens the folder p without following a link and calls syncfs on
	// its file system.
	Syncfs(p string) error
	// Now is the clock of the time limit.
	Now() time.Time
}

// Flush is the work of the control channel's flush. It is refused, with an
// error that wraps ErrRefused, until configureRun has worked. Otherwise it
// answers: frozen counts the processes this call sent SIGSTOP to, and synced
// is false when syncfs failed on the share or on the VM's own disk (root and
// the home folder), or when the disk took too long. When the time limit ends the freeze while a
// process of the run still runs, the share is still synced but Flush returns
// an error, so the host sees a failed flush and marks the checkpoint
// incomplete. A second flush stops what is left again and syncs again; that
// does no harm.
func (r *Runner) Flush(m proto.Flush) (proto.Flushed, error) {
	// The decoder validated m; this code runs as root, so it checks again.
	if err := m.Validate(); err != nil {
		return proto.Flushed{}, fmt.Errorf("%w: %v", ErrRefused, err)
	}
	r.mu.Lock()
	st, pgid, uid, home := r.st, r.pgid, int(r.conf.GuestUser.UID), r.conf.GuestUser.Home
	r.mu.Unlock()
	if st < stateConfigured {
		return proto.Flushed{}, fmt.Errorf("%w: no run is configured", ErrRefused)
	}
	// No shell runs while the run's processes are frozen, and none starts
	// after.
	r.endShells()
	// No forwarded connection either.
	r.endForwards()
	ops := r.cfg.Flush
	if ops == nil {
		return proto.Flushed{Token: m.Token}, nil
	}
	start := ops.Now()
	frozen, running := freeze(ops, pgid, uid, os.Getpid(), r.cfg.Log)
	synced := true
	if err := ops.Syncfs(ShareMount); err != nil {
		synced = false
		r.cfg.Log("flush: syncfs on %s failed: %v", ShareMount, err)
	}
	// The host pauses the VM next and then ends it without a shutdown, so what
	// is only in the guest's memory is lost. The share comes first: it holds
	// the work.
	if err := syncDisk(ops, []string{"/", home}, start.Add(flushAnswerLimit)); err != nil {
		synced = false
		r.cfg.Log("flush: the VM's disk was not synced: %v", err)
	}
	if running > 0 {
		r.cfg.Log("flush: %d processes stopped, %d still run after %s", frozen, running, flushTimeLimit)
		return proto.Flushed{}, fmt.Errorf("flush: %d processes of the run still run after %s", running, flushTimeLimit)
	}
	r.cfg.Log("flush: %d processes stopped, share and disk synced: %t", frozen, synced)
	return proto.Flushed{Token: m.Token, Frozen: int64(min(int64(frozen), proto.FrozenMax)), Synced: synced}, nil
}

// syncDisk syncs the file systems that hold paths and waits until deadline at
// the longest. A sync that hangs is left behind: the VM ends right after.
func syncDisk(ops FlushOps, paths []string, deadline time.Time) error {
	left := deadline.Sub(ops.Now())
	if left <= 0 {
		return errors.New("no time was left")
	}
	done := make(chan error, 1)
	go func() {
		var failed error
		for _, p := range paths {
			if err := ops.Syncfs(p); err != nil {
				failed = errors.Join(failed, fmt.Errorf("syncfs on %s: %w", p, err))
			}
		}
		done <- failed
	}()
	late := time.NewTimer(left)
	defer late.Stop()
	select {
	case err := <-done:
		return err
	case <-late.C:
		return fmt.Errorf("it took longer than %s", left)
	}
}

// procKey names one process: a pid and its start time.
type procKey struct {
	pid   int
	start uint64
}

// freeze stops every process of the run. It returns how many processes it
// sent SIGSTOP to, and how many processes of the run it found still running
// in the last round when the time limit ended the loop (0 when a round was
// quiet). A process of the run is one in the agent's process group or session
// (pgid, which is the agent's pid while it runs, and 0 once it was collected),
// or one that runs as the run's user (uid): a process that left the agent's
// session with setsid is still found. PID 1 and self, this process, are never
// stopped.
//
// Each round lists the processes and stops each one of the run that is not
// in a stopped or dead state. A process that forked during a round is found
// by the next one; a stopped process cannot fork. A round that finds nothing
// to stop ends the loop. A process this call already stopped that shows as
// running again (the signal is not yet delivered, or a sibling sent SIGCONT
// before it was stopped itself) is stopped again and keeps the loop going.
//
// A listing failure ends the loop as before: the freeze cannot be checked,
// and the flush answers with what it stopped.
func freeze(ops FlushOps, pgid, uid, self int, log func(string, ...any)) (stopped, running int) {
	deadline := ops.Now().Add(flushTimeLimit)
	sent := map[procKey]bool{}
	gone := map[procKey]bool{}
	for {
		procs, err := ops.Processes()
		if err != nil {
			log("flush: listing the processes failed: %v", err)
			return len(sent), 0
		}
		found := 0
		for _, p := range procs {
			k := procKey{p.Pid, p.Start}
			if p.Pid <= 1 || p.Pid == self || gone[k] || !ofRun(p, pgid, uid) || notRunning(p.State) {
				continue
			}
			// The process was listed a moment ago; its number may have been
			// freed and given to another process since, perhaps one of root.
			// Reading the start time again right before the signal narrows
			// that window. It does not close it: the number can still be
			// reused between this read and kill. A pidfd would close it.
			start, err := ops.StartTime(p.Pid)
			if err != nil {
				gone[k] = true
				continue
			}
			if start != p.Start {
				// Another process has the number now. The next round lists it
				// and decides about it afresh.
				found++
				continue
			}
			if err := ops.Stop(p.Pid); err != nil {
				if errors.Is(err, syscall.ESRCH) {
					// The process ended: it writes no more.
					gone[k] = true
					continue
				}
				// It cannot be signalled; it may still run.
				found++
				continue
			}
			found++
			sent[k] = true
		}
		if found == 0 {
			return len(sent), 0
		}
		if !ops.Now().Before(deadline) {
			return len(sent), found
		}
	}
}

// notRunning reports whether a process in state s can neither run nor fork:
// stopped (T), stopped by a tracer (t), a zombie (Z) or dead (X, x).
func notRunning(s byte) bool {
	switch s {
	case 'T', 't', 'Z', 'X', 'x':
		return true
	}
	return false
}

// procStat is what the flush reads from a /proc/<pid>/stat line.
type procStat struct {
	State   byte
	Pgrp    int
	Session int
	Start   uint64
}

// parseStat reads a /proc/<pid>/stat line: "pid (comm) state ppid pgrp
// session ...", with the start time as field 22. The name may hold spaces and
// brackets, so the fields start after the last closing bracket.
func parseStat(line string) (procStat, bool) {
	i := strings.LastIndexByte(line, ')')
	if i < 0 {
		return procStat{}, false
	}
	f := strings.Fields(line[i+1:])
	// f[0] is field 3 (state), so field 22 (starttime) is f[19].
	if len(f) < 20 || len(f[0]) != 1 {
		return procStat{}, false
	}
	g, err1 := strconv.Atoi(f[2])
	s, err2 := strconv.Atoi(f[3])
	start, err3 := strconv.ParseUint(f[19], 10, 64)
	if err1 != nil || err2 != nil || err3 != nil {
		return procStat{}, false
	}
	return procStat{State: f[0][0], Pgrp: g, Session: s, Start: start}, true
}

func ofRun(p ProcInfo, pgid, uid int) bool {
	if pgid > 1 && (p.Pgrp == pgid || p.Session == pgid) {
		return true
	}
	// Root is never the run's user (UserIDMin is 1); the check keeps it so.
	return uid >= 1 && p.UID == uid
}
