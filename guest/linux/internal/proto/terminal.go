package proto

import (
	"encoding/binary"
	"io"
)

// The frames of the terminal channel (port 1021, spec 14.3, amendment B1; plan
// section 3).
//
// They use the frame format of frame.go. On this channel the payload is at
// most TerminalPayloadBytes and the type is one of the six below. A frame of
// another type, of a wrong length or in the wrong direction is an error; the
// channel is then closed and the run fails. It is never skipped.

// The frame types of the terminal channel.
const (
	// TerminalTypeData carries bytes to the agent's input, or from its
	// terminal or its stdout. Both ways.
	TerminalTypeData byte = 0x01
	// TerminalTypeResize carries rows and columns, to the guest.
	TerminalTypeResize byte = 0x02
	// TerminalTypeSignal carries one signal number, to the guest.
	TerminalTypeSignal byte = 0x03
	// TerminalTypeExit carries a code and a signal, from the guest.
	TerminalTypeExit byte = 0x04
	// TerminalTypeEndOfInput ends the agent's input, to the guest.
	TerminalTypeEndOfInput byte = 0x05
	// TerminalTypeStderr carries bytes of the agent's stderr when stderr is a
	// pipe, from the guest.
	TerminalTypeStderr byte = 0x06
)

// TerminalDirection says which way a terminal frame travels.
type TerminalDirection int

const (
	// ToGuest is from the host or the client to the guest.
	ToGuest TerminalDirection = iota
	// FromGuest is from the guest to the host.
	FromGuest
)

func (d TerminalDirection) String() string {
	if d == ToGuest {
		return "to the guest"
	}
	return "from the guest"
}

const contextTerminal = "terminal"

// TerminalFrame is one typed frame of the terminal channel.
type TerminalFrame interface {
	// FrameType is the frame type byte.
	FrameType() byte
	// Validate fails when a value breaks the limits.
	Validate() error
	// AllowedIn reports whether the frame may travel in the direction.
	AllowedIn(TerminalDirection) bool
	payload() []byte
	name() string
}

// TerminalData is bytes of input or output. At most TerminalPayloadBytes.
type TerminalData struct{ Bytes []byte }

// TerminalResize is a new window size, to the guest.
type TerminalResize struct{ Rows, Columns int64 }

// TerminalSignal is one signal for the foreground process group, to the
// guest. Number is 1 (HUP), 2 (INT), 3 (QUIT) or 15 (TERM). KILL travels on
// the control channel only.
type TerminalSignal struct{ Number int64 }

// TerminalExit is the end of the agent, from the guest: Code 0 to 255 and
// Signal 0 to 64.
type TerminalExit struct{ Code, Signal int64 }

// TerminalEndOfInput ends the agent's input, to the guest.
type TerminalEndOfInput struct{}

// TerminalStderr is bytes of the agent's stderr, from the guest. At most
// TerminalPayloadBytes.
type TerminalStderr struct{ Bytes []byte }

func (TerminalData) FrameType() byte       { return TerminalTypeData }
func (TerminalResize) FrameType() byte     { return TerminalTypeResize }
func (TerminalSignal) FrameType() byte     { return TerminalTypeSignal }
func (TerminalExit) FrameType() byte       { return TerminalTypeExit }
func (TerminalEndOfInput) FrameType() byte { return TerminalTypeEndOfInput }
func (TerminalStderr) FrameType() byte     { return TerminalTypeStderr }

func (TerminalData) name() string       { return "data" }
func (TerminalResize) name() string     { return "resize" }
func (TerminalSignal) name() string     { return "signal" }
func (TerminalExit) name() string       { return "exit" }
func (TerminalEndOfInput) name() string { return "end of input" }
func (TerminalStderr) name() string     { return "stderr" }

func (TerminalData) AllowedIn(TerminalDirection) bool { return true }
func (TerminalResize) AllowedIn(d TerminalDirection) bool {
	return d == ToGuest
}
func (TerminalSignal) AllowedIn(d TerminalDirection) bool {
	return d == ToGuest
}
func (TerminalExit) AllowedIn(d TerminalDirection) bool {
	return d == FromGuest
}
func (TerminalEndOfInput) AllowedIn(d TerminalDirection) bool {
	return d == ToGuest
}
func (TerminalStderr) AllowedIn(d TerminalDirection) bool {
	return d == FromGuest
}

func (m TerminalData) payload() []byte   { return m.Bytes }
func (m TerminalStderr) payload() []byte { return m.Bytes }
func (m TerminalResize) payload() []byte {
	return []byte{byte(m.Rows >> 8), byte(m.Rows), byte(m.Columns >> 8), byte(m.Columns)}
}
func (m TerminalSignal) payload() []byte { return []byte{byte(m.Number)} }
func (m TerminalExit) payload() []byte {
	out := make([]byte, 8)
	binary.BigEndian.PutUint32(out, uint32(m.Code))
	binary.BigEndian.PutUint32(out[4:], uint32(m.Signal))
	return out
}
func (TerminalEndOfInput) payload() []byte { return nil }

func terminalCheck(m TerminalFrame) check { return check{context: contextTerminal + ", " + m.name()} }

func (m TerminalData) Validate() error {
	return terminalCheck(m).bytesLimit(len(m.Bytes))
}

