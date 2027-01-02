package client

import (
	"bufio"
	"context"
	"crypto/rand"
	"crypto/sha1" //nolint:gosec // RFC 6455 asks for it; nothing rests on it.
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"github.com/iRavenIO/aviary/go/record"
)

const (
	streamName  = "aviary.stream.v1alpha1"
	mostMessage = 65536
	window      = 1 << 20
	frameAllow  = 0x04
)

// Output has the bytes of the program, as they are. Whoever shows them to a person puts a [Clean] before the screen.
type Output struct {
	Stdout, Stderr io.Writer
	// Gap is told when the place no longer had some bytes. It may be nil.
	Gap func(bytes uint64)
}

var (
	errFrame = errors.New("the stream of the program cannot be read")
	errSink  = errors.New("the output cannot be written")
)

// Stream is the output of one run's program, from the oldest byte that the place still has.
type Stream struct {
	c    *Client
	id   string
	s    stream
	last atomic.Int64
	lost atomic.Bool
}

// NewStream makes the stream. It connects to nothing yet.
func (c *Client) NewStream(id string, to Output) *Stream {
	f := &Stream{c: c, id: id, s: stream{to: to}}
	f.s.moved = func() { f.last.Store(time.Now().UnixNano()) }
	gap := to.Gap
	f.s.to.Gap = func(bytes uint64) {
		f.lost.Store(true)
		if gap != nil {
			gap(bytes)
		}
	}
	return f
}

// Last is when the last frame came. It is the zero time before the first.
func (f *Stream) Last() time.Time {
	if at := f.last.Load(); at != 0 {
		return time.Unix(0, at)
	}
	return time.Time{}
}

// Whole says whether no byte is known to be lost so far.
func (f *Stream) Whole() bool { return !f.lost.Load() }

// Final says whether an error of Follow stays, however often one tries: the output has nowhere to go.
func Final(err error) bool { return errors.Is(err, errSink) || errors.Is(err, errRun) }

// Follow gives the output until the program is over. It sends no input. After a break it goes on where it was, and so does
// the next call after an error.
func (f *Stream) Follow(ctx context.Context) error {
	c, id, s := f.c, f.id, &f.s
	if !record.IsRunID(id) {
		return errRun
	}
	for {
		before, over := s.at, false
		err := c.again(ctx, func() error {
			err := c.attach(ctx, id, s)
			if err == nil {
				over = true
			} else if s.at != before && passing(err) {
				return nil // something came, so the tries begin again
			}
			return err
		})
		if err != nil || over {
			return err
		}
	}
}

// Attach is Follow with one try and no waits of its own, for who asks before the program has started.
func (f *Stream) Attach(ctx context.Context) error {
	if !record.IsRunID(f.id) {
		return errRun
	}
	return f.c.attach(ctx, f.id, &f.s)
}

// stream is what outlives one connection: how much of the output and of the error output was given on.
type stream struct {
	to     Output
	at     [3]uint64
	allow  [3]uint64
	attach bool
	moved  func()
}

func (c *Client) attach(ctx context.Context, id string, s *stream) error {
	// The first time as well: what is no longer there then comes as a gap.
	query := url.Values{"stdout_position": {strconv.FormatUint(s.at[1], 10)}, "stderr_position": {strconv.FormatUint(s.at[2], 10)}}
	line, err := c.open(ctx, "/runs/"+id+"/terminal", query)
	if err != nil {
		return err
	}
	defer func() { _ = line.Close() }()
	defer context.AfterFunc(ctx, func() { _ = line.Close() })()
	from := newLively(line)
	defer from.timer.Stop()
	s.attach, s.allow = false, [3]uint64{}
	socket := &socket{r: bufio.NewReader(from), w: line}
	for {
		message, err := socket.read()
		if err != nil {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			return err
		}
		s.moved()
		over, err := s.take(message, socket)
		if err != nil || over {
			return err
		}
	}
}

