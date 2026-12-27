// Package run is the run VM's part of the guest: it
// mounts the share, binds the project path and the VM-local folders, writes
// the agent's home files, starts the agent as the unprivileged guest user and
// relays its terminal on port 1021.
//
// This code runs as root and starts a program that is not trusted. Three
// rules hold it together:
//
//   - The agent inherits the descriptors 0, 1 and 2 and no other. Every
//     descriptor of the guest agent, the vsock connections of the control
//     channel among them, is close-on-exec (process.go).
//   - Paths the host chooses for the home never leave the home (homefiles.go).
//   - Nothing on the share is changed in owner or mode.
//
// Everything that touches the kernel is behind an interface (Host, Terminals,
// Spawner), with the Linux implementations in files with a linux build tag.
package run

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"sync"
	"syscall"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/agentform"
	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
	"github.com/iRavenIO/aviary/guest/linux/internal/sshgate"
)

// Limits and waits. Nothing else settles all of them.
const (
	// HeldOutputBytes is how much output waits for the host's terminal
	// connection. Beyond it the agent blocks on its own write.
	HeldOutputBytes = 1 << 20
	// InputQueueBytes is how much input waits for the agent to read it.
	InputQueueBytes = 1 << 20
	// DrainWait is how long after the agent's exit its output is still
	// collected: a process of the agent's that kept an output open is
	// killed with the group, so this is a bound, not a normal wait.
	DrainWait = 3 * time.Second
	// ExitWait is how long the exit frame may take to reach the host before
	// agentExited goes out anyway.
	ExitWait = 10 * time.Second
	// readChunk is the size of one read of the agent's output; it is below
	// proto.TerminalPayloadBytes.
	readChunk = 32 * 1024
)

// ErrRefused is wrapped in the error of a message the session's state does not
// allow.
var ErrRefused = errors.New("refused")

// Terminals opens and controls pseudo-terminals. The real one is in
// pty_linux.go.
type Terminals interface {
	// Open makes a pty of the size, with the slave owned by uid and gid.
	Open(rows, columns uint16, uid, gid int) (master, slave *os.File, err error)
	// Resize sets the window size; the kernel signals the foreground group.
	Resize(master *os.File, rows, columns uint16) error
	// Foreground returns the foreground process group of the pty.
	Foreground(master *os.File) (int, error)
}

