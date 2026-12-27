package link

import (
	"encoding/binary"
	"fmt"
	"io"
)

// headerSize is the size of the head of each frame: type (1), zero (1), payload length (2), stream (4),
// position (8). All numbers are big endian.
const headerSize = 16

// MaxData is the most payload of one frame. With its head such a frame fills exactly one TLS record.
const MaxData = 16384 - headerSize

// MaxLabel is the longest label of a stream, in bytes.
const MaxLabel = 255

type frameType uint8

const (
	typeHello   frameType = 1
	typeBye     frameType = 2
	typeAck     frameType = 3
	typePing    frameType = 4
	typePong    frameType = 5
	typeStreams frameType = 6
	typeOpen    frameType = 7
	typeData    frameType = 8
	typeWindow  frameType = 9
	typeFin     frameType = 10
	typeReset   frameType = 11
)

// frameRule is what the head of a frame of one type may say.
type frameRule struct {
	min, max int  // payload length
	stream   bool // names a stream; otherwise the stream field is zero
	numbered bool // has a place in the order of the lane, from 1
	position bool // unnumbered, but the position field has a meaning
}

var frameRules = [...]frameRule{
	typeHello:   {min: helloSize, max: helloSize, position: true},
	typeBye:     {min: 4, max: 4},
	typeAck:     {position: true},
	typePing:    {position: true},
	typePong:    {position: true},
	typeStreams: {min: 8, max: 8, numbered: true},
	typeOpen:    {min: 1, max: 1 + MaxLabel, stream: true, numbered: true},
	typeData:    {min: 1, max: MaxData, stream: true, numbered: true},
	typeWindow:  {min: 8, max: 8, stream: true, numbered: true},
	typeFin:     {stream: true, numbered: true},
	typeReset:   {min: 4, max: 4, stream: true, numbered: true},
}

type frame struct {
	kind     frameType
	stream   uint32
	position uint64
	payload  []byte
}

func (f frame) numbered() bool { return frameRules[f.kind].numbered }

// encode gives the bytes of a frame. The caller keeps to frameRules.
func (f frame) encode() []byte {
	b := make([]byte, headerSize, headerSize+len(f.payload))
	b[0] = byte(f.kind)
	binary.BigEndian.PutUint16(b[2:], uint16(len(f.payload)))
	binary.BigEndian.PutUint32(b[4:], f.stream)
	binary.BigEndian.PutUint64(b[8:], f.position)
	return append(b, f.payload...)
}

// readFrame reads one frame. The payload lies in buf and holds until the next call. A frame that breaks
// a rule gives a [FaultError], and its payload is not read. Any other error is the reader's.
func readFrame(r io.Reader, buf *[headerSize + MaxData]byte) (frame, error) {
	head := buf[:headerSize]
	if _, err := io.ReadFull(r, head); err != nil {
		return frame{}, err
	}
	f := frame{
		kind:     frameType(head[0]),
		stream:   binary.BigEndian.Uint32(head[4:]),
		position: binary.BigEndian.Uint64(head[8:]),
	}
	size := int(binary.BigEndian.Uint16(head[2:]))
	if f.kind == 0 || int(f.kind) >= len(frameRules) {
		return frame{}, faultf("frame of unknown type %d", head[0])
	}
	rule := frameRules[f.kind]
	switch {
	case head[1] != 0:
		return frame{}, faultf("reserved byte is %d", head[1])
	case size < rule.min || size > rule.max:
		return frame{}, faultf("frame of type %d with %d bytes", f.kind, size)
	case rule.stream != (f.stream != 0):
		return frame{}, faultf("frame of type %d with stream %d", f.kind, f.stream)
	case rule.numbered && f.position == 0, !rule.numbered && !rule.position && f.position != 0:
		return frame{}, faultf("frame of type %d with position %d", f.kind, f.position)
	}
	f.payload = buf[headerSize : headerSize+size]
	if _, err := io.ReadFull(r, f.payload); err != nil {
		if err == io.EOF {
			err = io.ErrUnexpectedEOF
		}
		return frame{}, err
	}
	return f, nil
}

// FaultError says how the peer broke the rules of the wire. It ends the link. The text holds numbers
// only, nothing the peer wrote.
type FaultError struct{ Reason string }

func (e *FaultError) Error() string { return "link: the peer broke the protocol: " + e.Reason }

func faultf(format string, a ...any) error { return &FaultError{fmt.Sprintf(format, a...)} }

// linkID names one end's life. It is random and no secret.
type linkID [16]byte

// hello is the first frame of each connection, both ways. Its position is the number of the last frame
// that the sender has received on this lane.
type hello struct {
	lane     Lane
	attempt  uint64 // counts the guest's connections of this lane; the keeper repeats it
	guest    linkID
	keeper   linkID // zero from a guest that has not met its keeper yet
	received uint64
}

const helloSize = 4 + 8 + 16 + 16

func (h hello) encode() []byte {
	p := make([]byte, 4, helloSize)
	p[0] = byte(h.lane)
	p = binary.BigEndian.AppendUint64(p, h.attempt)
	p = append(p, h.guest[:]...)
	p = append(p, h.keeper[:]...)
	return frame{kind: typeHello, position: h.received, payload: p}.encode()
}

// asHello reads a hello out of the first frame of a connection.
func asHello(f frame) (hello, error) {
	if f.kind != typeHello {
		return hello{}, faultf("first frame is of type %d", f.kind)
	}
	p := f.payload
	h := hello{lane: Lane(p[0]), attempt: binary.BigEndian.Uint64(p[4:]), received: f.position}
	copy(h.guest[:], p[12:])
	copy(h.keeper[:], p[28:])
	if h.lane >= laneCount || p[1] != 0 || p[2] != 0 || p[3] != 0 {
		return hello{}, faultf("hello for lane %d", p[0])
	}
	if h.attempt == 0 || h.guest == (linkID{}) {
		return hello{}, faultf("hello without a number or a name")
	}
	return h, nil
}
