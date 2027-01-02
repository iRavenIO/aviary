// Package passfd hands a stream to the process at the other end of a Unix socket, with its descriptor.
package passfd

import (
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"sync"
	"syscall"
)

// Message is what goes with each stream: four bytes, sent in one call with
// exactly one descriptor attached. The receiver answers each message that it
// accepts with the one byte Ack.
const Message = "AVPS"

// Channel errors.
var (
	ErrChannel = errors.New("passfd: the channel to the other process is broken")
	ErrMessage = errors.New("passfd: message refused")
	// ErrUnavailable means one stream could not be made, most often
	// because the process ran out of descriptors (EMFILE, ENFILE, ENOBUFS).
	// It fails that one request only; the channel stays usable.
	ErrUnavailable = errors.New("passfd: no stream for this request")
)

// Socketpair makes the pair for one stream. Tests replace it to make the
// call fail as it does when descriptors run out.
var Socketpair = syscall.Socketpair

// Channel opens streams over the channel to the receiver. It is safe
// for concurrent use. After a failed send it refuses every later one.
//
// macOS loses a Unix socket that its sender closes while the socket still
// waits in the channel: the receiver gets a descriptor that reads end of
// file, and the bytes written into the stream are gone (found on a real VM,
// when the receiver was slow to pick a stream up). So the sender
// keeps its copy of the sent end until the receiver answers the message with
// one Ack byte on the channel. Answers come in the order of the
// messages.
type Channel struct {
	mu     sync.Mutex
	conn   *net.UnixConn
	broken bool
	// unacked holds the sent ends the receiver has not answered for yet,
	// oldest first.
	unacked []int
}

// Ack is what the receiver writes on the channel for each stream it
// took.
const Ack = 'K'

// New returns an Channel on conn.
func New(conn *net.UnixConn) *Channel {
	c := &Channel{conn: conn}
	go c.readAcks()
	return c
}

// readAcks closes one held end for every answer byte. When the channel ends
// or carries anything else, it marks the channel broken and closes the rest.
func (c *Channel) readAcks() {
	one := make([]byte, 1)
	for {
		n, err := c.conn.Read(one)
		c.mu.Lock()
		if err != nil || n != 1 || one[0] != Ack || len(c.unacked) == 0 {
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

// Open makes a stream, hands one end to the receiver and returns the other.
// A stream that cannot be made locally returns ErrUnavailable; only a
// failed send on the channel returns ErrChannel.
func (c *Channel) Open() (net.Conn, error) {
	fds, err := Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err != nil {
		return nil, fmt.Errorf("%w: socket pair: %w", ErrUnavailable, err)
	}
	syscall.CloseOnExec(fds[0])
	syscall.CloseOnExec(fds[1])
	local := os.NewFile(uintptr(fds[0]), "stream")
	err = c.send(fds[1])
	if err != nil {
		_ = local.Close()
		return nil, err
	}
	conn, err := net.FileConn(local)
	_ = local.Close()
	if err != nil {
		// The other end already went to the receiver, which sees it end.
		return nil, fmt.Errorf("%w: stream: %w", ErrUnavailable, err)
	}
	return conn, nil
}

// send passes fd to the receiver and takes it over: it is closed when
// the receiver answers, or here when the send fails.
func (c *Channel) send(fd int) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.broken {
		_ = syscall.Close(fd)
		return ErrChannel
	}
	n, _, err := c.conn.WriteMsgUnix([]byte(Message), syscall.UnixRights(fd), nil)
	if err != nil || n != len(Message) {
		c.broken = true
		_ = syscall.Close(fd)
		return ErrChannel
	}
	c.unacked = append(c.unacked, fd)
	return nil
}

// Receive reads the next stream from the channel, for
// the receiver. It returns io.EOF when the channel ends between messages. On
// any other error the channel has no reliable boundary any more and the
// caller must stop reading it. Every descriptor that came with a refused
// message is closed.
func Receive(conn *net.UnixConn) (*os.File, error) {
	var fds []int
	defer func() {
		for _, fd := range fds {
			_ = syscall.Close(fd)
		}
	}()
	buf := make([]byte, len(Message))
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
			return nil, ErrChannel
		}
	}
	if string(buf) != Message {
		return nil, ErrMessage
	}
	if truncated || len(fds) != 1 {
		return nil, ErrMessage
	}
	kind, err := syscall.GetsockoptInt(fds[0], syscall.SOL_SOCKET, syscall.SO_TYPE)
	if err != nil || kind != syscall.SOCK_STREAM {
		return nil, ErrMessage
	}
	// Tell the sender that the stream is held here, so it can close its copy.
	if n, err := conn.Write([]byte{Ack}); err != nil || n != 1 {
		return nil, ErrChannel
	}
	f := os.NewFile(uintptr(fds[0]), "stream")
	fds = nil
	return f, nil
}
