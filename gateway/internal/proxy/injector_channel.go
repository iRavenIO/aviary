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
// sent in one call with exactly one descriptor attached. av-injector answers
// each message it accepts with the one byte streamAck.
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
//
// macOS loses a Unix socket that its sender closes while the socket still
// waits in the channel: the receiver gets a descriptor that reads end of
// file, and the bytes written into the stream are gone (found on a real VM,
// M3 task 22, when av-injector was slow to pick a stream up). So av-proxy
// keeps its copy of the sent end until av-injector answers the message with
// one streamAck byte on the channel. Answers come in the order of the
// messages.
type InjectorChannel struct {
	mu     sync.Mutex
	conn   *net.UnixConn
	broken bool
	// unacked holds the sent ends av-injector has not answered for yet,
	// oldest first.
	unacked []int
}

// streamAck is what av-injector writes on the channel for each stream it
// took.
const streamAck = 'K'

// NewInjectorChannel returns an InjectorChannel on conn.
func NewInjectorChannel(conn *net.UnixConn) *InjectorChannel {
	c := &InjectorChannel{conn: conn}
	go c.readAcks()
	return c
}

// readAcks closes one held end for every answer byte. When the channel ends
// or carries anything else, it marks the channel broken and closes the rest.
func (c *InjectorChannel) readAcks() {
	one := make([]byte, 1)
	for {
		n, err := c.conn.Read(one)
		c.mu.Lock()
		if err != nil || n != 1 || one[0] != streamAck || len(c.unacked) == 0 {
			c.broken = true
			for _, fd := range c.unacked {
				_ = syscall.Close(fd)
			}
			c.unacked = nil
			c.mu.Unlock()
			return
		}
		_ = syscall.Close(c.unacked[0])
		c.unacked = c.unacked[1:]
		c.mu.Unlock()
	}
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

// send passes fd to av-injector and takes it over: it is closed when
// av-injector answers, or here when the send fails.
func (c *InjectorChannel) send(fd int) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.broken {
		_ = syscall.Close(fd)
		return ErrInjectorChannel
	}
	n, _, err := c.conn.WriteMsgUnix([]byte(streamMessage), syscall.UnixRights(fd), nil)
	if err != nil || n != len(streamMessage) {
		c.broken = true
		_ = syscall.Close(fd)
		return ErrInjectorChannel
	}
	c.unacked = append(c.unacked, fd)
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
	// Tell av-proxy that the stream is held here, so it can close its copy.
	if n, err := conn.Write([]byte{streamAck}); err != nil || n != 1 {
		return nil, ErrInjectorChannel
	}
	f := os.NewFile(uintptr(fds[0]), "injector-stream")
	fds = nil
	return f, nil
}
