package run

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// Shell terminals (plan ruling J1 of M5 wave 10). Each host connection on
// proto.PortShell is one shell: /bin/bash -l on a new pty, as the agent's
// user, in the run's working folder, in a new session, with the agent's
// environment. The frames are those of the terminal channel.
//
// A shell is the person's, not the agent's: its output goes to its own
// connection only, never to the hub of port 1021, so it never reaches the
// agent's terminal, the events or the recording.

const (
	// MaxShells is the most shells at once. A connection that waits for its
	// first frame counts.
	MaxShells = 8
	// ShellFirstFrameWait is how long a new connection may take to send its
	// first frame, the resize.
	ShellFirstFrameWait = 10 * time.Second
	// ShellHangupWait is how long a shell's session has after SIGHUP before
	// SIGKILL, once the host closed the connection.
	ShellHangupWait = 2 * time.Second
	// ShellWriteWait bounds one write to the host. A host that takes no
	// output for this long loses the shell. Spec is silent: 10 seconds, the
	// same as ExitWait.
	ShellWriteWait = 10 * time.Second
	// ShellDimensionMax is the most rows and the most columns a shell's pty
	// gets; a larger value from the host is lowered to it. Spec is silent: a
	// pty of 65535 by 65535 cells only makes programs that keep a screen
	// buffer use memory for nothing.
	ShellDimensionMax = 1000
	// ShellProgram is the shell.
	ShellProgram = "/bin/bash"
	// shellTerm is TERM for a shell when the agent has not started yet, or
	// started without one. Spec is silent: the value the app's terminal
	// sends for the agent.
	shellTerm = "xterm-256color"
	// shellEndWait bounds the wait for an ended shell's process at the flush
	// and at poweroff, after SIGKILL.
	shellEndWait = time.Second
)

// The sentences of a refused shell connection, sent in one stderr frame
// before the close. Spec is silent on the words.
const (
	ShellRefusedNotReady   = "The run is not ready for a shell yet. Try again in a moment.\r\n"
	ShellRefusedAgentEnded = "The agent has ended, so no new shell can start.\r\n"
	ShellRefusedEnding     = "The run is ending, so no new shell can start.\r\n"
	ShellRefusedFull       = "At most 8 shells can be open at once. Close one and try again.\r\n"
	ShellRefusedStart      = "The shell could not start.\r\n"
)

// shellSet holds the run's shells.
type shellSet struct {
	mu     sync.Mutex
	count  int // admitted connections: waiting for the first frame, or a shell
	open   map[*shell]struct{}
	closed bool // the flush or poweroff began: no new shell
	// session is the image session's state; it is kept here, under mu, as
	// the shells are what a session is for.
	session sessionState
}

// shell is one running shell.
type shell struct {
	r      *Runner
	c      net.Conn
	master *os.File
	proc   Process
	pid    int // the shell's pid, process group and session

	// ended is closed when the shell's process ended. Where the process
	// can wait without collecting (exitWaiter), it stays a zombie until
	// reap is closed, so its pid, group and session id cannot be reused
	// while the shell's session is signalled.
	ended    chan struct{}
	endOnce  sync.Once
	reap     chan struct{}
	reapOnce sync.Once
	exited   chan struct{} // closed when the shell's process was collected
	status   ExitStatus
	kill     chan struct{} // closed by endShells
	killOnce sync.Once
	finished chan struct{} // closed when serve has ended everything

	writeMu sync.Mutex
}

// Shell serves one connection of the shell port until the shell or the
// connection ends.
func (r *Runner) Shell(ctx context.Context, c net.Conn) {
	defer func() { _ = c.Close() }()
	stop := context.AfterFunc(ctx, func() { _ = c.Close() })
	defer stop()

	if why := r.admitShell(); why != "" {
		r.refuseShell(c, why)
		return
	}
	defer r.releaseShell()

	frames := proto.NewTerminalReader(c)
	rows, columns, ok := r.shellFirstFrame(c, frames)
	if !ok {
		return
	}
	s, why := r.startShell(c, rows, columns)
	if s == nil {
		r.refuseShell(c, why)
		return
	}
	s.serve(frames)
}

