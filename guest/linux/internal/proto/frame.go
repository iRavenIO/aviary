// Package proto is the guest side of the vsock wire format of spec 14.3 for
// M1: frames, the control messages of build VMs, the events channel and the
// outbox that sends unacknowledged events again after a reconnect.
//
// The Swift side is AviaryKit's Guest folder. The fixtures in
// tests/fixtures/vsock/ bind both sides (plan ruling R1): every fixture must
// give the same value or the same refusal here and there.
//
// Everything that comes from the host is read as hostile input (spec 6.2
// B1): lengths are checked before memory is reserved, and the JSON reader
// refuses everything the standard leaves to the reader.
package proto

import (
	"errors"
	"fmt"
	"io"
)

// Frame sizes (spec 7.7, 14.3).
//
// Spec is silent: whether the length counts the type byte. Here it counts the
// payload only, so a frame on the wire is HeaderLength + length bytes. This
// is the reading of the Swift side.
const (
	// MaxPayload is the largest payload in bytes: 1 MiB.
	MaxPayload = 1 << 20
	// HeaderLength is the length field (4 bytes, big-endian) and the type
	// byte.
	HeaderLength = 5
)

// FrameTypeJSON is the frame type of one JSON message.
//
// Spec is silent: spec 14.3 gives frame types for the terminal channel only.
// On the control and events channels every frame carries one JSON message as
// UTF-8, with type 0x01. Any other type on those channels is refused.
const FrameTypeJSON byte = 0x01

// FrameError is a refused frame: too long, cut short or of a type the
// channel does not take. After one, the stream can no longer be trusted and
// the channel is closed.
type FrameError struct {
	Detail string
}

func (e *FrameError) Error() string {
	return "refused a vsock frame: " + e.Detail
}

func frameTooLong(length uint64) error {
	return &FrameError{Detail: fmt.Sprintf(
		"the payload is %d bytes, more than the limit of %d", length, MaxPayload)}
}

func frameCutShort(held int) error {
	return &FrameError{Detail: fmt.Sprintf(
		"the stream ended inside a frame after %d bytes", held)}
}

func unknownFrameType(t byte) error {
	return &FrameError{Detail: fmt.Sprintf("unknown frame type 0x%x", t)}
}

// Frame is one frame: a type and a payload of at most MaxPayload bytes.
type Frame struct {
	Type    byte
	Payload []byte
}

// Encode returns the frame's bytes on the wire. It refuses a payload longer
// than MaxPayload.
func (f Frame) Encode() ([]byte, error) {
	if len(f.Payload) > MaxPayload {
		return nil, frameTooLong(uint64(len(f.Payload)))
	}
	n := len(f.Payload)
	out := make([]byte, 0, HeaderLength+n)
	out = append(out, byte(n>>24), byte(n>>16), byte(n>>8), byte(n), f.Type)
	return append(out, f.Payload...), nil
}

// JSONPayload returns the payload of a frame of type FrameTypeJSON. Any other
// type is a FrameError.
func (f Frame) JSONPayload() ([]byte, error) {
	if f.Type != FrameTypeJSON {
		return nil, unknownFrameType(f.Type)
	}
	return f.Payload, nil
}

// WriteFrame writes one frame with one call to w, so that a frame is never
// split between two writers.
func WriteFrame(w io.Writer, f Frame) error {
	b, err := f.Encode()
	if err != nil {
		return err
	}
	_, err = w.Write(b)
	return err
}

// typeSet is the set of frame types a channel takes.
type typeSet [256]bool

func newTypeSet(types []byte) *typeSet {
	var s typeSet
	if len(types) == 0 {
		types = []byte{FrameTypeJSON}
	}
	for _, t := range types {
		s[t] = true
	}
	return &s
}

// checkHeader reads a complete header. The length is checked against the
// limit before any payload memory is reserved, then the type.
func checkHeader(h []byte, allowed *typeSet, limit int) (byte, int, error) {
	length := uint64(h[0])<<24 | uint64(h[1])<<16 | uint64(h[2])<<8 | uint64(h[3])
	if length > uint64(limit) {
		return 0, 0, frameTooLong(length)
	}
	if !allowed[h[4]] {
		return 0, 0, unknownFrameType(h[4])
	}
	return h[4], int(length), nil
}

// Decoder is an incremental frame decoder for one channel.
//
// It holds at most one frame: the bytes of the frame being read and nothing
// else. Bytes after the end of that frame are returned to the caller. After
// an error the decoder refuses every later call (spec 6.2 B1).
type Decoder struct {
	allowed *typeSet
	limit   int
	header  [HeaderLength]byte
	held    int // header bytes held
	reading bool
	typ     byte
	want    int
	payload []byte
	err     error
}