// Config is what a Runner needs.
type Config struct {
	// GitHTTPS makes git use HTTPS for GitHub's SSH remotes, or not. Nil
	// means /etc/gitconfig of this machine; a test passes its own.
	GitHTTPS  func(on bool) error
	Host      Host
	Terminals Terminals
	// Spawner starts the agent. Nil means ExecSpawner.
	Spawner Spawner
	// Kill signals a whole process group. Nil means kill(-pgid, sig).
	Kill func(pgid int, sig syscall.Signal) error
	// GroupFile is /etc/group; empty means that.
	GroupFile string
	// Sessions kills every process of the agent's session. Nil means
	// ProcSessions, which scans /proc.
	Sessions SessionKiller
	// Flush stops processes and syncs the share for flush. Nil means the
	// system's (flush_linux.go); off Linux there is none and flush answers
	// with synced false.
	Flush FlushOps
	// InputQueue overrides InputQueueBytes; zero keeps it.
	InputQueue int
	// Log receives one line per event; no secret values. Nil discards.
	Log func(format string, args ...any)
	// HeldOutput, DrainWait and ExitWait override the constants; zero keeps
	// them.
	HeldOutput int
	DrainWait  time.Duration
	ExitWait   time.Duration
	// ShellFirstFrameWait, ShellHangupWait and ShellWriteWait override the
	// shell constants (shell.go); zero keeps them.
	ShellFirstFrameWait time.Duration
	ShellHangupWait     time.Duration
	ShellWriteWait      time.Duration
	// ForwardFirstFrameWait and ForwardDialWait override the forward
	// constants (forward.go); zero keeps them.
	ForwardFirstFrameWait time.Duration
	ForwardDialWait       time.Duration
	// ContextProgram is the program started, through Spawner, for a context
	// read with the argument ContextCommand; empty means this binary
	// (os.Executable). ContextWait overrides the constant ContextWait.
	ContextProgram string
	ContextWait    time.Duration
	// ModeSocket is the datagram socket the hook report-mode sends the
	// agent's permission mode to (modereport.go); empty means no reports.
	ModeSocket string
	// AgentForm is the file that keeps the agent's form for the hook program;
	// empty means none is kept.
	AgentForm string
	// SiftSocket is the datagram socket the hook of Sift sends its reports to
	// (siftreport.go); empty means no reports.
	SiftSocket string
	// ScanInterval is the time between two passes of the protect scan and of
	// the mcpOAuth scrub of a run of several roots; zero means
	// DefaultScanInterval.
	ScanInterval time.Duration
	// Proc reads /proc for the Desktop watcher (desktopwatch.go); nil means
	// the real /proc. DesktopWatchInterval is the time between two looks;
	// zero means DefaultDesktopWatchInterval.
	Proc                 ProcView
	DesktopWatchInterval time.Duration
	// ModeRepeatGap is the least time between two sends of the same mode
	// (modereport.go). Zero means DefaultModeRepeatGap; a negative value
	// sends every repeat (tests).
	ModeRepeatGap time.Duration
	// AccessSocket is the stream socket aviary-request connects to
	// (accessrequests.go); empty means no access requests. AccessWait and
	// AccessReadWait override DefaultAccessWait and DefaultAccessReadWait
	// when above zero (tests).
	AccessSocket string
	// SSHAgentSocket is the stream socket of the SSH agent (sshagent.go), opened only for
	// a run with sshAgent; empty means none. SSHAgentWait and SSHAgentReadWait override
	// DefaultSSHAgentWait and DefaultSSHAgentReadWait when above zero (tests).
	SSHAgentSocket   string
	SSHAgentWait     time.Duration
	SSHAgentReadWait time.Duration
	AccessWait       time.Duration
	AccessReadWait   time.Duration
	// RootGrantPath is the sudoers file a root grant writes (rootgrant.go);
	// empty means a request for root is denied without asking the host.
	// RootGrantCheck validates the file before it is put in place (nil: the
	// fixed content is the only check). RootGrantAfter runs f after d and
	// returns a stop function; nil means time.AfterFunc (tests inject a
	// clock). RootGrantProcs lists the processes the watcher of a grant
	// "once" looks at (nil: /proc). RootGrantPoll is how often it looks (0:
	// RootGrantPollEvery).
	RootGrantPath  string
	RootGrantCheck func(path string) error
	RootGrantAfter func(d time.Duration, f func()) (stop func() bool)
	RootGrantProcs func() ([]RootProc, error)
	RootGrantPoll  time.Duration
	// UserManager starts the guest user's systemd manager and Podman socket
	// before the agent starts (usermanager.go). Nil means the system's
	// UserManager, which does nothing without /usr/bin/podman.
	UserManager func(uid int, name string)
	// ContainerFS and ContainerPrograms are what a run with containersOff
	// locks at configure (containerslock.go). Nil means the system's file
	// system and ContainerPrograms (tests inject both).
	ContainerFS       ContainerFS
	ContainerPrograms []string
	// SubordinateIDFiles are /etc/subuid and /etc/subgid; nil means those.
	SubordinateIDFiles []string
}

type state int

const (
	stateNew state = iota
	stateConfiguring
	stateConfigured
	stateRunning
	stateEnded
)

// Runner is the one agent of a boot.
type Runner struct {
	cfg Config
	hub *hub

	mu       sync.Mutex
	st       state
	conf     proto.ConfigureRun
	onExit   func(proto.AgentExited)
	onMode   func(proto.PermissionMode)
	modes    *modeReports // the permission mode socket, nil when not open
	onSift   func(proto.SiftReport) bool
	sift     *siftReports // the Sift report socket, nil when not open
	onAccess AccessFunc
	access   *accessRequests // the access socket, nil when not open
	pgid     int             // the agent's process group: its pid
	master   *os.File
	input    *intake       // made when the run is configured
	waiting  chan struct{} // closed when the agent has been collected
	// agentTerm is TERM of startAgent, for the shells.
	agentTerm string
	// agentDone is set once the agent was collected or failed to start: no
	// new shell from then on.
	agentDone bool

	shells   shellSet
	forwards forwardSet
	// contextBusy is set while a context read runs (one at a time).
	contextBusy bool
	// sshAgent is the open SSH agent socket, nil when not open; onSSHAgent sends its
	// requests to the host.
	sshAgent   *sshAgent
	onSSHAgent func(proto.SSHAgentRequest) bool
	// protect is the protected paths of a Direct mount run; nil otherwise.
	protect *protection
	// bgStop ends the scan and the mcpOAuth watcher of a run of several
	// roots; nil when there are none.
	bgStop context.CancelFunc
}

