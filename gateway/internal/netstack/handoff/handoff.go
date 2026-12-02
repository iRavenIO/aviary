// Package handoff is how av-netstack hands one TCP stream to av-proxy (plan
// ruling G2, spec 10.2 and 14.4).
//
// aviaryd makes a Unix stream socket pair and gives one end to each helper.
// For every stream it hands over, av-netstack makes a new Unix stream socket
// pair, sends one end over that channel with a header, and copies the guest's
// bytes through the other end. A message on the channel is a two-byte
// big-endian length, then the header, sent in one call with exactly one
// descriptor attached.
//
// The header is small and strict:
//
//	magic "AVNS" | version 1 | id, 8 bytes | IPv4 address, 4 bytes |
//	port, 2 bytes | name length, 1 byte | name
//
// All numbers are big-endian. The id is the connection id av-proxy records
// the stream under, so ids are unique across both helpers of a run. The
// name is empty for a stream to a direct address (spec 10.3: "no name:
// direct address").
//
// This package imports no network stack, so av-proxy can use it without
// taking in the frame parser.
package handoff

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"strings"
	"sync"
	"syscall"

	"gitlab.com/koushamad/aviary/gateway/internal/policy"
)

// Header layout.
const (
	magic   = "AVNS"
	version = 1
	// fixedBytes is the header without the name.
	fixedBytes = len(magic) + 1 + 8 + 4 + 2 + 1
	// MaxNameBytes is the longest name (spec 10.4 host names).
	MaxNameBytes = 253
	// MaxHeaderBytes is the longest header.
	MaxHeaderBytes = fixedBytes + MaxNameBytes
	// maxID keeps ids inside the safe integers of the record wire.
	maxID = 1<<53 - 1
	// lengthBytes is the size of the length before each header.
	lengthBytes = 2
)

// Errors of this package. They never quote the bytes they refuse.
var (
	ErrHeader      = errors.New("handoff: header refused")
	ErrDescriptor  = errors.New("handoff: not exactly one stream socket attached")
	ErrChannelDown = errors.New("handoff: channel to av-proxy is broken")
	// ErrSendFailed: one stream could not be handed over; the channel is
	// still whole and the next stream is tried.
	ErrSendFailed = errors.New("handoff: av-proxy did not take the stream")
)

// Header describes one stream.
type Header struct {
	// ID is the connection id, 1 to 2^53 - 1.
	ID uint64
	// Name is the canonical host name the guest resolved, or empty.
	Name string
	// Addr is the IPv4 destination the guest connected to.
	Addr netip.Addr
	// Port is the destination port.
	Port uint16
}

// Validate checks every field.
func (h Header) Validate() error {
	if h.ID == 0 || h.ID > maxID {
		return fmt.Errorf("%w: id out of range", ErrHeader)
	}
	if !h.Addr.Is4() {
		return fmt.Errorf("%w: address is not IPv4", ErrHeader)
	}
	if h.Port == 0 {
		return fmt.Errorf("%w: port zero", ErrHeader)
	}
	if h.Name == "" {
		return nil
	}
	if len(h.Name) > MaxNameBytes {
		return fmt.Errorf("%w: name too long", ErrHeader)
	}
	c, addr, err := policy.CanonicalHost(h.Name)
	if err != nil || addr.IsValid() || c != h.Name || strings.Contains(c, "*") ||
		c == "localhost" || strings.HasSuffix(c, ".localhost") {
		return fmt.Errorf("%w: name is not a canonical host name", ErrHeader)
	}
	return nil
}

// Marshal returns the header bytes.
func (h Header) Marshal() ([]byte, error) {
	if err := h.Validate(); err != nil {
		return nil, err
	}
	b := make([]byte, 0, fixedBytes+len(h.Name))
	b = append(b, magic...)
	b = append(b, version)
	b = binary.BigEndian.AppendUint64(b, h.ID)
	a := h.Addr.As4()
	b = append(b, a[:]...)
	b = binary.BigEndian.AppendUint16(b, h.Port)
	b = append(b, byte(len(h.Name)))
	return append(b, h.Name...), nil
}

// Unmarshal parses exactly one header and refuses anything else.
func Unmarshal(b []byte) (Header, error) {
	if len(b) < fixedBytes || len(b) > MaxHeaderBytes {
		return Header{}, fmt.Errorf("%w: wrong length", ErrHeader)
	}
	if !bytes.Equal(b[:len(magic)], []byte(magic)) {
		return Header{}, fmt.Errorf("%w: wrong magic", ErrHeader)
	}
	p := b[len(magic):]
	if p[0] != version {
		return Header{}, fmt.Errorf("%w: unknown version", ErrHeader)
	}
	h := Header{
		ID:   binary.BigEndian.Uint64(p[1:9]),
		Addr: netip.AddrFrom4([4]byte(p[9:13])),
		Port: binary.BigEndian.Uint16(p[13:15]),
	}
	n := int(p[15])
	if len(p[16:]) != n {
		return Header{}, fmt.Errorf("%w: name length does not match", ErrHeader)
	}
	h.Name = string(p[16:])
	if err := h.Validate(); err != nil {
		return Header{}, err
	}
	return h, nil
}

// Sender hands streams to av-proxy over one channel. It is safe for
// concurrent use.
//
// A send that wrote nothing and failed for a passing reason (for example
// ENOBUFS) refuses only that stream, with ErrSendFailed; the next send tries
// again (review B1-7). The channel is broken for good, and every later send
// refused with ErrChannelDown, only when av-proxy's end is gone (EPIPE,
// ECONNRESET, ENOTCONN, a closed descriptor) or when part of a message was
// written, since the stream then holds half a message.
type Sender struct {
	mu     sync.Mutex
	conn   *net.UnixConn
	write  func(b, oob []byte) (int, error)
	broken bool
}