// NewDecoder returns a decoder that takes the given frame types, or only
// FrameTypeJSON when none are given.
func NewDecoder(types ...byte) *Decoder {
	return NewDecoderLimit(MaxPayload, types...)
}

// NewDecoderLimit is NewDecoder with a lower payload limit. A limit above
// MaxPayload is lowered to it.
func NewDecoderLimit(limit int, types ...byte) *Decoder {
	limit = max(0, min(limit, MaxPayload))
	return &Decoder{allowed: newTypeSet(types), limit: limit}
}

// Buffered is the number of bytes of the current, unfinished frame the
// decoder holds.
func (d *Decoder) Buffered() int {
	if d.reading {
		return HeaderLength + len(d.payload)
	}
	return d.held
}

// Next takes bytes from the front of input until one frame is complete and
// returns it with the bytes after it. It returns a nil frame only once all
// of input is used and no frame is complete.
func (d *Decoder) Next(input []byte) (*Frame, []byte, error) {
	if d.err != nil {
		return nil, nil, d.err
	}
	f, rest, err := d.step(input)
	if err != nil {
		d.err = err
		return nil, nil, err
	}
	return f, rest, nil
}

// Finish is called at the end of the stream. It fails when a frame was cut
// short.
func (d *Decoder) Finish() error {
	if d.err != nil {
		return d.err
	}
	if n := d.Buffered(); n > 0 {
		return frameCutShort(n)
	}
	return nil
}

func (d *Decoder) step(input []byte) (*Frame, []byte, error) {
	// A frame with an empty payload completes in the same pass that reads
	// its header.
	for len(input) > 0 {
		if !d.reading {
			n := copy(d.header[d.held:], input)
			d.held += n
			input = input[n:]
			if d.held < HeaderLength {
				return nil, input, nil
			}
			typ, length, err := checkHeader(d.header[:], d.allowed, d.limit)
			if err != nil {
				return nil, nil, err
			}
			d.typ, d.want, d.reading = typ, length, true
			d.payload = make([]byte, 0, length)
		}
		n := min(d.want-len(d.payload), len(input))
		d.payload = append(d.payload, input[:n]...)
		input = input[n:]
		if len(d.payload) == d.want {
			f := &Frame{Type: d.typ, Payload: d.payload}
			d.held, d.reading, d.typ, d.want, d.payload = 0, false, 0, 0, nil
			return f, input, nil
		}
	}
	return nil, input, nil
}

// DecodeAll returns every frame of a complete byte buffer. It fails on the
// first bad frame and when the buffer ends inside a frame. With no types
// given, only FrameTypeJSON is taken.
func DecodeAll(b []byte, types ...byte) ([]Frame, error) {
	d := NewDecoder(types...)
	var frames []Frame
	for {
		f, rest, err := d.Next(b)
		if err != nil {
			return nil, err
		}
		if f == nil {
			break
		}
		frames = append(frames, *f)
		b = rest
	}
	if err := d.Finish(); err != nil {
		return nil, err
	}
	return frames, nil
}

// Reader reads frames from a stream, one at a time.
type Reader struct {
	r       io.Reader
	allowed *typeSet
	limit   int
	err     error
}

// NewReader returns a reader that takes the given frame types, or only
// FrameTypeJSON when none are given.
func NewReader(r io.Reader, types ...byte) *Reader {
	return &Reader{r: r, allowed: newTypeSet(types), limit: MaxPayload}
}

// ReadFrame reads the next frame. It returns io.EOF when the stream ends
// between two frames and a FrameError when it ends inside one or a frame is
// refused. Other errors of the stream are returned as they are. Every error
// is returned again by later calls.
func (r *Reader) ReadFrame() (Frame, error) {
	if r.err != nil {
		return Frame{}, r.err
	}
	f, err := r.read()
	if err != nil {
		r.err = err
		return Frame{}, err
	}
	return f, nil
}

func (r *Reader) read() (Frame, error) {
	var h [HeaderLength]byte
	n, err := io.ReadFull(r.r, h[:])
	switch {
	case errors.Is(err, io.EOF) && n == 0:
		return Frame{}, io.EOF
	case errors.Is(err, io.ErrUnexpectedEOF):
		return Frame{}, frameCutShort(n)
	case err != nil:
		return Frame{}, err
	}
	typ, length, err := checkHeader(h[:], r.allowed, r.limit)
	if err != nil {
		return Frame{}, err
	}
	payload := make([]byte, length)
	m, err := io.ReadFull(r.r, payload)
	switch {
	case errors.Is(err, io.EOF), errors.Is(err, io.ErrUnexpectedEOF):
		return Frame{}, frameCutShort(HeaderLength + m)
	case err != nil:
		return Frame{}, err
	}
	return Frame{Type: typ, Payload: payload}, nil
}