// New returns a Runner. Host, Terminals and a default for every other field
// are the caller's business; New does not check Host, so a guest build without
// one answers configureRun with an error.
func New(cfg Config) *Runner {
	// A root grant left by a crash of this process (the unit restarts it)
	// never outlives it: no timer of the old process can take it away.
	if err := RemoveRootGrants(cfg.RootGrantPath); err != nil && cfg.Log != nil {
		cfg.Log("cannot remove a stale root grant: %v", err)
	}
	if cfg.GitHTTPS == nil {
		cfg.GitHTTPS = func(on bool) error { return setGitHTTPS(gitRoot, gitUID, gitGID, on) }
	}
	if cfg.Spawner == nil {
		cfg.Spawner = ExecSpawner{}
	}
	if cfg.Kill == nil {
		cfg.Kill = func(pgid int, sig syscall.Signal) error { return syscall.Kill(-pgid, sig) }
	}
	if cfg.GroupFile == "" {
		cfg.GroupFile = "/etc/group"
	}
	if cfg.Sessions == nil {
		cfg.Sessions = ProcSessions{Dir: "/proc"}
	}
	if cfg.Flush == nil {
		cfg.Flush = systemFlushOps()
	}
	if cfg.InputQueue <= 0 {
		cfg.InputQueue = InputQueueBytes
	}
	if cfg.Log == nil {
		cfg.Log = func(string, ...any) {}
	}
	if cfg.HeldOutput <= 0 {
		cfg.HeldOutput = HeldOutputBytes
	}
	if cfg.DrainWait <= 0 {
		cfg.DrainWait = DrainWait
	}
	if cfg.ExitWait <= 0 {
		cfg.ExitWait = ExitWait
	}
	if cfg.ShellFirstFrameWait <= 0 {
		cfg.ShellFirstFrameWait = ShellFirstFrameWait
	}
	if cfg.ShellHangupWait <= 0 {
		cfg.ShellHangupWait = ShellHangupWait
	}
	if cfg.ShellWriteWait <= 0 {
		cfg.ShellWriteWait = ShellWriteWait
	}
	if cfg.ForwardFirstFrameWait <= 0 {
		cfg.ForwardFirstFrameWait = ForwardFirstFrameWait
	}
	if cfg.ForwardDialWait <= 0 {
		cfg.ForwardDialWait = ForwardDialWait
	}
	if cfg.UserManager == nil {
		cfg.UserManager = UserManager{Log: cfg.Log}.Ensure
	}
	if cfg.ContainerPrograms == nil {
		cfg.ContainerPrograms = ContainerPrograms
	}
	if cfg.SubordinateIDFiles == nil {
		cfg.SubordinateIDFiles = SubordinateIDFiles
	}
	return &Runner{cfg: cfg, hub: newHub(cfg.HeldOutput, cfg.Log)}
}

// OnExit sets the function that sends agentExited on the control channel. It
// is called once, after the exit frame was written to the terminal channel or
// ExitWait ended.
func (r *Runner) OnExit(f func(proto.AgentExited)) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.onExit = f
}