// admitShell takes a place for a new connection, or returns the sentence of
// the refusal.
func (r *Runner) admitShell() string {
	r.mu.Lock()
	st, done := r.st, r.agentDone
	r.mu.Unlock()
	switch {
	case st < stateConfigured:
		return ShellRefusedNotReady
	case done:
		return ShellRefusedAgentEnded
	}
	r.shells.mu.Lock()
	defer r.shells.mu.Unlock()
	switch {
	case r.shells.closed:
		return ShellRefusedEnding
	case r.shells.count >= MaxShells:
		return ShellRefusedFull
	}
	r.shells.count++
	return ""
}

func (r *Runner) releaseShell() {
	r.shells.mu.Lock()
	r.shells.count--
	r.shells.mu.Unlock()
}

// refuseShell sends one stderr frame with the sentence; the caller closes.
func (r *Runner) refuseShell(c net.Conn, why string) {
	r.cfg.Log("shell channel: refused: %s", why[:len(why)-2])
	b, err := proto.MarshalTerminalFrame(proto.TerminalStderr{Bytes: []byte(why)}, proto.FromGuest)
	if err != nil {
		return
	}
	_ = c.SetWriteDeadline(time.Now().Add(r.cfg.ShellWriteWait))
	_, _ = c.Write(b)
}

// shellFirstFrame reads the first frame, which must be a resize and must come
// within ShellFirstFrameWait. Anything else closes the connection.
func (r *Runner) shellFirstFrame(c net.Conn, frames *proto.Reader) (rows, columns uint16, ok bool) {
	timer := time.AfterFunc(r.cfg.ShellFirstFrameWait, func() { _ = c.Close() })
	f, err := frames.ReadFrame()
	if !timer.Stop() {
		r.cfg.Log("shell channel: no first frame in %s; connection closed", r.cfg.ShellFirstFrameWait)
		return 0, 0, false
	}
	if err != nil {
		if !errors.Is(err, io.EOF) {
			r.cfg.Log("shell channel: closed before the first frame: %v", err)
		}
		return 0, 0, false
	}
	m, err := proto.DecodeTerminalFrame(f, proto.ToGuest)
	if err != nil {
		r.cfg.Log("shell channel: refused the first frame, connection closed: %v", err)
		return 0, 0, false
	}
	size, isResize := m.(proto.TerminalResize)
	if !isResize {
		r.cfg.Log("shell channel: the first frame is not a resize; connection closed")
		return 0, 0, false
	}
	rows, columns = shellDimensions(size)
	return rows, columns, true
}

// shellDimensions lowers rows and columns to ShellDimensionMax. The decoder
// has already refused 0.
func shellDimensions(m proto.TerminalResize) (rows, columns uint16) {
	clamp := func(v int64) uint16 { return uint16(max(1, min(v, ShellDimensionMax))) }
	return clamp(m.Rows), clamp(m.Columns)
}

// startShell starts the shell. It holds the set's lock while it starts the
// process, so endShells either sees the shell or this sees the set closed.
func (r *Runner) startShell(c net.Conn, rows, columns uint16) (*shell, string) {
	r.shells.mu.Lock()
	defer r.shells.mu.Unlock()
	if r.shells.closed {
		return nil, ShellRefusedEnding
	}
	r.mu.Lock()
	conf, term, done := r.conf, r.agentTerm, r.agentDone
	r.mu.Unlock()
	if done {
		return nil, ShellRefusedAgentEnded
	}
	if term == "" {
		term = shellTerm
	}
	env := agentEnvironment(conf.GuestUser, conf.Environment, term, true, conf.CACertificate != "")
	groups, err := supplementaryGroups(r.cfg.GroupFile, conf.GuestUser.Name, uint32(conf.GuestUser.GID))
	if err != nil {
		r.cfg.Log("shell channel: read the groups: %v", err)
		return nil, ShellRefusedStart
	}
	master, slave, err := r.cfg.Terminals.Open(rows, columns, int(conf.GuestUser.UID), int(conf.GuestUser.GID))
	if err != nil {
		r.cfg.Log("shell channel: open a terminal: %v", err)
		return nil, ShellRefusedStart
	}
	proc, err := r.cfg.Spawner.Start(Spec{
		Path:   ShellProgram,
		Argv:   []string{"bash", "-l"},
		Dir:    conf.WorkingFolder,
		Env:    environList(env),
		Stdin:  slave,
		Stdout: slave,
		Stderr: slave,
		Cred: &Cred{
			UID: uint32(conf.GuestUser.UID), GID: uint32(conf.GuestUser.GID), Groups: groups,
		},
		Setctty: true,
		Ctty:    0,
	})
	_ = slave.Close()
	if err != nil {
		_ = master.Close()
		r.cfg.Log("shell channel: start the shell: %v", err)
		return nil, ShellRefusedStart
	}
	s := &shell{
		r: r, c: c, master: master, proc: proc, pid: proc.Pid(),
		ended: make(chan struct{}), reap: make(chan struct{}), exited: make(chan struct{}),
		kill: make(chan struct{}), finished: make(chan struct{}),
	}
	if r.shells.open == nil {
		r.shells.open = map[*shell]struct{}{}
	}
	r.shells.open[s] = struct{}{}
	r.cfg.Log("shell started as pid %d, %d rows, %d columns", s.pid, rows, columns)
	return s, ""
}

