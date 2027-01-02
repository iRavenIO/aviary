package run

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// The listener of aviary-request. It is made at
// the agent's start, like the mode reports (modereport.go): a stream socket at
// Config.AccessSocket that only the agent's user (and root) may connect to.
// Each connection carries one request: one line of at most
// proto.AccessInputBytes, then one answer line, "allowed" or "denied".
//
// A line is untrusted: any process of the agent's user can write one. The
// listener checks it with proto.DecodeAccessLine and answers a bad one
// "denied" without asking the host. A line over the bound, or none within
// AccessReadWait, closes the connection with no answer and no frame. At most
// AccessConnections connections are served at once; a further one waits in
// the socket's backlog. The listener never decides: a good line goes to the
// function set with OnAccessRequest, which forwards it to the host and waits.

const (
	// AccessConnections is the most connections served at once.
	AccessConnections = 4
	// DefaultAccessWait bounds the wait for the host's answer. The host ends
	// an open request as denied after 120 seconds and the client
	// waits 130 (hook.AccessWait), so the client always gets an answer.
	// 125 seconds, between the two.
	DefaultAccessWait = 125 * time.Second
	// DefaultAccessReadWait bounds the read of the request line, so a client
	// that writes nothing cannot hold a slot. 5 seconds.
	DefaultAccessReadWait = 5 * time.Second
	// accessWriteWait bounds the write of the answer.
	accessWriteWait = 2 * time.Second
)

// accessRequests is the open access socket of one agent.
type accessRequests struct {
	roots    *rootGrants
	ln       *net.UnixListener
	path     string
	wait     time.Duration
	readWait time.Duration
	ctx      context.Context
	cancel   context.CancelFunc
	slots    chan struct{}
	once     sync.Once
	conns    sync.WaitGroup
	done     chan struct{}
}

// AccessFunc forwards a request to the host and returns its answer: allowed,
// and for a request of kind root the grant (proto.AccessGrantOnce,
// proto.AccessGrantSession or empty for once). ctx ends when the wait is over
// or the socket closes; the function then returns false.
type AccessFunc func(ctx context.Context, req proto.AccessRequest) (allowed bool, grant string)

// OnAccessRequest sets the function that forwards a request to the host.
func (r *Runner) OnAccessRequest(f AccessFunc) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.onAccess = f
}

// openAccessRequests opens Config.AccessSocket for the agent's user and
// starts its listener. No path, or a socket that cannot be made, is logged
// and the run goes on: aviary-request then answers "denied".
func (r *Runner) openAccessRequests(uid, gid int) {
	path := r.cfg.AccessSocket
	if path == "" {
		return
	}
	ln, err := listenAccessSocket(path, uid, gid)
	if err != nil {
		r.cfg.Log("no access requests: %v", err)
		return
	}
	a := &accessRequests{
		ln:       ln,
		path:     path,
		wait:     r.cfg.AccessWait,
		readWait: r.cfg.AccessReadWait,
		roots:    newRootGrants(r.cfg),
		slots:    make(chan struct{}, AccessConnections),
		done:     make(chan struct{}),
	}
	if a.wait <= 0 {
		a.wait = DefaultAccessWait
	}
	if a.readWait <= 0 {
		a.readWait = DefaultAccessReadWait
	}
	a.roots.agentUID, a.roots.agentGID = uint32(uid), uint32(gid)
	a.ctx, a.cancel = context.WithCancel(context.Background())
	r.mu.Lock()
	if r.access != nil || r.st == stateEnded {
		r.mu.Unlock()
		a.cancel()
		_ = ln.Close()
		_ = os.Remove(path)
		a.roots.end()
		return
	}
	r.access = a
	r.mu.Unlock()
	go r.acceptAccess(a)
}

