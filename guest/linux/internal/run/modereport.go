package run

import (
	"errors"
	"net"
	"os"
	"path/filepath"
	"sync"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/hook"
	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// The reader of the permission mode reports (first test fixes plan, point 8,
// task P2). The hook report-mode runs as the agent's user and sends one
// datagram with the mode to Config.ModeSocket; this reader checks it and
// sends permissionMode on the control channel at every report: a change at
// once, a repeat of the last value at most once per Config.ModeRepeatGap. A
// repeat answers a live set of the host that did nothing (review point 5);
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
	conn, err := listenModeSocket(path, uid, gid)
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
	go r.readModes(m)
}

// listenModeSocket makes the socket's folder (root's, not a link), drops a
// stale socket and binds a new one that only uid may write to.
func listenModeSocket(path string, uid, gid int) (*net.UnixConn, error) {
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
	if os.Geteuid() == 0 {
		if err := os.Chown(path, uid, gid); err != nil {
			return fail(err)
		}
	}
	if err := os.Chmod(path, 0o600); err != nil {
		return fail(err)
	}
	return conn, nil
}

// readModes reads datagrams until the socket is closed. Each datagram is read
// into a buffer one byte longer than hook.ModeBytes, so a longer one is seen
// and dropped.
func (r *Runner) readModes(m *modeReports) {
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
		r.mu.Lock()
		f := r.onMode
		r.mu.Unlock()
		if f != nil {
			f(msg)
		}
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
