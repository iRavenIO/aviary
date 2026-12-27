package proxy

import (
	"errors"
	"io"
	"net"
	"sync/atomic"
	"time"
)

// countConn counts the bytes read from and written to the guest's stream.
type countConn struct {
	net.Conn
	up   atomic.Uint64
	down atomic.Uint64
}

func (c *countConn) Read(p []byte) (int, error) {
	n, err := c.Conn.Read(p)
	c.up.Add(uint64(n))
	return n, err
}

func (c *countConn) Write(p []byte) (int, error) {
	n, err := c.Conn.Write(p)
	c.down.Add(uint64(n))
	return n, err
}

// prefixConn replays the bytes the sniffer read before the rest of the
// stream.
type prefixConn struct {
	net.Conn
	r io.Reader
}

func (c *prefixConn) Read(p []byte) (int, error) { return c.r.Read(p) }

// idleConn ends a stream that moves no byte for IdleTimeout. While on is
// false the caller sets the deadlines itself (the header read of HTTP/1.1).
type idleConn struct {
	net.Conn
	idle time.Duration
	on   atomic.Bool
}

func (c *idleConn) Read(p []byte) (int, error) {
	if c.on.Load() {
		_ = c.SetReadDeadline(time.Now().Add(c.idle))
	}
	return c.Conn.Read(p)
}

func (c *idleConn) Write(p []byte) (int, error) {
	if c.on.Load() {
		d := time.Now().Add(c.idle)
		_ = c.SetWriteDeadline(d)
		// Bytes going to the guest are activity too: a guest that waits
		// for a long answer is not idle.
		_ = c.SetReadDeadline(d)
	}
	return c.Conn.Write(p)
}

// idleReader is the injector side of IdleTimeout: an upstream that sends no
// byte for that long ends the exchange.
type idleReader struct {
	c    net.Conn
	idle time.Duration
}

func (r idleReader) Read(p []byte) (int, error) {
	_ = r.c.SetReadDeadline(time.Now().Add(r.idle))
	return r.c.Read(p)
}

// countReader counts the bytes read through it.
type countReader struct {
	r io.Reader
	n int64
}

func (c *countReader) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	c.n += int64(n)
	return n, err
}

// countWriter counts the bytes written through it and passes Flush on.
type countWriter struct {
	w io.Writer
	n atomic.Int64
}

func (c *countWriter) Write(p []byte) (int, error) {
	n, err := c.w.Write(p)
	c.n.Add(int64(n))
	return n, err
}

func (c *countWriter) Flush() error {
	if f, ok := c.w.(interface{ Flush() error }); ok {
		return f.Flush()
	}
	return nil
}

// errBodyTooLarge ends a streamed body that passes the rule's limit.
var errBodyTooLarge = errors.New("proxy: body over the rule's limit")

// limitReader fails once more than max bytes have passed.
type limitReader struct {
	r    io.Reader
	left int64
}

func (l *limitReader) Read(p []byte) (int, error) {
	n, err := l.r.Read(p)
	l.left -= int64(n)
	if l.left < 0 {
		return 0, errBodyTooLarge
	}
	return n, err
}