// open asks for the stream of a terminal or an exec and gives the line below it.
func (c *Client) open(ctx context.Context, path string, query url.Values) (io.ReadWriteCloser, error) {
	return c.openAs(ctx, streamName, path, query)
}

// openAs asks for a WebSocket with one subprotocol and gives the connection below it.
func (c *Client) openAs(ctx context.Context, protocol, path string, query url.Values) (io.ReadWriteCloser, error) {
	r, err := c.request(ctx, http.MethodGet, path, query, nil, "")
	if err != nil {
		return nil, err
	}
	nonce := make([]byte, 16)
	_, _ = rand.Read(nonce) // it never fails
	key := base64.StdEncoding.EncodeToString(nonce)
	r.Header.Set("Connection", "Upgrade")
	r.Header.Set("Upgrade", "websocket")
	r.Header.Set("Sec-WebSocket-Version", "13")
	r.Header.Set("Sec-WebSocket-Key", key)
	r.Header.Set("Sec-WebSocket-Protocol", protocol)
	w, err := c.send(r, http.StatusSwitchingProtocols)
	if err != nil {
		return nil, err
	}
	line, both := w.Body.(io.ReadWriteCloser)
	if !both {
		_ = w.Body.Close()
		return nil, errFrame
	}
	sum := sha1.Sum([]byte(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")) //nolint:gosec // see the import
	if w.Header.Get("Sec-WebSocket-Accept") != base64.StdEncoding.EncodeToString(sum[:]) ||
		w.Header.Get("Sec-WebSocket-Protocol") != protocol || w.Header.Get("Sec-WebSocket-Extensions") != "" {
		_ = line.Close()
		return nil, errFrame
	}
	return line, nil
}

// take reads one frame of the server.
func (s *stream) take(message []byte, socket *socket) (over bool, err error) {
	if len(message) == 0 {
		return false, errFrame
	}
	kind, rest := message[0], message[1:]
	if (kind == 0x81) == s.attach {
		return false, errFrame // attached comes first, and once
	}
	switch kind {
	case 0x81:
		var a struct {
			Terminal bool   `json:"terminal"`
			Stdout   uint64 `json:"stdout_position"`
			Stderr   uint64 `json:"stderr_position"`
		}
		if json.Unmarshal(rest, &a) != nil {
			return false, errFrame
		}
		s.attach = true
		if err := s.permit(1, max(s.at[1], a.Stdout), socket); err != nil || a.Terminal {
			return false, err
		}
		return false, s.permit(2, max(s.at[2], a.Stderr), socket)
	case 0x82, 0x83:
		i := int(kind - 0x81)
		if len(rest) < 9 || binary.BigEndian.Uint64(rest) != s.at[i] {
			return false, errFrame
		}
		sink := []io.Writer{nil, s.to.Stdout, s.to.Stderr}[i]
		if _, err := sink.Write(rest[8:]); err != nil {
			return false, fmt.Errorf("%w: %v", errSink, err)
		}
		s.at[i] += uint64(len(rest) - 8)
		if s.at[i]+window/2 > s.allow[i] {
			return false, s.permit(i, s.at[i], socket)
		}
	case 0x84:
		if len(rest) != 17 || rest[0] != 1 && rest[0] != 2 {
			return false, errFrame
		}
		i, from, to := rest[0], binary.BigEndian.Uint64(rest[1:]), binary.BigEndian.Uint64(rest[9:])
		if from != s.at[i] || to <= from {
			return false, errFrame
		}
		s.lost(to - from)
		s.at[i] = to
		return false, s.permit(int(i), to, socket)
	case 0x86:
		if len(rest) != 9 || rest[0] != 1 && rest[0] != 2 || binary.BigEndian.Uint64(rest[1:]) != s.at[rest[0]] {
			return false, errFrame
		}
	case 0x87:
		return true, nil
	case 0x88:
		var form struct {
			Error Error `json:"error"`
		}
		if json.Unmarshal(rest, &form) != nil {
			return false, errFrame
		}
		if form.Error.Code == "unavailable" || form.Error.Code == "log_unavailable" {
			form.Error.Status = http.StatusServiceUnavailable
		}
		return false, &form.Error
	}
	return false, nil // accept, and what a later version adds
}

func (s *stream) lost(bytes uint64) {
	if s.to.Gap != nil {
		s.to.Gap(bytes)
	}
}

// permit lets the server send a window of bytes more. A lower number than the last one is a fault.
func (s *stream) permit(i int, from uint64, socket *socket) error {
	if from+window <= s.allow[i] {
		return nil
	}
	s.allow[i] = from + window
	return socket.write(0x2, binary.BigEndian.AppendUint64([]byte{frameAllow, byte(i)}, s.allow[i]))
}

// socket is the part of RFC 6455 that this stream needs, on the side of the client.
type socket struct {
	r  *bufio.Reader
	mu sync.Mutex // a pong goes out beside what is typed
	w  io.Writer
	// giveUp, if there is one, is called when the other end does not take a frame within limit.
	giveUp func()
	limit  time.Duration
}

func (s *socket) write(kind byte, data []byte) error {
	if len(data) >= mostMessage { // 65,535 fit in the short form of the length
		return errFrame
	}
	frame := make([]byte, 0, 8+len(data))
	if len(data) > 125 {
		frame = binary.BigEndian.AppendUint16(append(frame, 0x80|kind, 0x80|126), uint16(len(data))) //nolint:gosec // see above
	} else {
		frame = append(frame, 0x80|kind, 0x80|byte(len(data)))
	}
	var mask [4]byte
	_, _ = rand.Read(mask[:]) // it never fails
	frame = append(frame, mask[:]...)
	for i, b := range data {
		frame = append(frame, b^mask[i%4])
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.giveUp != nil {
		defer time.AfterFunc(s.limit, s.giveUp).Stop()
	}
	// A connection on which nothing can be sent ends the reading as well, after what is still there to read.
	_, _ = s.w.Write(frame)
	return nil
}

// read gives the next whole message. It answers a ping. A line that ends before the program did is a break.
func (s *socket) read() ([]byte, error) {
	var message []byte
	begun := false
	for {
		var head [2]byte
		if _, err := io.ReadFull(s.r, head[:]); err != nil {
			return nil, io.ErrUnexpectedEOF
		}
		last, kind, size := head[0]&0x80 != 0, head[0]&0x0f, uint64(head[1])
		if head[0]&0x70 != 0 || head[1]&0x80 != 0 {
			return nil, errFrame
		}
		if wide := map[uint64]int{126: 2, 127: 8}[size]; wide > 0 {
			var number [8]byte
			if _, err := io.ReadFull(s.r, number[8-wide:]); err != nil {
				return nil, io.ErrUnexpectedEOF
			}
			size = binary.BigEndian.Uint64(number[:])
		}
		if size > mostMessage || uint64(len(message))+size > mostMessage || kind >= 8 && (size > 125 || !last) {
			return nil, errFrame
		}
		data := make([]byte, size)
		if _, err := io.ReadFull(s.r, data); err != nil {
			return nil, io.ErrUnexpectedEOF
		}
		switch kind {
		case 0x0, 0x2:
			if (kind == 0x0) != begun {
				return nil, errFrame
			}
			begun, message = true, append(message, data...)
			if last {
				return message, nil
			}
		case 0x8:
			if len(data) >= 2 && binary.BigEndian.Uint16(data) == 1008 {
				return nil, errFrame
			}
			return nil, io.ErrUnexpectedEOF
		case 0x9:
			if err := s.write(0xA, data); err != nil {
				return nil, err
			}
		case 0xA:
		default:
			return nil, errFrame
		}
	}
}