// serve relays the shell until it ends, then ends its session.
func (s *shell) serve(frames *proto.Reader) {
	r := s.r
	defer func() {
		r.shells.mu.Lock()
		delete(r.shells.open, s)
		r.shells.mu.Unlock()
		close(s.finished)
	}()
	// endShells ends a shell in any of its states by closing its
	// connection: a write to a slow host stops at once.
	go func() {
		select {
		case <-s.kill:
			_ = s.c.Close()
		case <-s.finished:
		}
	}()
	go func() {
		if w, ok := s.proc.(exitWaiter); ok {
			if err := w.WaitExited(); err == nil {
				s.endOnce.Do(func() { close(s.ended) })
				<-s.reap
			} else {
				r.cfg.Log("shell %d: wait without collecting: %v", s.pid, err)
			}
		}
		st, err := s.proc.Wait()
		if err != nil {
			r.cfg.Log("shell %d: wait: %v", s.pid, err)
		}
		s.status = st
		s.endOnce.Do(func() { close(s.ended) })
		close(s.exited)
	}()
	outDone := make(chan struct{})
	go func() {
		defer close(outDone)
		s.pumpOutput()
	}()
	hostGone := make(chan struct{})
	go func() {
		defer close(hostGone)
		s.readInput(frames)
	}()

	// Every signal below is sent before the shell is collected (allowReap),
	// so no number it uses can belong to another process yet.
	select {
	case <-s.ended:
		// The shell ended by itself. What it left in its session goes now.
		s.killSession()
		select {
		case <-outDone:
		case <-s.kill:
		case <-time.After(r.cfg.DrainWait):
			r.cfg.Log("shell %d: output did not end in %s; the rest is dropped", s.pid, r.cfg.DrainWait)
		}
		_ = s.master.Close()
		<-outDone
		s.allowReap()
		<-s.exited
		code, signal := int64(s.status.Code), int64(s.status.Signal)
		if err := s.send(proto.TerminalExit{Code: code, Signal: signal}); err != nil {
			r.cfg.Log("shell %d: exit frame: %v", s.pid, err)
		}
		// The exit frame is queued in full before the end of the stream.
		if cw, ok := s.c.(interface{ CloseWrite() error }); ok {
			_ = cw.CloseWrite()
		}
		_ = s.c.Close()
		r.cfg.Log("shell %d ended: code %d, signal %d", s.pid, code, signal)
	case <-hostGone:
		// The host closed, a frame was refused, or a write took too long.
		_ = s.c.Close()
		s.hangUp()
		_ = s.master.Close()
		r.cfg.Log("shell %d: the connection ended; the shell was ended", s.pid)
	case <-s.kill:
		_ = s.c.Close()
		s.killNow()
		_ = s.master.Close()
		r.cfg.Log("shell %d: ended for the end of the run", s.pid)
	}
	s.allowReap()
	<-outDone
	<-hostGone
}

