package run

import (
	"context"
	"encoding/binary"
	"io"
	"net"
	"os"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// The SSH agent socket of a run (guest protocol 17).
// It exists only when configureRun set sshAgent. It is a stream socket made like the access
// socket (listenAccessSocket: a root folder that is not a link, mode 0600, the agent's
// user), and a connection is served only when the kernel names the agent's uid as its peer.
//
// The guest holds no key. It reads one agent message at a time, forwards only "request
// identities" and "sign request" to the host and answers every other type itself with
// SSH_AGENT_FAILURE. The host asks the person and lets the Mac's own agent sign. A reply of
// the wrong type becomes a failure.
//
// Every bound holds for any process of the agent's user: SSHAgentConnections open
// connections, SSHAgentRequests requests in flight, proto.SSHAgentBytes a message,
// SSHAgentReadWait to finish a message that has started and SSHAgentWait for the reply.

const (
	// SSHAgentSocket is the socket's path in the guest.
	SSHAgentSocket = "/run/aviary/ssh-agent.sock"
	// SSHAgentConnections is the most connections open at once; a further one is closed.
	SSHAgentConnections = 8
	// SSHAgentRequests is the most requests in flight; a further one is answered failure.
	SSHAgentRequests = 4
	// DefaultSSHAgentWait bounds the wait for the host's reply.
	DefaultSSHAgentWait = 120 * time.Second
	// DefaultSSHAgentReadWait bounds the rest of a message once its first byte came.
	DefaultSSHAgentReadWait = 30 * time.Second
	// sshAgentWriteWait bounds the write of a reply to the client.
	sshAgentWriteWait = 30 * time.Second
)

// The message types of the SSH agent protocol that are used here.
const (
	sshAgentFailure           = 5
	sshAgentRequestIdentities = 11
	sshAgentIdentitiesAnswer  = 12
	sshAgentSignRequest       = 13
	sshAgentSignResponse      = 14
)

// sshAgent is the open SSH agent socket of one run.
type sshAgent struct {
	ln       *net.UnixListener
	path     string
	uid      int
	wait     time.Duration
	readWait time.Duration
	ctx      context.Context
	cancel   context.CancelFunc
	once     sync.Once
	conns    sync.WaitGroup
	done     chan struct{}

	mu      sync.Mutex
	open    int                   // connections being served
	lastID  int64                 // ids count up, so none is used twice
	pending map[int64]chan []byte // the requests in flight, by id

	log func(format string, a ...any)
	ask func(conn *net.UnixConn, message []byte) []byte // gives the reply to a message of a known type, or nil
}

// OnSSHAgentRequest sets the function that sends sshAgentRequest to the host. It returns
// false when it could not be sent; the request is then answered failure at once.
func (r *Runner) OnSSHAgentRequest(f func(proto.SSHAgentRequest) bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.onSSHAgent = f
}

// SSHAgentReply hands the host's reply to the request that waits for it. A reply for no
// waiting request (unknown, late or a repeat) is dropped.
func (r *Runner) SSHAgentReply(m proto.SSHAgentReply) {
	r.mu.Lock()
	s := r.sshAgent
	r.mu.Unlock()
	if s != nil {
		s.mu.Lock()
		ch, ok := s.pending[m.ID]
		delete(s.pending, m.ID)
		s.mu.Unlock()
		if ok {
			ch <- m.Message
			return
		}
	}
	r.cfg.Log("ssh agent reply %d: no request waits for it, dropped", m.ID)
}

// openSSHAgent opens Config.SSHAgentSocket for the agent's user. No path, or a socket that
// cannot be made, is logged and the run goes on without it and without SSH_AUTH_SOCK.
func (r *Runner) openSSHAgent(uid, gid int) {
	path := r.cfg.SSHAgentSocket
	if path == "" {
		return
	}
	ln, err := listenAccessSocket(path, uid, gid)
	if err != nil {
		r.cfg.Log("no ssh agent socket: %v", err)
		return
	}
	s := &sshAgent{
		ln: ln, path: path, uid: uid,
		wait: r.cfg.SSHAgentWait, readWait: r.cfg.SSHAgentReadWait,
		done: make(chan struct{}), pending: map[int64]chan []byte{}, log: r.cfg.Log,
	}
	s.ask = func(_ *net.UnixConn, message []byte) []byte { return r.askSSHAgent(s, message) }
	if s.wait <= 0 {
		s.wait = DefaultSSHAgentWait
	}
	if s.readWait <= 0 {
		s.readWait = DefaultSSHAgentReadWait
	}
	s.ctx, s.cancel = context.WithCancel(context.Background())
	r.mu.Lock()
	if r.sshAgent != nil || r.st == stateEnded {
		r.mu.Unlock()
		s.cancel()
		_ = ln.Close()
		_ = os.Remove(path)
		return
	}
	r.sshAgent = s
	r.mu.Unlock()
	go s.accept()
}

func (s *sshAgent) accept() {
	defer close(s.done)
	for {
		conn, err := s.ln.AcceptUnix()
		if err != nil {
			// Closed, or a socket fault: either way no more connections.
			return
		}
		if uid, err := socketPeerUID(conn); err != nil || uid != s.uid {
			s.log("ssh agent: a connection of another user was closed")
			_ = conn.Close()
			continue
		}
		s.mu.Lock()
		full := s.open >= SSHAgentConnections
		if !full {
			s.open++
		}
		s.mu.Unlock()
		if full {
			_ = conn.Close()
			continue
		}
		s.conns.Add(1)
		go func() {
			defer s.conns.Done()
			defer func() {
				_ = conn.Close()
				s.mu.Lock()
				s.open--
				s.mu.Unlock()
			}()
			// The run's end closes a connection that is reading or writing.
			stop := context.AfterFunc(s.ctx, func() { _ = conn.Close() })
			defer stop()
			s.serve(conn)
		}()
	}
}

// serveSSHAgent serves one connection, one message at a time, until it ends or sends a
// message that cannot be read.
func (s *sshAgent) serve(conn *net.UnixConn) {
	for {
		var head [4]byte
		// An idle connection may wait; the deadline starts with the first byte.
		if conn.SetReadDeadline(time.Time{}) != nil {
			return
		}
		if _, err := io.ReadFull(conn, head[:1]); err != nil {
			return
		}
		if conn.SetReadDeadline(time.Now().Add(s.readWait)) != nil {
			return
		}
		if _, err := io.ReadFull(conn, head[1:]); err != nil {
			return
		}
		length := binary.BigEndian.Uint32(head[:])
		if length < 1 || length > proto.SSHAgentBytes {
			// The stream cannot be followed any more.
			writeSSHAgent(conn, []byte{sshAgentFailure})
			return
		}
		message := make([]byte, length)
		if _, err := io.ReadFull(conn, message); err != nil {
			return
		}
		if !writeSSHAgent(conn, s.reply(conn, message)) {
			return
		}
	}
}

// reply answers a message. Only the two known types are asked, and only a reply of the type that fits goes back.
func (s *sshAgent) reply(conn *net.UnixConn, message []byte) []byte {
	var want byte
	switch message[0] {
	case sshAgentRequestIdentities:
		want = sshAgentIdentitiesAnswer
	case sshAgentSignRequest:
		want = sshAgentSignResponse
	default:
		return []byte{sshAgentFailure}
	}
	if reply := s.ask(conn, message); len(reply) > 0 && len(reply) <= proto.SSHAgentBytes && reply[0] == want {
		return reply
	}
	return []byte{sshAgentFailure}
}

// askSSHAgent returns the reply to one message: the host's, or a failure.
func (r *Runner) askSSHAgent(s *sshAgent, message []byte) []byte {
	r.mu.Lock()
	send := r.onSSHAgent
	r.mu.Unlock()
	if send == nil {
		return nil
	}
	ch := make(chan []byte, 1)
	s.mu.Lock()
	if len(s.pending) >= SSHAgentRequests {
		s.mu.Unlock()
		return nil
	}
	s.lastID++
	id := s.lastID
	s.pending[id] = ch
	s.mu.Unlock()
	defer func() {
		s.mu.Lock()
		delete(s.pending, id)
		s.mu.Unlock()
	}()
	// The wait is registered before the request is sent, so a reply cannot come first.
	if !send(proto.SSHAgentRequest{ID: id, Message: message}) {
		return nil
	}
	timer := time.NewTimer(s.wait)
	defer timer.Stop()
	select {
	case reply := <-ch:
		return reply
	case <-timer.C:
	case <-s.ctx.Done():
	}
	return nil
}

// writeSSHAgent writes one message with its length prefix.
func writeSSHAgent(conn *net.UnixConn, message []byte) bool {
	if conn.SetWriteDeadline(time.Now().Add(sshAgentWriteWait)) != nil {
		return false
	}
	out := binary.BigEndian.AppendUint32(make([]byte, 0, 4+len(message)), uint32(len(message)))
	_, err := conn.Write(append(out, message...))
	return err == nil
}

// sshAuthSock is the value of SSH_AUTH_SOCK: the socket's path while it is open, else empty.
func (r *Runner) sshAuthSock() string {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.sshAgent == nil {
		return ""
	}
	return r.sshAgent.path
}

// closeSSHAgent removes the socket, releases every wait and waits for the listener and its
// connections.
func (r *Runner) closeSSHAgent() {
	r.mu.Lock()
	s := r.sshAgent
	r.sshAgent = nil
	r.mu.Unlock()
	if s != nil {
		s.close()
	}
}

func (s *sshAgent) close() {
	s.once.Do(func() {
		s.cancel()
		_ = s.ln.Close()
		_ = os.Remove(s.path)
	})
	<-s.done
	s.conns.Wait()
}