func (m TerminalStderr) Validate() error {
	return terminalCheck(m).bytesLimit(len(m.Bytes))
}

func (c check) bytesLimit(n int) error {
	if n > TerminalPayloadBytes {
		return refuse(c.context, "%d bytes, more than %d", n, TerminalPayloadBytes)
	}
	return nil
}

func (m TerminalResize) Validate() error {
	c := terminalCheck(m)
	return firstError(
		c.integer(m.Rows, "rows", TerminalDimensionMin, TerminalDimensionMax),
		c.integer(m.Columns, "columns", TerminalDimensionMin, TerminalDimensionMax),
	)
}

func (m TerminalSignal) Validate() error {
	switch m.Number {
	case SIGHUP, SIGINT, SIGQUIT, SIGTERM:
		return nil
	case SIGKILL:
		return refuse(contextTerminal+", signal", "KILL goes by the control channel")
	}
	return refuse(contextTerminal+", signal", "%d is not 1, 2, 3 or 15", m.Number)
}

func (m TerminalExit) Validate() error {
	c := terminalCheck(m)
	return firstError(
		c.integer(m.Code, "code", 0, AgentExitCodeMax),
		c.integer(m.Signal, "signal", 0, AgentSignalMax),
	)
}

func (TerminalEndOfInput) Validate() error { return nil }

// EncodeTerminalFrame returns the frame for a terminal frame that travels in
// direction. It refuses a value out of range and a frame that may not travel
// that way.
func EncodeTerminalFrame(m TerminalFrame, direction TerminalDirection) (Frame, error) {
	if err := m.Validate(); err != nil {
		return Frame{}, err
	}
	if !m.AllowedIn(direction) {
		return Frame{}, wrongDirection(m, direction)
	}
	return Frame{Type: m.FrameType(), Payload: m.payload()}, nil
}

// MarshalTerminalFrame returns the bytes on the wire of a terminal frame.
func MarshalTerminalFrame(m TerminalFrame, direction TerminalDirection) ([]byte, error) {
	f, err := EncodeTerminalFrame(m, direction)
	if err != nil {
		return nil, err
	}
	return f.Encode()
}

func wrongDirection(m TerminalFrame, d TerminalDirection) error {
	return refuse(contextTerminal, "a %s frame may not travel %s", m.name(), d)
}

func wrongLength(name string, got, want int) error {
	return refuse(contextTerminal, "%s frame: %d bytes, not %d", name, got, want)
}

// DecodeTerminalFrame reads one frame that travels in direction. It fails for
// a type that may not travel that way, a payload of the wrong length and a
// value out of range. The failure is a MessageError, except for an unknown
// type, which is a FrameError.
func DecodeTerminalFrame(f Frame, direction TerminalDirection) (TerminalFrame, error) {
	p := f.Payload
	var m TerminalFrame
	switch f.Type {
	case TerminalTypeData:
		m = TerminalData{Bytes: append([]byte{}, p...)}
	case TerminalTypeStderr:
		m = TerminalStderr{Bytes: append([]byte{}, p...)}
	case TerminalTypeResize:
		if len(p) != 4 {
			return nil, wrongLength("resize", len(p), 4)
		}
		m = TerminalResize{
			Rows:    int64(binary.BigEndian.Uint16(p)),
			Columns: int64(binary.BigEndian.Uint16(p[2:])),
		}
	case TerminalTypeSignal:
		if len(p) != 1 {
			return nil, wrongLength("signal", len(p), 1)
		}
		m = TerminalSignal{Number: int64(p[0])}
	case TerminalTypeExit:
		if len(p) != 8 {
			return nil, wrongLength("exit", len(p), 8)
		}
		m = TerminalExit{
			Code:   int64(binary.BigEndian.Uint32(p)),
			Signal: int64(binary.BigEndian.Uint32(p[4:])),
		}
	case TerminalTypeEndOfInput:
		if len(p) != 0 {
			return nil, wrongLength("end of input", len(p), 0)
		}
		m = TerminalEndOfInput{}
	default:
		return nil, unknownFrameType(f.Type)
	}
	if err := m.Validate(); err != nil {
		return nil, err
	}
	if !m.AllowedIn(direction) {
		return nil, wrongDirection(m, direction)
	}
	return m, nil
}

var terminalTypes = []byte{
	TerminalTypeData, TerminalTypeResize, TerminalTypeSignal,
	TerminalTypeExit, TerminalTypeEndOfInput, TerminalTypeStderr,
}

// NewTerminalDecoder returns a decoder for the terminal channel's byte stream:
// the six types, payloads up to TerminalPayloadBytes.
func NewTerminalDecoder() *Decoder {
	return NewDecoderLimit(TerminalPayloadBytes, terminalTypes...)
}

// NewTerminalReader returns a reader of terminal frames from a stream: the
// six types, payloads up to TerminalPayloadBytes.
func NewTerminalReader(r io.Reader) *Reader {
	return &Reader{r: r, allowed: newTypeSet(terminalTypes), limit: TerminalPayloadBytes}
}

// DecodeAllTerminal returns every frame of a complete byte buffer of the
// terminal channel.
func DecodeAllTerminal(b []byte) ([]Frame, error) {
	d := NewTerminalDecoder()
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