// hangUp sends SIGHUP to the shell's session, and SIGKILL when the shell has
// not ended ShellHangupWait later. When the shell ends first, what is left in
// its session is killed at once.
func (s *shell) hangUp() {
	r := s.r
	select {
	case <-s.ended:
		s.killSession()
		return
	default:
	}
	if !s.collected() {
		if err := r.cfg.Kill(s.pid, syscall.SIGHUP); err != nil {
			r.cfg.Log("shell %d: SIGHUP: %v", s.pid, err)
		}
		hangUpSession(s.pid)
	}
	select {
	case <-s.ended:
		s.killSession()
	case <-s.kill:
		s.killNow()
	case <-time.After(r.cfg.ShellHangupWait):
		s.killNow()
	}
}

// killNow kills the shell's group and session, then waits a bounded time for
// the shell's process to end.
func (s *shell) killNow() {
	r := s.r
	if !s.collected() {
		_ = r.cfg.Kill(s.pid, syscall.SIGKILL)
	}
	s.killSession()
	select {
	case <-s.ended:
	case <-time.After(shellEndWait):
		r.cfg.Log("shell %d: not ended %s after SIGKILL", s.pid, shellEndWait)
	}
}

// killSession kills what is left in the shell's session. It sends nothing
// once the shell was collected: from then on the session id is a free number.
func (s *shell) killSession() {
	if s.collected() {
		return
	}
	if err := s.r.cfg.Sessions.KillSession(s.pid); err != nil {
		s.r.cfg.Log("shell %d: killing the session failed: %v", s.pid, err)
	}
}

// collected reports whether the shell's process was collected.
func (s *shell) collected() bool {
	select {
	case <-s.exited:
		return true
	default:
		return false
	}
}

// allowReap lets the shell's process be collected. Every signal by number
// to the shell comes before it.
func (s *shell) allowReap() { s.reapOnce.Do(func() { close(s.reap) }) }

// exitWaiter is a Process that can wait for its end without collecting it.
type exitWaiter interface {
	WaitExited() error
}

// send writes one frame to the host, bounded by ShellWriteWait.
func (s *shell) send(m proto.TerminalFrame) error {
	b, err := proto.MarshalTerminalFrame(m, proto.FromGuest)
	if err != nil {
		return err
	}
	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	if err := s.c.SetWriteDeadline(time.Now().Add(s.r.cfg.ShellWriteWait)); err != nil {
		return err
	}
	_, err = s.c.Write(b)
	return err
}

// pumpOutput copies the pty's output to the host, one chunk at a time: the
// guest holds at most one chunk. A write that fails or takes longer than
// ShellWriteWait closes the connection, which ends the shell.
func (s *shell) pumpOutput() {
	buf := make([]byte, readChunk)
	for {
		n, err := s.master.Read(buf)
		if n > 0 {
			if werr := s.send(proto.TerminalData{Bytes: buf[:n]}); werr != nil {
				s.r.cfg.Log("shell %d: the host takes no output: %v; the shell is dropped", s.pid, werr)
				_ = s.c.Close()
				return
			}
		}
		if err != nil {
			return
		}
	}
}

// readInput applies the host's frames until the connection ends. A frame that
// is not allowed closes the connection; it is never skipped.
func (s *shell) readInput(frames *proto.Reader) {
	r := s.r
	failed := false
	for {
		f, err := frames.ReadFrame()
		if err != nil {
			if !errors.Is(err, io.EOF) && !errors.Is(err, net.ErrClosed) {
				r.cfg.Log("shell %d: connection closed: %v", s.pid, err)
			}
			return
		}
		m, err := proto.DecodeTerminalFrame(f, proto.ToGuest)
		if err != nil {
			r.cfg.Log("shell %d: refused a frame, connection closed: %v", s.pid, err)
			_ = s.c.Close()
			return
		}
		if failed {
			continue
		}
		if err := s.apply(m); err != nil {
			// The pty is closed: the shell is ending. Its exit decides the
			// end, so the exit frame still goes out; later frames are
			// read and dropped.
			failed = true
		}
	}
}