// Configure is the work of configureRun. It runs once per boot: the state
// changes at the first call, so a second call is refused whether the first
// worked or not.
func (r *Runner) Configure(m proto.ConfigureRun) error {
	r.mu.Lock()
	if r.st != stateNew {
		r.mu.Unlock()
		return fmt.Errorf("%w: configureRun was already received", ErrRefused)
	}
	r.st = stateConfiguring
	r.mu.Unlock()

	// The decoder validated m; this code runs as root, so it checks again.
	if err := m.Validate(); err != nil {
		return err
	}
	if r.cfg.Host == nil {
		return errors.New("this guest cannot set up a run")
	}
	protect, err := setUpFiles(r.cfg.Host, m, r.cfg.Log)
	if err != nil {
		return err
	}
	if err := replaceSystemFiles(systemRoot, 0, 0, m.SystemFiles); err != nil {
		return err
	}
	if r.cfg.AgentForm != "" {
		if err := agentform.Write(r.cfg.AgentForm, m.AgentForm); err != nil {
			return fmt.Errorf("%w: %w", agentform.ErrForm, err)
		}
	}
	// Without the SSH socket the VM has no key, so GitHub's SSH remotes go over
	// HTTPS. Written or removed at every configureRun.
	if err := r.cfg.GitHTTPS(!m.SSHAgent); err != nil {
		return fmt.Errorf("the system git configuration: %w", err)
	}
	// Containers off: the container programs become root-only before the
	// agent exists (containerslock.go). A later root grant can still run them.
	if m.ContainersOff {
		if err := LockContainers(r.cfg.ContainerFS, r.cfg.ContainerPrograms, r.cfg.SubordinateIDFiles,
			m.GuestUser.Name, m.GuestUser.UID); err != nil {
			return err
		}
	}
	rules, err := homeRules(m.AgentForm)
	if err != nil {
		return err
	}
	if err := WriteHomeFiles(m.GuestUser.Home, int(m.GuestUser.UID), int(m.GuestUser.GID), homeFilesFor(m, rules), rules); err != nil {
		return err
	}
	if m.SSH != nil {
		if err := sshgate.Configure(m.SSH); err != nil {
			return err
		}
	}
	var bgStop context.CancelFunc
	if len(m.DirectRoots) > 0 || m.SSH != nil {
		bgStop = r.startRootWatchers(m, protect)
	}
	// Input that arrives before startAgent waits for the agent.
	in := newIntake(newInputQueue(r.cfg.InputQueue), r.cfg.InputQueue)
	r.mu.Lock()
	r.conf = m
	r.protect = protect
	r.bgStop = bgStop
	r.input = in
	r.st = stateConfigured
	r.mu.Unlock()
	return nil
}

// Configured reports whether configureRun worked.
func (r *Runner) configured() bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.st >= stateConfigured
}

// Start is the work of startAgent. It returns when the agent has started; the
// agent's end is reported through OnExit.
func (r *Runner) Start(m proto.StartAgent) error {
	r.mu.Lock()
	switch r.st {
	case stateConfigured:
	case stateRunning, stateEnded:
		r.mu.Unlock()
		return fmt.Errorf("%w: the agent was already started", ErrRefused)
	default:
		r.mu.Unlock()
		return fmt.Errorf("%w: startAgent before a configureRun that worked", ErrRefused)
	}
	conf := r.conf
	r.st = stateRunning // one agent per boot, also when this start fails
	r.mu.Unlock()

	// A root grant left by an earlier boot of this disk never reaches the
	// agent.
	if err := RemoveRootGrants(r.cfg.RootGrantPath); err != nil {
		r.cfg.Log("cannot remove a stale root grant: %v", err)
	}
	err := m.Validate()
	if err == nil {
		r.mu.Lock()
		r.agentTerm = m.Term
		r.mu.Unlock()
		// The agent's docker and docker compose need the user's Podman
		// socket; bounded, never fatal. Not with containers off.
		if !conf.ContainersOff {
			r.cfg.UserManager(int(conf.GuestUser.UID), conf.GuestUser.Name)
		}
		// Before the agent starts, so SSH_AUTH_SOCK names a socket that is there.
		if conf.SSHAgent {
			r.openSSHAgent(int(conf.GuestUser.UID), int(conf.GuestUser.GID))
		}
		err = r.start(conf, m)
	}
	if err == nil {
		r.openModeReports(int(conf.GuestUser.UID), int(conf.GuestUser.GID))
		r.openSiftReports(int(conf.GuestUser.UID), int(conf.GuestUser.GID))
		r.openAccessRequests(int(conf.GuestUser.UID), int(conf.GuestUser.GID))
	}
	if err != nil {
		r.closeSSHAgent()
		// No agent will read what was queued.
		r.mu.Lock()
		in := r.input
		r.agentDone = true
		r.mu.Unlock()
		in.close()
	}
	return err
}