// listenAccessSocket binds a stream socket at path that only uid (and root)
// may connect to. The socket is bound in a new folder of mode 0700, given its
// owner and mode 0600 there, and only then renamed to path, so no other user
// can connect in the moment before its mode is set. The folder of path must
// be a folder, not a link; a stale file at path is replaced.
func listenAccessSocket(path string, uid, gid int) (*net.UnixListener, error) {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, err
	}
	info, err := os.Lstat(dir)
	if err != nil {
		return nil, err
	}
	if !info.IsDir() {
		return nil, errors.New("the folder of the access socket is not a folder")
	}
	private, err := os.MkdirTemp(dir, ".access-")
	if err != nil {
		return nil, err
	}
	defer func() { _ = os.RemoveAll(private) }()
	bound := filepath.Join(private, "s")
	ln, err := net.ListenUnix("unix", &net.UnixAddr{Name: bound, Net: "unix"})
	if err != nil {
		return nil, err
	}
	// The name changes below, so Close must not remove the old one.
	ln.SetUnlinkOnClose(false)
	fail := func(err error) (*net.UnixListener, error) {
		_ = ln.Close()
		return nil, err
	}
	mode := os.FileMode(0o600)
	if uid < 0 {
		mode = 0o666 // a guest in a pod may give no file away, so who asks is told by the kernel alone
	} else if os.Geteuid() == 0 {
		if err := os.Chown(bound, uid, gid); err != nil {
			return fail(err)
		}
	}
	if err := os.Chmod(bound, mode); err != nil {
		return fail(err)
	}
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fail(err)
	}
	if err := os.Rename(bound, path); err != nil {
		return fail(err)
	}
	return ln, nil
}

// acceptAccess takes a slot before each accept, so at most AccessConnections
// connections are served and the next one waits in the backlog.
func (r *Runner) acceptAccess(a *accessRequests) {
	defer close(a.done)
	for {
		select {
		case a.slots <- struct{}{}:
		case <-a.ctx.Done():
			return
		}
		conn, err := a.ln.AcceptUnix()
		if err != nil {
			<-a.slots
			// Closed, or a socket fault: either way no more requests.
			return
		}
		a.conns.Add(1)
		go func() {
			defer a.conns.Done()
			defer func() { <-a.slots }()
			defer func() { _ = conn.Close() }()
			// Closing the socket ends a connection still reading.
			stop := context.AfterFunc(a.ctx, func() { _ = conn.Close() })
			defer stop()
			r.serveAccess(a, conn)
		}()
	}
}

// serveAccess reads one line, checks it, forwards it and writes the answer.
func (r *Runner) serveAccess(a *accessRequests, conn *net.UnixConn) {
	line, ok := readAccessLine(conn, a.readWait)
	if !ok {
		return
	}
	req, err := proto.DecodeAccessLine(line)
	if err != nil {
		r.cfg.Log("access request refused: %v", err)
		writeAccessAnswer(conn, false)
		return
	}
	// root-release stays in the guest: it only takes rights away. With a
	// command it ends the grant of that command, without one every grant
	// "once"; a command that does not check ends none.
	if req.Kind == proto.AccessKindRootRelease {
		if req.Argv == nil {
			a.roots.release(nil)
		} else if cmd, err := a.roots.command(req.Argv); err == nil {
			a.roots.release(cmd)
		}
		writeAccessAnswer(conn, true)
		return
	}
	var cmd *rootCommand
	if req.Kind == proto.AccessKindRoot {
		if a.roots.path == "" {
			r.cfg.Log("access request refused: root grants are off")
			writeAccessAnswer(conn, false)
			return
		}
		// The person sees the command the guest rendered from the list,
		// never the agent's own words.
		if cmd, err = a.roots.command(req.Argv); err != nil {
			r.cfg.Log("access request refused: %v", err)
			writeAccessAnswer(conn, false)
			return
		}
		req.Reason = cmd.shown
	}
	// A path request is for a path this run protects now; any other path
	// is not read-only because of Aviary, so the person is not asked. A target
	// that lies under a protected entry stands for that entry, and the entry
	// is what the host is asked about. A fixed path (Git hooks and config,
	// .claude) is never lifted, so it is not asked either.
	if req.Kind == proto.AccessKindPath {
		pr := r.protection()
		entry := pr.entryFor(req.Target)
		if entry == "" {
			r.cfg.Log("access request refused: %s is not a protected path", req.Target)
			writeAccessAnswer(conn, false)
			return
		}
		if pr.fixed(pr.object(entry)) {
			r.cfg.Log("access request refused: %s is a fixed protected path", entry)
			writeAccessAnswer(conn, false)
			return
		}
		req.Target = entry
	}
	id, err := accessID()
	if err != nil {
		writeAccessAnswer(conn, false)
		return
	}
	msg := proto.AccessRequest{ID: id, Kind: req.Kind, Target: req.Target, Port: req.Port, Reason: req.Reason, FullRoot: cmd != nil && cmd.full}
	if msg.Validate() != nil {
		writeAccessAnswer(conn, false)
		return
	}
	r.mu.Lock()
	f := r.onAccess
	r.mu.Unlock()
	allowed, grant := false, ""
	if f != nil {
		ctx, cancel := context.WithTimeout(a.ctx, a.wait)
		allowed, grant = f(ctx, msg)
		cancel()
	}
	// The file is in place before the front hears "allowed".
	if allowed && msg.Kind == proto.AccessKindRoot {
		if err := a.roots.grant(grant, cmd); err != nil {
			r.cfg.Log("root grant failed: %v", err)
			allowed = false
		}
	}
	// "This session" and "This project" both lift the read-only bind for
	// the rest of this run; the host stores "This project" itself. The bind
	// is off before the front hears "allowed".
	if allowed && msg.Kind == proto.AccessKindPath {
		allowed = r.liftProtection(msg.Target)
	}
	writeAccessAnswer(conn, allowed)
}