// apply handles one frame from the host. Data and resize work as on port
// 1021. Spec is silent on signal and end of input for a shell: they work as on
// port 1021 too, within the shell's own pty.
func (s *shell) apply(m proto.TerminalFrame) error {
	r := s.r
	switch m := m.(type) {
	case proto.TerminalData:
		_, err := s.master.Write(m.Bytes)
		return err
	case proto.TerminalEndOfInput:
		_, err := s.master.Write([]byte{eot})
		return err
	case proto.TerminalResize:
		rows, columns := shellDimensions(m)
		if err := r.cfg.Terminals.Resize(s.master, rows, columns); err != nil {
			r.cfg.Log("shell %d: resize failed: %v", s.pid, err)
		}
	case proto.TerminalSignal:
		// The foreground group of the shell's own pty, which is always a
		// group of the shell's session.
		fg, err := r.cfg.Terminals.Foreground(s.master)
		if err != nil || fg <= 1 {
			r.cfg.Log("shell %d: signal %d: no foreground group", s.pid, m.Number)
			return nil
		}
		if err := r.cfg.Kill(fg, syscall.Signal(m.Number)); err != nil {
			r.cfg.Log("shell %d: signal %d: %v", s.pid, m.Number, err)
		}
	}
	return nil
}

// endShells ends every shell and takes no new one from here on: for the flush
// and for poweroff. It returns when every shell's session was killed.
func (r *Runner) endShells() {
	r.shells.mu.Lock()
	r.shells.closed = true
	list := make([]*shell, 0, len(r.shells.open))
	for s := range r.shells.open {
		list = append(list, s)
	}
	r.shells.mu.Unlock()
	for _, s := range list {
		s.killOnce.Do(func() { close(s.kill) })
	}
	// One deadline for all shells, so the flush waits at most this long.
	deadline := time.After(shellEndWait + time.Second)
	for i, s := range list {
		select {
		case <-s.finished:
		case <-deadline:
			r.cfg.Log("%d shells did not end in time", len(list)-i)
			return
		}
	}
	if len(list) > 0 {
		r.cfg.Log("%d shells ended", len(list))
	}
}

// openShells reports how many shells run. For tests.
func (r *Runner) openShells() int {
	r.shells.mu.Lock()
	defer r.shells.mu.Unlock()
	return len(r.shells.open)
}

// Image sessions (premium plan E, sections 1.10 and 1.11). A session VM
// mounts the project copy as a run does, opens the shell port with a root
// shell and starts no agent. At the end the copy is unmounted and its mount
// point removed, so nothing of it is left on the disk that is sealed.

// SessionUser is the shell user of an image session: root, so the person can
// install tools as the build steps do. Runs keep their agent user.
var SessionUser = proto.GuestUser{Name: "root", UID: 0, GID: 0, Home: "/root"}

// sessionState is what a session keeps, under shellSet.mu.
type sessionState struct {
	active bool
	ended  bool
	// made are the folders ConfigureSession made for the mount path, the
	// deepest first; EndSession removes them again.
	made []string
}

// FolderRemover is the part of a Host that removes one empty folder. A Host
// without it uses os.Remove.
type FolderRemover interface {
	RemoveFolder(p string) error
}

