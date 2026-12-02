package proxy

import (
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"sync"
	"syscall"
)

// The injector channel is a Unix stream socket between av-proxy and
// av-injector that aviaryd made. For every request av-proxy makes a new Unix
// stream socket pair, sends one end over the channel and writes the
// InjectorHeader and the canonical request into the other end, then reads
// the answer from it. A message on the channel is the four bytes "AVPS"
// sent in one call with exactly one descriptor attached.
const streamMessage = "AVPS"

// Channel errors.
var (
	ErrInjectorChannel = errors.New("proxy: channel to av-injector is broken")
	ErrInjectorMessage = errors.New("proxy: injector channel message refused")
	// ErrStreamUnavailable means one stream could not be made, most often
	// because the process ran out of descriptors (EMFILE, ENFILE, ENOBUFS).
	// It fails that one request only; the channel stays usable (review
	// finding B2-3).
	ErrStreamUnavailable = errors.New("proxy: no stream to av-injector for this request")
)

// socketpair makes the pair for one stream. Tests replace it to make the
// call fail as it does when descriptors run out.
var socketpair = syscall.Socketpair

// Injector opens one stream to av-injector per request.
type Injector interface {
	Open() (net.Conn, error)
}

// InjectorChannel opens streams over the channel to av-injector. It is safe
// for concurrent use. After a failed send it refuses every later one.
type InjectorChannel struct {
	mu     sync.Mutex
	conn   *net.UnixConn
	broken bool
}

// NewInjectorChannel returns an InjectorChannel on conn.
func NewInjectorChannel(conn *net.UnixConn) *InjectorChannel {
	return &InjectorChannel{conn: conn}
}

// Open makes a stream, hands one end to av-injector and returns the other.
// A stream that cannot be made locally returns ErrStreamUnavailable; only a
// failed send on the channel returns ErrInjectorChannel.
func (c *InjectorChannel) Open() (net.Conn, error) {
	fds, err := socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err != nil {
		return nil, fmt.Errorf("%w: socket pair: %w", ErrStreamUnavailable, err)
	}
	syscall.CloseOnExec(fds[0])
	syscall.CloseOnExec(fds[1])
	local := os.NewFile(uintptr(fds[0]), "injector-stream")
	err = c.send(fds[1])
	_ = syscall.Close(fds[1])
	if err != nil {
		_ = local.Close()
		return nil, err
	}
	conn, err := net.FileConn(local)
	_ = local.Close()
	if err != nil {
		// The other end already went to av-injector, which sees it end.
		return nil, fmt.Errorf("%w: injector stream: %w", ErrStreamUnavailable, err)
	}
	return conn, nil
}

func (c *InjectorChannel) send(fd int) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.broken {
		return ErrInjectorChannel
	}
	n, _, err := c.conn.WriteMsgUnix([]byte(streamMessage), syscall.UnixRights(fd), nil)
	if err != nil || n != len(streamMessage) {
		c.broken = true
		return ErrInjectorChannel
	}
	return nil
}

// ReceiveInjectorStream reads the next stream from the channel, for
// av-injector. It returns io.EOF when the channel ends between messages. On
// any other error the channel has no reliable boundary any more and the
// caller must stop reading it. Every descriptor that came with a refused
// message is closed.
func ReceiveInjectorStream(conn *net.UnixConn) (*os.File, error) {
	var fds []int
	defer func() {
		for _, fd := range fds {
			_ = syscall.Close(fd)
		}
	}()
	buf := make([]byte, len(streamMessage))
	oob := make([]byte, syscall.CmsgSpace(4*8))
	truncated := false
	for got := 0; got < len(buf); {
		n, oobn, flags, _, err := conn.ReadMsgUnix(buf[got:], oob)
		if oobn > 0 {
			msgs, perr := syscall.ParseSocketControlMessage(oob[:oobn])
			if perr != nil {
				truncated = true
			}
			for i := range msgs {
				more, ferr := syscall.ParseUnixRights(&msgs[i])
				if ferr != nil {
					truncated = true
					continue
				}
				for _, fd := range more {
					syscall.CloseOnExec(fd)
				}
				fds = append(fds, more...)
			}
		}
		if flags&syscall.MSG_CTRUNC != 0 {
			truncated = true
		}
		got += n
		if err != nil || n == 0 {
			if got == 0 && (err == nil || errors.Is(err, io.EOF)) {
				return nil, io.EOF
			}
			return nil, ErrInjectorChannel
		}
	}
	if string(buf) != streamMessage {
		return nil, ErrInjectorMessage
	}
	if truncated || len(fds) != 1 {
		return nil, ErrInjectorMessage
	}
	kind, err := syscall.GetsockoptInt(fds[0], syscall.SOL_SOCKET, syscall.SO_TYPE)
	if err != nil || kind != syscall.SOCK_STREAM {
		return nil, ErrInjectorMessage
	}
	f := os.NewFile(uintptr(fds[0]), "injector-stream")
	fds = nil
	return f, nil
}
