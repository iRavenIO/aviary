package run

import (
	"bytes"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// The watcher of a grant "once" (stage R re-review, R-S1). "Allow once" is
// one run of the command, not a window: the guest (root) looks at the
// process table every RootGrantPollEvery and removes the rule as soon as the
// allowed command has started. A sudo that has started the command has read
// its rules already, so removing the file then does not stop that run, and
// any later sudo finds no rule. The command counts as started when, among the
// processes that were not there at the grant:
//
//   - a process runs the command with real and effective uid 0 (sudo has
//     executed it, with or without a fork), or
//   - a process is a child of a sudo for the command (sudo forks only after
//     its rules allowed the command), or
//   - a sudo for the command that was seen has ended or now runs something
//     else (it executed the command in place).
//
// Matching errs on the side of removing: a false match only takes the grant
// away early. A command that starts and ends between two looks is not seen;
// then the front's root-release or RootGrantExpiry ends the grant.

// RootGrantPollEvery is how often the watcher of a grant "once" looks.
const RootGrantPollEvery = 100 * time.Millisecond

// RootProc is one process as the watcher sees it.
type RootProc struct {
	PID, PPID  int
	RUID, EUID uint32
	// Start is the start time from /proc/<pid>/stat; with PID it names the
	// process, so a reused pid is a new process.
	Start uint64
	Argv  []string
}

type rootProcKey struct {
	pid   int
	start uint64
}

func (p RootProc) key() rootProcKey { return rootProcKey{p.PID, p.Start} }

// runsCommand reports whether cmd is the command argv: the same words, the
// first one by its full path or by its base name (sudo may keep the name as
// it was typed).
func runsCommand(cmd, argv []string) bool {
	if len(cmd) != len(argv) || len(cmd) == 0 {
		return false
	}
	if cmd[0] != argv[0] && filepath.Base(cmd[0]) != filepath.Base(argv[0]) {
		return false
	}
	for i := 1; i < len(cmd); i++ {
		if cmd[i] != argv[i] {
			return false
		}
	}
	return true
}

// sudoFor reports whether cmd is a sudo whose last words are the command
// argv, with any options before them.
func sudoFor(cmd, argv []string) bool {
	if len(cmd) <= len(argv) || filepath.Base(cmd[0]) != "sudo" {
		return false
	}
	return runsCommand(cmd[len(cmd)-len(argv):], argv)
}

// onceWatch is the state of the watcher of one grant "once". Only the
// watcher's goroutine uses it after the grant.
type onceWatch struct {
	argv   []string
	before map[rootProcKey]bool // matching processes there at the grant
	sudos  map[rootProcKey]bool // sudos for the command seen since
}

// newOnceWatch takes the processes that already match at the grant, so they
// do not count.
func newOnceWatch(argv []string, procs []RootProc) *onceWatch {
	w := &onceWatch{argv: argv, before: map[rootProcKey]bool{}, sudos: map[rootProcKey]bool{}}
	for _, p := range procs {
		if runsCommand(p.Argv, argv) || sudoFor(p.Argv, argv) {
			w.before[p.key()] = true
		}
	}
	return w
}

// started reports whether procs show that the command has started.
func (w *onceWatch) started(procs []RootProc) bool {
	byPID := make(map[int]RootProc, len(procs))
	now := make(map[rootProcKey]RootProc, len(procs))
	for _, p := range procs {
		byPID[p.PID] = p
		now[p.key()] = p
	}
	for _, p := range procs {
		if w.before[p.key()] {
			continue
		}
		if p.RUID == 0 && p.EUID == 0 && runsCommand(p.Argv, w.argv) {
			return true
		}
		if parent, ok := byPID[p.PPID]; ok && sudoFor(parent.Argv, w.argv) && !w.before[parent.key()] {
			return true
		}
		if sudoFor(p.Argv, w.argv) {
			w.sudos[p.key()] = true
		}
	}
	for k := range w.sudos {
		if p, ok := now[k]; !ok || !sudoFor(p.Argv, w.argv) {
			return true
		}
	}
	return false
}

// readProcs lists the processes under root (normally /proc). A process that
// ends while it is read is left out.
func readProcs(root string) ([]RootProc, error) {
	entries, err := os.ReadDir(root)
	if err != nil {
		return nil, err
	}
	var procs []RootProc
	for _, e := range entries {
		pid, err := strconv.Atoi(e.Name())
		if err != nil || pid <= 0 {
			continue
		}
		if p, ok := readRootProc(filepath.Join(root, e.Name()), pid); ok {
			procs = append(procs, p)
		}
	}
	return procs, nil
}

func readRootProc(dir string, pid int) (RootProc, bool) {
	p := RootProc{PID: pid}
	status, err := os.ReadFile(filepath.Join(dir, "status"))
	if err != nil {
		return p, false
	}
	haveUID, havePPID := false, false
	for _, line := range strings.Split(string(status), "\n") {
		name, value, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		fields := strings.Fields(value)
		switch name {
		case "Uid":
			if len(fields) < 2 {
				return p, false
			}
			r, err1 := strconv.ParseUint(fields[0], 10, 32)
			e, err2 := strconv.ParseUint(fields[1], 10, 32)
			if err1 != nil || err2 != nil {
				return p, false
			}
			p.RUID, p.EUID, haveUID = uint32(r), uint32(e), true
		case "PPid":
			if len(fields) < 1 {
				return p, false
			}
			if p.PPID, err = strconv.Atoi(fields[0]); err != nil {
				return p, false
			}
			havePPID = true
		}
	}
	if !haveUID || !havePPID {
		return p, false
	}
	// The command name in stat may hold spaces and parentheses, so the
	// fields are counted after the last ')'. starttime is field 22.
	stat, err := os.ReadFile(filepath.Join(dir, "stat"))
	if err != nil {
		return p, false
	}
	i := bytes.LastIndexByte(stat, ')')
	if i < 0 {
		return p, false
	}
	rest := strings.Fields(string(stat[i+1:]))
	if len(rest) < 20 {
		return p, false
	}
	if p.Start, err = strconv.ParseUint(rest[19], 10, 64); err != nil {
		return p, false
	}
	cmdline, err := os.ReadFile(filepath.Join(dir, "cmdline"))
	if err != nil {
		return p, false
	}
	cmdline = bytes.TrimSuffix(cmdline, []byte{0})
	if len(cmdline) > 0 {
		for _, w := range bytes.Split(cmdline, []byte{0}) {
			p.Argv = append(p.Argv, string(w))
		}
	}
	return p, true
}