func (r *Runner) start(conf proto.ConfigureRun, m proto.StartAgent) error {
	tty := m.Stdin == proto.AgentStreamTTY || m.Stdout == proto.AgentStreamTTY || m.Stderr == proto.AgentStreamTTY
	env := agentEnvironment(conf.GuestUser, conf.Environment, m.Term, tty, conf.CACertificate != "")
	applySSHAgent(env, r.sshAuthSock())
	program, err := resolveProgram(conf.Argv[0], env["PATH"])
	if err != nil {
		return err
	}
	groups, err := supplementaryGroups(r.cfg.GroupFile, conf.GuestUser.Name, uint32(conf.GuestUser.GID))
	if err != nil {
		return fmt.Errorf("read the groups: %w", err)
	}

	var toClose []*os.File // the child's ends, closed here once it started
	var readers []*os.File // the parent's ends that are read
	opened := []*os.File{}
	fail := func(err error) error {
		for _, f := range opened {
			_ = f.Close()
		}
		return err
	}
	var master, slave *os.File
	if tty {
		master, slave, err = r.cfg.Terminals.Open(uint16(m.Rows), uint16(m.Columns),
			int(conf.GuestUser.UID), int(conf.GuestUser.GID))
		if err != nil {
			return fmt.Errorf("open a terminal: %w", err)
		}
		opened = append(opened, master, slave)
		toClose = append(toClose, slave)
		readers = append(readers, master)
	}
	var stdin, stdout, stderr *os.File
	var stdinW *os.File
	var stdoutR, stderrR *os.File
	if m.Stdin == proto.AgentStreamTTY {
		stdin = slave
	} else {
		var pr, pw *os.File
		if pr, pw, err = os.Pipe(); err != nil {
			return fail(err)
		}
		opened = append(opened, pr, pw)
		stdin, stdinW = pr, pw
		toClose = append(toClose, pr)
	}
	if m.Stdout == proto.AgentStreamTTY {
		stdout = slave
	} else {
		var pr, pw *os.File
		if pr, pw, err = os.Pipe(); err != nil {
			return fail(err)
		}
		opened = append(opened, pr, pw)
		stdout, stdoutR = pw, pr
		toClose = append(toClose, pw)
		readers = append(readers, pr)
	}
	if m.Stderr == proto.AgentStreamTTY {
		stderr = slave
	} else {
		var pr, pw *os.File
		if pr, pw, err = os.Pipe(); err != nil {
			return fail(err)
		}
		opened = append(opened, pr, pw)
		stderr, stderrR = pw, pr
		toClose = append(toClose, pw)
		readers = append(readers, pr)
	}

	spec := Spec{
		Path:   program,
		Argv:   conf.Argv,
		Dir:    conf.WorkingFolder,
		Env:    environList(env),
		Stdin:  stdin,
		Stdout: stdout,
		Stderr: stderr,
		Cred: &Cred{
			UID: uint32(conf.GuestUser.UID), GID: uint32(conf.GuestUser.GID), Groups: groups,
		},
	}
	if tty {
		spec.Setctty = true
		for i, s := range []string{m.Stdin, m.Stdout, m.Stderr} {
			if s == proto.AgentStreamTTY {
				spec.Ctty = i
				break
			}
		}
	}
	proc, err := r.cfg.Spawner.Start(spec)
	for _, f := range toClose {
		_ = f.Close()
	}
	if err != nil {
		// What the parent still holds: the parent's ends of the pipes and
		// the master.
		for _, f := range opened {
			_ = f.Close()
		}
		return fmt.Errorf("start %s: %w", conf.Argv[0], err)
	}

	r.mu.Lock()
	in := r.input
	r.pgid = proc.Pid()
	r.master = master
	r.waiting = make(chan struct{})
	r.mu.Unlock()
	r.cfg.Log("agent started as pid %d", proc.Pid())

	var pumps sync.WaitGroup
	pump := func(src *os.File, typ byte) {
		pumps.Add(1)
		go func() {
			defer pumps.Done()
			r.pump(src, typ)
		}()
	}
	if master != nil {
		pump(master, proto.TerminalTypeData)
	}
	if stdoutR != nil {
		pump(stdoutR, proto.TerminalTypeData)
	}
	if stderrR != nil {
		pump(stderrR, proto.TerminalTypeStderr)
	}
	var inputDone sync.WaitGroup
	inputDone.Add(1)
	go func() {
		defer inputDone.Done()
		var w io.Writer
		var closeIn func() error
		switch m.Stdin {
		case proto.AgentStreamTTY:
			w = master
			closeIn = func() error { _, err := master.Write([]byte{eot}); return err }
		default:
			w = stdinW
			closeIn = stdinW.Close
		}
		in.q.run(w, closeIn)
		if stdinW != nil {
			_ = stdinW.Close()
		}
	}()
	go r.finish(proc, readers, stdinW, in, &pumps, &inputDone)
	return nil
}

