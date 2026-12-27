package run

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strconv"
	"syscall"
)

// Cred is the identity the agent runs as.
type Cred struct {
	UID, GID uint32
	// Groups are the supplementary groups, the primary group included.
	Groups []uint32
}

// Spec describes the agent process.
type Spec struct {
	// Path is the program; Argv[0] is the name it is called by.
	Path string
	Argv []string
	Dir  string
	// Env is the whole environment; nothing is inherited.
	Env                   []string
	Stdin, Stdout, Stderr *os.File
	Cred                  *Cred
	Setctty               bool
	Ctty                  int // the child's descriptor (0, 1 or 2) that is the terminal
}

// ExitStatus is how a process ended: Code for an exit, Signal for a signal
// (Code is then 0).
type ExitStatus struct {
	Code   int
	Signal int
}

// Process is a started agent.
type Process interface {
	Pid() int
	Wait() (ExitStatus, error)
}

// Spawner starts the agent. It is an interface so tests can run what they
// like without the user switch.
type Spawner interface {
	Start(Spec) (Process, error)
}

// ExecSpawner starts a program with os/exec in a new session. The child
// inherits the descriptors 0, 1 and 2 of the Spec and nothing else: every
// other descriptor of this process is marked close-on-exec first.
type ExecSpawner struct{}

type execProcess struct{ cmd *exec.Cmd }

// Start implements Spawner.
func (ExecSpawner) Start(s Spec) (Process, error) {
	if s.Path == "" || len(s.Argv) == 0 {
		return nil, errors.New("no program")
	}
	// Go opens its own descriptors close-on-exec, but a descriptor this
	// process inherited, or any later code that forgot, would reach the
	// agent. The vsock connections of the control channel are among the
	// descriptors the agent must never hold.
	if err := CloseOnExecAll(fdDirectory); err != nil {
		return nil, fmt.Errorf("mark descriptors close-on-exec: %w", err)
	}
	attr := &syscall.SysProcAttr{Setsid: true}
	if s.Setctty {
		attr.Setctty = true
		attr.Ctty = s.Ctty
	}
	if s.Cred != nil {
		attr.Credential = &syscall.Credential{Uid: s.Cred.UID, Gid: s.Cred.GID, Groups: s.Cred.Groups}
	}
	cmd := &exec.Cmd{
		Path:        s.Path,
		Args:        s.Argv,
		Env:         s.Env,
		Dir:         s.Dir,
		Stdin:       s.Stdin,
		Stdout:      s.Stdout,
		Stderr:      s.Stderr,
		SysProcAttr: attr,
	}
	if cmd.Env == nil {
		cmd.Env = []string{}
	}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	return &execProcess{cmd: cmd}, nil
}

func (p *execProcess) Pid() int { return p.cmd.Process.Pid }

func (p *execProcess) Wait() (ExitStatus, error) {
	err := p.cmd.Wait()
	st := p.cmd.ProcessState
	if st == nil {
		return ExitStatus{}, err
	}
	var exitErr *exec.ExitError
	if err != nil && !errors.As(err, &exitErr) {
		return ExitStatus{}, err
	}
	if ws, ok := st.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
		return ExitStatus{Signal: int(ws.Signal())}, nil
	}
	return ExitStatus{Code: st.ExitCode()}, nil
}

// CloseOnExecAll marks every open descriptor from 3 up, as listed in the
// folder fdDir (/proc/self/fd), close-on-exec.
func CloseOnExecAll(fdDir string) error {
	entries, err := os.ReadDir(fdDir)
	if err != nil {
		return err
	}
	for _, e := range entries {
		fd, err := strconv.Atoi(e.Name())
		if err != nil || fd < 3 {
			continue
		}
		// A descriptor that closed in the meantime, such as the one ReadDir
		// itself used, is not an error.
		syscall.CloseOnExec(fd)
	}
	return nil
}