// ConfigureSession is the work of configureSession. It runs once per boot, as
// Configure does, and the two exclude each other: the state changes at the
// first call, whether it worked or not.
func (r *Runner) ConfigureSession(m proto.ConfigureSession) error {
	r.mu.Lock()
	if r.st != stateNew {
		r.mu.Unlock()
		return fmt.Errorf("%w: a configure message was already received", ErrRefused)
	}
	r.st = stateConfiguring
	r.mu.Unlock()

	// The decoder validated m; this code runs as root, so it checks again,
	// with the workspace's own mount path rule.
	if err := m.Validate(); err != nil {
		return err
	}
	h := r.cfg.Host
	if h == nil {
		return errors.New("this guest cannot set up a session")
	}
	if err := checkMountPath(m.MountPath, SessionUser.Home); err != nil {
		return err
	}
	made, err := missingFolders(h, m.MountPath)
	if err != nil {
		return err
	}
	if err := h.MkdirAll(ShareMount, 0o755); err != nil {
		return fmt.Errorf("make %s: %w", ShareMount, err)
	}
	if err := h.Mount(proto.ShareTagValue, ShareMount, VirtiofsType, ShareFlags); err != nil {
		return fmt.Errorf("mount the share: %w", err)
	}
	if err := h.MkdirAll(m.MountPath, 0o755); err != nil {
		return fmt.Errorf("make %s: %w", m.MountPath, err)
	}
	r.shells.mu.Lock()
	r.shells.session = sessionState{active: true, made: made}
	r.shells.mu.Unlock()
	workspace := path.Join(ShareMount, proto.WorkspaceSubpathValue)
	if err := h.Bind(workspace, m.MountPath); err != nil {
		return fmt.Errorf("bind the workspace onto %s: %w", m.MountPath, err)
	}
	r.mu.Lock()
	r.conf = proto.ConfigureRun{
		FilesystemMode: proto.FilesystemModeIsolated, ShareTag: proto.ShareTagValue,
		MountPath: m.MountPath, WorkspaceSubpath: proto.WorkspaceSubpathValue,
		GuestUser: SessionUser, WorkingFolder: m.MountPath,
		Environment: map[string]string{}, CACertificate: m.CACertificate,
	}
	r.st = stateConfigured
	r.mu.Unlock()
	return nil
}

// missingFolders lists the folders of p that do not exist yet, the deepest
// first. A component that is not a plain folder ends the walk: MkdirAll then
// fails on it or makes nothing there.
func missingFolders(h Host, p string) ([]string, error) {
	var made []string
	cur := "/"
	for _, part := range strings.Split(strings.TrimPrefix(path.Clean(p), "/"), "/") {
		cur = path.Join(cur, part)
		if len(made) > 0 {
			made = append(made, cur)
			continue
		}
		ok, err := h.IsDir(cur)
		if err != nil {
			return nil, err
		}
		if !ok {
			made = append(made, cur)
		}
	}
	slices.Reverse(made)
	return made, nil
}

// SessionMountPath is the session's mount path, or "" when the VM is not a
// configured session.
func (r *Runner) SessionMountPath() string {
	r.shells.mu.Lock()
	active := r.shells.session.active
	r.shells.mu.Unlock()
	if !active {
		return ""
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.conf.MountPath
}

// EndSession ends every shell, unmounts the project copy and the share, and
// removes the folders ConfigureSession made for the mount path. It works
// once; a later call does nothing, and the caller's Clean still checks that
// the mount path is gone. A mount point that is not empty is an error:
// os.Remove takes empty folders only, so nothing below it is ever removed.
func (r *Runner) EndSession() error {
	r.shells.mu.Lock()
	st := r.shells.session
	r.shells.mu.Unlock()
	if !st.active {
		return fmt.Errorf("%w: this VM is not an image session", ErrRefused)
	}
	if st.ended {
		return nil
	}
	r.endShells()
	r.mu.Lock()
	mountPath := r.conf.MountPath
	r.mu.Unlock()
	vb, ok := r.cfg.Host.(VolumeBinder)
	if !ok {
		return errors.New("this guest cannot unmount the project copy")
	}
	if err := vb.Unmount(mountPath); err != nil {
		return fmt.Errorf("unmount the project copy at %s: %w", mountPath, err)
	}
	if err := vb.Unmount(ShareMount); err != nil {
		return fmt.Errorf("unmount the share: %w", err)
	}
	remove := os.Remove
	if fr, ok := r.cfg.Host.(FolderRemover); ok {
		remove = fr.RemoveFolder
	}
	for _, p := range st.made {
		err := remove(p)
		if err == nil {
			continue
		}
		// A parent the root shell put other files in stays, and so do the
		// parents above it; the mount point itself must go.
		if p != mountPath && (errors.Is(err, syscall.ENOTEMPTY) || errors.Is(err, syscall.EEXIST)) {
			break
		}
		return fmt.Errorf("remove the mount point %s: %w", p, err)
	}
	r.shells.mu.Lock()
	r.shells.session.ended = true
	r.shells.mu.Unlock()
	r.cfg.Log("image session ended: %s unmounted", mountPath)
	return nil
}
