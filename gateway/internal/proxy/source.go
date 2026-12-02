package proxy

import (
	"fmt"
	"net"

	"gitlab.com/koushamad/aviary/gateway/internal/netstack/handoff"
)

// HandoffSource takes the streams av-netstack hands off over a Unix stream
// socket (package handoff).
type HandoffSource struct {
	conn *net.UnixConn
}

// NewHandoffSource returns a source that reads hand-offs from conn.
func NewHandoffSource(conn *net.UnixConn) *HandoffSource {
	return &HandoffSource{conn: conn}
}

// Accept returns the next stream and its header. Any error means the
// channel has no reliable boundary any more; the caller stops.
func (s *HandoffSource) Accept() (handoff.Header, net.Conn, error) {
	h, f, err := handoff.Receive(s.conn)
	if err != nil {
		return handoff.Header{}, nil, err
	}
	c, err := net.FileConn(f)
	_ = f.Close()
	if err != nil {
		return handoff.Header{}, nil, fmt.Errorf("proxy: handed-off stream: %w", err)
	}
	return h, c, nil
}

// Close closes the channel, which ends a waiting Accept.
func (s *HandoffSource) Close() error { return s.conn.Close() }
