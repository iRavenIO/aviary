package inject

import (
	"errors"
	"net"
	"slices"
	"sync"

	"gitlab.com/koushamad/aviary/gateway/internal/policy"
)

// MaxLoopbackAnswerBytes bounds the bytes one upstream connection of the Mac
// loopback forward (amendment C71) may answer, head and body together. Spec
// is silent: an MCP answer is JSON or an event stream of modest size; 16 MiB
// leaves room for large tool results and stops a Mac server from flooding the
// VM. Past the bound the connection is cut and the exchange ends early.
const MaxLoopbackAnswerBytes = 16 << 20

// loopbackAnswerLimit is MaxLoopbackAnswerBytes; tests lower it.
var loopbackAnswerLimit int64 = MaxLoopbackAnswerBytes

// errLoopbackAnswerTooLarge ends a forward whose answer passed the bound.
var errLoopbackAnswerTooLarge = errors.New("the Mac loopback answer passed its size bound")

// loopbackConn is one upstream connection of the Mac loopback forward. It
// counts what it reads against the answer bound and leaves the server's set
// when it closes.
type loopbackConn struct {
	net.Conn
	s    *Server
	port int
	left int64 // read only by the one goroutine that reads the answer
	once sync.Once
}

func (c *loopbackConn) Read(b []byte) (int, error) {
	if c.left <= 0 {
		return 0, errLoopbackAnswerTooLarge
	}
	if int64(len(b)) > c.left {
		b = b[:c.left]
	}
	n, err := c.Conn.Read(b)
	c.left -= int64(n)
	return n, err
}

func (c *loopbackConn) Close() error {
	c.once.Do(func() {
		c.s.loopMu.Lock()
		delete(c.s.loops, c)
		c.s.loopMu.Unlock()
	})
	return c.Conn.Close()
}

// beforeLoopbackInsert runs in tests between the dial and the insert of
// trackLoopback, to switch the mode at exactly that point.
var beforeLoopbackInsert = func() {}

// trackLoopback wraps raw, an upstream connection to the Mac loopback on
// port, with the answer bound and notes it so a mode change can close it.
// It returns false, with raw closed, when the policy no longer forwards port.
//
// Review of group 2, point 3: setMode stores the new policy before it scans
// the set. The policy is read here after the insert, so a switch during the
// dial is seen either by that scan or by this check.
func (s *Server) trackLoopback(raw net.Conn, port int) (net.Conn, bool) {
	c := &loopbackConn{Conn: raw, s: s, port: port, left: loopbackAnswerLimit}
	beforeLoopbackInsert()
	s.loopMu.Lock()
	if s.loops == nil {
		s.loops = map[*loopbackConn]struct{}{}
	}
	s.loops[c] = struct{}{}
	s.loopMu.Unlock()
	if !forwards(s.st.Load().pol, port) {
		_ = c.Close()
		return nil, false
	}
	return c, true
}

// forwards reports whether p forwards the Mac loopback port.
func forwards(p policy.Policy, port int) bool {
	return p.Mode == policy.ModeAgentMcp && slices.Contains(p.LoopbackPorts, port)
}

// closeLoopbacks closes each upstream connection of the Mac loopback forward
// that next no longer forwards: every one when next is not agent-mcp, and
// those of a port next does not list otherwise (review of group 1, point a).
func (s *Server) closeLoopbacks(next policy.Policy) {
	s.loopMu.Lock()
	var doomed []*loopbackConn
	for c := range s.loops {
		if !forwards(next, c.port) {
			doomed = append(doomed, c)
		}
	}
	s.loopMu.Unlock()
	for _, c := range doomed {
		_ = c.Close()
	}
}