// eot is the end-of-transmission byte, which ends the input of a terminal
// that reads lines.
const eot = 0x04

// pump copies the agent's output into the hub until the end of src.
func (r *Runner) pump(src *os.File, typ byte) {
	buf := make([]byte, readChunk)
	for {
		n, err := src.Read(buf)
		if n > 0 {
			if !r.hub.push(typ, append([]byte(nil), buf[:n]...)) {
				return
			}
		}
		if err != nil {
			// EOF, EIO on the master once the slave closed, or a close by
			// finish: the end of the output.
			return
		}
	}
}

// finish waits for the agent, collects its output, sends the exit frame and
// then agentExited.
func (r *Runner) finish(proc Process, readers []*os.File, stdinW *os.File, in *intake,
	pumps, inputDone *sync.WaitGroup) {
	status, err := proc.Wait()
	if err != nil {
		r.cfg.Log("waiting for the agent failed: %v", err)
	}
	r.mu.Lock()
	pgid := r.pgid
	r.pgid = 0 // the group id may be reused from here on: no more signals
	r.agentDone = true
	r.mu.Unlock()
	// A process of the agent that outlives it would hold the output open and
	// keep the run alive. The run is over when its first process ends.
	_ = r.cfg.Kill(pgid, syscall.SIGKILL)
	r.killSession(pgid)
	in.close()
	if stdinW != nil {
		// A process that left the group may hold the read end and never read:
		// the input goroutine would stay in its write. Closing the write end
		// ends that write.
		_ = stdinW.Close()
	}

	drained := make(chan struct{})
	go func() { pumps.Wait(); close(drained) }()
	select {
	case <-drained:
	case <-time.After(r.cfg.DrainWait):
		r.cfg.Log("agent output did not end in %s; the rest is dropped", r.cfg.DrainWait)
		for _, f := range readers {
			_ = f.Close()
		}
		// A pump can still wait for room in the hub: the host has not taken
		// the held output. Give the host the time of the exit frame, then
		// drop what is held.
		select {
		case <-drained:
		case <-time.After(r.cfg.ExitWait):
			r.cfg.Log("the host did not take the held output in %s; it is dropped", r.cfg.ExitWait)
			r.hub.shutdown()
			<-drained
		}
	}
	for _, f := range readers {
		_ = f.Close()
	}
	inputDone.Wait()

	// The last Sift sums go before the exit, while the host still holds the run live.
	r.closeSiftReports()
	exit := proto.AgentExited{Code: int64(status.Code), Signal: int64(status.Signal)}
	r.hub.finish(exit.Code, exit.Signal)
	select {
	case <-r.hub.exitWritten:
	case <-time.After(r.cfg.ExitWait):
		r.cfg.Log("the exit frame did not reach the host in %s", r.cfg.ExitWait)
	}
	r.closeModeReports()
	r.closeAccessRequests()
	r.closeSSHAgent()
	r.mu.Lock()
	if r.bgStop != nil {
		r.bgStop()
	}
	r.st = stateEnded
	f := r.onExit
	waiting := r.waiting
	r.mu.Unlock()
	if f != nil {
		f(exit)
	}
	close(waiting)
}

// Signal is the work of the control channel's signal: it signals the agent's
// process group, and the foreground group of the terminal when that is
// another. KILL is allowed here.
func (r *Runner) Signal(name string) error {
	n, ok := proto.SignalNumber(name)
	if !ok {
		return fmt.Errorf("unknown signal %q", name)
	}
	return r.signal(syscall.Signal(n), true)
}

// signal sends sig to the agent's group. The foreground group of the pty is
// signalled too when it differs and (all is set), and is the only target when
// not: that is what a signal frame of the terminal channel does.
func (r *Runner) signal(sig syscall.Signal, all bool) error {
	r.mu.Lock()
	pgid, master := r.pgid, r.master
	r.mu.Unlock()
	if pgid <= 1 {
		return errors.New("no agent is running")
	}
	targets := []int{pgid}
	if master != nil {
		if fg, err := r.cfg.Terminals.Foreground(master); err == nil && fg > 1 {
			if all {
				if fg != pgid {
					targets = append(targets, fg)
				}
			} else {
				targets = []int{fg}
			}
		}
	}
	var first error
	for _, t := range targets {
		if err := r.cfg.Kill(t, sig); err != nil && first == nil {
			first = err
		}
	}
	return first
}