// NewSender returns a Sender on the channel to av-proxy.
func NewSender(conn *net.UnixConn) *Sender {
	return &Sender{conn: conn, write: func(b, oob []byte) (int, error) {
		n, _, err := conn.WriteMsgUnix(b, oob, nil)
		return n, err
	}}
}

// Open makes a new stream for h, hands one end to av-proxy and returns the
// other end.
func (s *Sender) Open(h Header) (net.Conn, error) {
	msg, err := h.Marshal()
	if err != nil {
		return nil, err
	}
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err != nil {
		return nil, fmt.Errorf("handoff: socket pair: %w", err)
	}
	syscall.CloseOnExec(fds[0])
	syscall.CloseOnExec(fds[1])
	local := os.NewFile(uintptr(fds[0]), "stream")
	err = s.send(msg, fds[1])
	_ = syscall.Close(fds[1])
	if err != nil {
		_ = local.Close()
		return nil, err
	}
	c, err := net.FileConn(local)
	_ = local.Close()
	if err != nil {
		return nil, fmt.Errorf("handoff: stream: %w", err)
	}
	return c, nil
}

func (s *Sender) send(header []byte, fd int) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.broken {
		return ErrChannelDown
	}
	msg := binary.BigEndian.AppendUint16(make([]byte, 0, lengthBytes+len(header)), uint16(len(header)))
	msg = append(msg, header...)
	n, err := s.write(msg, syscall.UnixRights(fd))
	switch {
	case err == nil && n == len(msg):
		return nil
	case n > 0 || channelGone(err):
		s.broken = true
		return ErrChannelDown
	default:
		return ErrSendFailed
	}
}

// channelGone reports whether err means av-proxy's end of the channel, or
// the descriptor itself, is gone.
func channelGone(err error) bool {
	return errors.Is(err, syscall.EPIPE) || errors.Is(err, syscall.ECONNRESET) ||
		errors.Is(err, syscall.ENOTCONN) || errors.Is(err, syscall.EBADF) ||
		errors.Is(err, net.ErrClosed) || errors.Is(err, os.ErrClosed)
}

// Receive reads the next stream from the channel, for av-proxy. It returns
// io.EOF when the channel ends between messages. On any other error the
// channel has no reliable message boundary any more and the caller must stop
// reading it. Every descriptor that arrived with a refused message is closed.
func Receive(conn *net.UnixConn) (Header, *os.File, error) {
	r := receiver{conn: conn}
	defer r.closeAll()
	var lb [lengthBytes]byte
	if err := r.read(lb[:], true); err != nil {
		return Header{}, nil, err
	}
	size := int(binary.BigEndian.Uint16(lb[:]))
	if size < fixedBytes || size > MaxHeaderBytes {
		return Header{}, nil, fmt.Errorf("%w: wrong length", ErrHeader)
	}
	buf := make([]byte, size)
	if err := r.read(buf, false); err != nil {
		return Header{}, nil, err
	}
	if r.truncated || len(r.fds) != 1 {
		return Header{}, nil, ErrDescriptor
	}
	h, err := Unmarshal(buf)
	if err != nil {
		return Header{}, nil, err
	}
	kind, err := syscall.GetsockoptInt(r.fds[0], syscall.SOL_SOCKET, syscall.SO_TYPE)
	if err != nil || kind != syscall.SOCK_STREAM {
		return Header{}, nil, ErrDescriptor
	}
	f := os.NewFile(uintptr(r.fds[0]), "handed-stream")
	r.fds = nil
	return h, f, nil
}

// receiver reads exactly the bytes of one message, so it never takes the
// descriptor of the next one, and keeps every descriptor that arrives.
type receiver struct {
	conn      *net.UnixConn
	fds       []int
	truncated bool
}

// maxAttached is how many descriptors a read takes in at most; more than
// one in a message is refused, but each must be received to be closed.
const maxAttached = 8

func (r *receiver) read(buf []byte, first bool) error {
	oob := make([]byte, syscall.CmsgSpace(4*maxAttached))
	for got := 0; got < len(buf); {
		n, oobn, flags, _, err := r.conn.ReadMsgUnix(buf[got:], oob)
		if oobn > 0 {
			msgs, perr := syscall.ParseSocketControlMessage(oob[:oobn])
			if perr != nil {
				r.truncated = true
			}
			for _, m := range msgs {
				fds, ferr := syscall.ParseUnixRights(&m)
				if ferr != nil {
					r.truncated = true
					continue
				}
				for _, fd := range fds {
					syscall.CloseOnExec(fd)
				}
				r.fds = append(r.fds, fds...)
			}
		}
		if flags&syscall.MSG_CTRUNC != 0 {
			r.truncated = true
		}
		got += n
		if err != nil {
			if errors.Is(err, io.EOF) && first && got == 0 {
				return io.EOF
			}
			return fmt.Errorf("%w: %v", ErrChannelDown, err)
		}
		if n == 0 {
			if first && got == 0 {
				return io.EOF
			}
			return ErrChannelDown
		}
	}
	return nil
}

func (r *receiver) closeAll() {
	for _, fd := range r.fds {
		_ = syscall.Close(fd)
	}
	r.fds = nil
}