// protection returns the protected paths of the run, nil when none.
func (r *Runner) protection() *protection {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.protect
}

// liftProtection takes the read-only bind of the protected path target off. A target that is not protected now does
// nothing and is false.
func (r *Runner) liftProtection(target string) bool {
	lifted, err := r.protection().lift(target)
	if err != nil {
		r.cfg.Log("path grant failed: %v", err)
		return false
	}
	if lifted {
		r.cfg.Log("protected path %s is writable for this run", target)
	}
	return lifted
}

// NotProtected returns the protected paths of a Direct mount run that were
// not protected, one line each: "not protected: <path> (<reason>)".
func (r *Runner) NotProtected() []string {
	return r.protection().notProtectedLines()
}

// readAccessLine reads up to one line feed within wait. More than
// proto.AccessInputBytes before the line feed, an end without one, or no
// line in time is false.
func readAccessLine(conn *net.UnixConn, wait time.Duration) ([]byte, bool) {
	if conn.SetReadDeadline(time.Now().Add(wait)) != nil {
		return nil, false
	}
	br := bufio.NewReaderSize(io.LimitReader(conn, proto.AccessInputBytes+1), proto.AccessInputBytes+1)
	line, err := br.ReadSlice('\n')
	if err != nil {
		return nil, false
	}
	return line[:len(line)-1], true
}

func writeAccessAnswer(conn *net.UnixConn, allowed bool) {
	answer := "denied\n"
	if allowed {
		answer = "allowed\n"
	}
	_ = conn.SetWriteDeadline(time.Now().Add(accessWriteWait))
	_, _ = conn.Write([]byte(answer))
}

// accessID makes the id of one request: 32 hex digits.
func accessID() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	return hex.EncodeToString(b[:]), nil
}

// closeAccessRequests closes the socket, ends every wait and waits for the
// listener and its connections.
func (r *Runner) closeAccessRequests() {
	r.mu.Lock()
	a := r.access
	r.access = nil
	r.mu.Unlock()
	if a != nil {
		a.close()
	}
}

func (a *accessRequests) close() {
	a.once.Do(func() {
		a.cancel()
		_ = a.ln.Close()
		_ = os.Remove(a.path)
	})
	<-a.done
	a.conns.Wait()
	// No connection is left, so no grant can follow this.
	a.roots.end()
}