// Stop kills the agent's groups and ends every shell, for poweroff. It does
// not wait for the agent; it waits a bounded time for the shells.
func (r *Runner) Stop() {
	r.closeModeReports()
	r.closeSiftReports()
	r.closeAccessRequests()
	r.closeSSHAgent()
	r.endShells()
	r.endForwards()
	r.mu.Lock()
	pgid := r.pgid
	r.mu.Unlock()
	if err := r.signal(syscall.SIGKILL, true); err == nil {
		r.cfg.Log("agent killed for poweroff")
	}
	r.killSession(pgid)
}

// killSession kills every process of the agent's session: a process that left
// the agent's group, with job control or setsid, is still found by the session.
// The agent is a session leader, so its session id is its pid.
func (r *Runner) killSession(sid int) {
	if sid <= 1 {
		return
	}
	if err := r.cfg.Sessions.KillSession(sid); err != nil {
		r.cfg.Log("killing the agent's session failed: %v", err)
	}
}

// Terminal serves one host connection on the terminal channel until it ends.
// Output held so far goes out first. The agent runs on when the connection
// drops.
func (r *Runner) Terminal(ctx context.Context, c net.Conn) {
	if !r.configured() {
		r.cfg.Log("terminal channel: connection before configureRun; closed")
		return
	}
	r.hub.attach(c)
	writerDone := make(chan struct{})
	go func() {
		defer close(writerDone)
		r.hub.write(c)
	}()
	stop := context.AfterFunc(ctx, func() { _ = c.Close() })
	defer stop()
	r.readFrames(c)
	r.hub.detach(c)
	_ = c.Close()
	<-writerDone
}

// readFrames applies the host's frames until the connection ends. A frame
// that is not allowed closes the connection; it is never skipped.
func (r *Runner) readFrames(c net.Conn) {
	frames := proto.NewTerminalReader(c)
	for {
		f, err := frames.ReadFrame()
		if err != nil {
			if !errors.Is(err, io.EOF) && !errors.Is(err, net.ErrClosed) {
				r.cfg.Log("terminal channel: closed: %v", err)
			}
			return
		}
		m, err := proto.DecodeTerminalFrame(f, proto.ToGuest)
		if err != nil {
			r.cfg.Log("terminal channel: refused a frame, connection closed: %v", err)
			return
		}
		r.apply(m)
	}
}

func (r *Runner) apply(m proto.TerminalFrame) {
	r.mu.Lock()
	in, master := r.input, r.master
	r.mu.Unlock()
	switch m := m.(type) {
	case proto.TerminalData:
		if in != nil {
			in.data(m.Bytes)
		}
	case proto.TerminalEndOfInput:
		if in != nil {
			in.end()
		}
	case proto.TerminalResize:
		if master != nil {
			if err := r.cfg.Terminals.Resize(master, uint16(m.Rows), uint16(m.Columns)); err != nil {
				r.cfg.Log("terminal channel: resize failed: %v", err)
			} else {
				r.cfg.Log("terminal resized to %d rows, %d columns", m.Rows, m.Columns)
			}
		}
	case proto.TerminalSignal:
		if err := r.signal(syscall.Signal(m.Number), false); err != nil {
			r.cfg.Log("terminal channel: signal %d: %v", m.Number, err)
		}
	}
}

// Wait returns when the agent has been collected and agentExited sent. For
// tests.
func (r *Runner) Wait(ctx context.Context) error {
	r.mu.Lock()
	w := r.waiting
	r.mu.Unlock()
	if w == nil {
		return errors.New("no agent was started")
	}
	select {
	case <-w:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// startRootWatchers starts the protect scan (when the run protects paths) and
// the mcpOAuth scrub of a run of several roots. They stop with the returned
// function, which the end of the agent calls.
func (r *Runner) startRootWatchers(m proto.ConfigureRun, pr *protection) context.CancelFunc {
	ctx, cancel := context.WithCancel(context.Background())
	if pr != nil && pr.scan != nil {
		go pr.scan.run(ctx, r.cfg.ScanInterval)
	}
	if len(m.DirectRoots) > 0 {
		if d := newDesktopWatch(r, m, pr); d != nil {
			go d.run(ctx)
		}
	}
	go watchMCPOAuth(ctx, m.GuestUser.Home, int(m.GuestUser.UID), int(m.GuestUser.GID), r.cfg.ScanInterval, r.cfg.Log)
	return cancel
}
