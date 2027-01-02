package run

import (
	"errors"
	"net"
	"os"
	"path/filepath"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/hook"
	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// The reader of the permission mode reports. The hook report-mode runs as the agent's user and sends one
// datagram with the mode to Config.ModeSocket; this reader checks it and
// sends permissionMode on the control channel at every report: a change at
// once, a repeat of the last value at most once per Config.ModeRepeatGap. A
// repeat answers a live set of the host that did nothing;
// the host writes an event only on a change. A datagram is untrusted:
// anything the agent runs can send one, so the gap bounds a flood of
// repeats. A value outside proto.PermissionModes or longer than
// hook.ModeBytes is dropped.

// DefaultModeRepeatGap is the least time between two sends of the same mode.
// Hooks of one turn come seconds apart; a flood is cut to one per second.
const DefaultModeRepeatGap = time.Second

// modeReports is the open socket of one agent.
type modeReports struct {
	conn *net.UnixConn
	path string
	gap  time.Duration
	once sync.Once
	done chan struct{}
}

// OnMode sets the function that sends permissionMode on the control channel.
func (r *Runner) OnMode(f func(proto.PermissionMode)) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.onMode = f
}

// openModeReports opens Config.ModeSocket for the agent's user and starts its
// reader. No socket path, or a socket that cannot be made, is logged and the
// run goes on without reports: the panel then keeps its tier 1 wording.
func (r *Runner) openModeReports(uid, gid int) {
	path := r.cfg.ModeSocket
	if path == "" {
		return
	}
	conn, err := listenModeSocket(path, uid, gid, 0o600)
	if err != nil {
		r.cfg.Log("no permission mode reports: %v", err)
		return
	}
	gap := r.cfg.ModeRepeatGap
	if gap == 0 {
		gap = DefaultModeRepeatGap
	}
	m := &modeReports{conn: conn, path: path, gap: gap, done: make(chan struct{})}
	r.mu.Lock()
	if r.modes != nil || r.st == stateEnded {
		r.mu.Unlock()
		_ = conn.Close()
		_ = os.Remove(path)
		return
	}
	r.modes = m
	r.mu.Unlock()
	go readModes(m, func(msg proto.PermissionMode) {
		r.mu.Lock()
		f := r.onMode
		r.mu.Unlock()
		if f != nil {
			f(msg)
		}
	})
}

// ListenModes gives f each permission mode that the agent's hook reports at path, until the returned function is called. For
// a pod: its guest may not give the socket to the agent's user, so every user may write to it, and no other one is there.
func ListenModes(path string, f func(mode string)) (stop func(), err error) {
	conn, err := listenModeSocket(path, -1, -1, 0o666)
	if err != nil {
		return nil, err
	}
	m := &modeReports{conn: conn, path: path, gap: DefaultModeRepeatGap, done: make(chan struct{})}
	go readModes(m, func(msg proto.PermissionMode) { f(msg.Mode) })
	return m.close, nil
}

// listenModeSocket makes the socket's folder (root's, not a link), drops a
// stale socket and binds a new one with mode, for uid. A negative uid leaves it to root.
func listenModeSocket(path string, uid, gid int, mode os.FileMode) (*net.UnixConn, error) {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, err
	}
	info, err := os.Lstat(dir)
	if err != nil {
		return nil, err
	}
	if !info.IsDir() {
		return nil, errors.New("the folder of the mode socket is not a folder")
	}
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	conn, err := net.ListenUnixgram("unixgram", &net.UnixAddr{Name: path, Net: "unixgram"})
	if err != nil {
		return nil, err
	}
	fail := func(err error) (*net.UnixConn, error) {
		_ = conn.Close()
		_ = os.Remove(path)
		return nil, err
	}
	if os.Geteuid() == 0 && uid >= 0 {
		if err := os.Chown(path, uid, gid); err != nil {
			return fail(err)
		}
	}
	if err := os.Chmod(path, mode); err != nil {
		return fail(err)
	}
	return conn, nil
}

// readModes reads datagrams until the socket is closed. Each datagram is read
// into a buffer one byte longer than hook.ModeBytes, so a longer one is seen
// and dropped.
func readModes(m *modeReports, f func(proto.PermissionMode)) {
	defer close(m.done)
	buf := make([]byte, hook.ModeBytes+1)
	last := ""
	var lastSent time.Time
	for {
		n, err := m.conn.Read(buf)
		if err != nil {
			// Closed, or a socket fault: either way no more reports.
			return
		}
		if n > hook.ModeBytes {
			continue
		}
		msg := proto.PermissionMode{Mode: string(buf[:n])}
		if msg.Validate() != nil {
			continue
		}
		now := time.Now()
		if msg.Mode == last && m.gap >= 0 && now.Sub(lastSent) < m.gap {
			continue
		}
		last = msg.Mode
		lastSent = now
		f(msg)
	}
}

// closeModeReports closes the socket and waits for its reader.
func (r *Runner) closeModeReports() {
	r.mu.Lock()
	m := r.modes
	r.modes = nil
	r.mu.Unlock()
	if m != nil {
		m.close()
	}
}

func (m *modeReports) close() {
	m.once.Do(func() {
		_ = m.conn.Close()
		_ = os.Remove(m.path)
	})
	<-m.done
}
