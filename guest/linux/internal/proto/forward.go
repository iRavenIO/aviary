package proto

import (
	"encoding/binary"
	"fmt"
	"io"
)

// The frames of the forward channel, PortForward (ruling M1 of M5 wave 13).
//
// Each host connection on PortForward is one forwarded TCP connection. The
// host sends one open frame that names the guest TCP port. The guest answers
// with one frame: ready once it has dialled 127.0.0.1:<port> inside the VM, or
// refused with a reason, and then closes. After ready both sides carry the
// raw bytes of the TCP connection, unframed, until either side closes.
//
// The frames use the header of every vsock frame (frame.go): a 4-byte
// big-endian payload length, then the type byte, then the payload.
//
//	open    host to guest  length 4, type 0x01, the guest port as a 4-byte
//	                       big-endian number
//	ready   guest to host  length 0, type 0x02
//	refused guest to host  length 1, type 0x03, one reason byte
//
// Spec is silent: the whole framing. The open frame is read with exact
// lengths and never through a buffered reader, so no byte of the relayed
// stream is taken by the frame reader. The port is 4 bytes so that a port
// above 65535 reaches the guest's range check and is refused there.
// tests/fixtures/vsock/forward/frames.json holds the bytes both sides check.
const (
	ForwardTypeOpen    byte = 0x01
	ForwardTypeReady   byte = 0x02
	ForwardTypeRefused byte = 0x03

	// ForwardOpenPayload is the payload length of the open frame.
	ForwardOpenPayload = 4
	// ForwardRefusedPayload is the payload length of the refused frame.
	ForwardRefusedPayload = 1

	// ForwardPortMin and ForwardPortMax bound a forwarded guest port.
	ForwardPortMin int64 = 1
	ForwardPortMax int64 = 65_535
)

// ForwardRefusal is the reason byte of a refused frame.
type ForwardRefusal byte

const (
	// ForwardNotForwarded: the port is not in the run's forwardPorts.
	ForwardNotForwarded ForwardRefusal = 1
	// ForwardDialFailed: nothing answered on 127.0.0.1:<port> in the VM.
	ForwardDialFailed ForwardRefusal = 2
	// ForwardFull: the run has MaxForwards relays open.
	ForwardFull ForwardRefusal = 3
	// ForwardNotReady: no run is configured yet, or the run is ending.
	ForwardNotReady ForwardRefusal = 4
	// ForwardMalformed: the open frame was refused.
	ForwardMalformed ForwardRefusal = 5
)

func (r ForwardRefusal) String() string {
	switch r {
	case ForwardNotForwarded:
		return "the port is not forwarded for this run"
	case ForwardDialFailed:
		return "nothing listens on the port in the VM"
	case ForwardFull:
		return "the run has the most forwarded connections open"
	case ForwardNotReady:
		return "the run is not ready or is ending"
	case ForwardMalformed:
		return "the open frame was refused"
	}
	return fmt.Sprintf("reason %d", byte(r))
}

func forwardHeader(length int, typ byte) []byte {
	b := make([]byte, HeaderLength, HeaderLength+length)
	binary.BigEndian.PutUint32(b, uint32(length))
	b[4] = typ
	return b
}

// EncodeForwardOpen is the open frame for port. It does not check the range;
// the reader does.
func EncodeForwardOpen(port uint32) []byte {
	return binary.BigEndian.AppendUint32(forwardHeader(ForwardOpenPayload, ForwardTypeOpen), port)
}

// EncodeForwardReady is the ready frame.
func EncodeForwardReady() []byte { return forwardHeader(0, ForwardTypeReady) }

// EncodeForwardRefused is the refused frame with reason.
func EncodeForwardRefused(reason ForwardRefusal) []byte {
	return append(forwardHeader(ForwardRefusedPayload, ForwardTypeRefused), byte(reason))
}

// ReadForwardOpen reads exactly one open frame from r and returns its port.
// It reads the header, refuses any type but open and any length but
// ForwardOpenPayload before it reads further, then the payload, then refuses
// a port outside ForwardPortMin to ForwardPortMax. A refusal is a
// *FrameError; a stream that ends early gives io.EOF or io.ErrUnexpectedEOF.
func ReadForwardOpen(r io.Reader) (uint32, error) {
	var h [HeaderLength]byte
	if _, err := io.ReadFull(r, h[:]); err != nil {
		return 0, err
	}
	length := binary.BigEndian.Uint32(h[:4])
	if h[4] != ForwardTypeOpen {
		return 0, unknownFrameType(h[4])
	}
	if length != ForwardOpenPayload {
		return 0, &FrameError{Detail: fmt.Sprintf(
			"the open frame's payload is %d bytes, not %d", length, ForwardOpenPayload)}
	}
	var p [ForwardOpenPayload]byte
	if _, err := io.ReadFull(r, p[:]); err != nil {
		if err == io.EOF {
			err = io.ErrUnexpectedEOF
		}
		return 0, err
	}
	port := binary.BigEndian.Uint32(p[:])
	if int64(port) < ForwardPortMin || int64(port) > ForwardPortMax {
		return 0, &FrameError{Detail: fmt.Sprintf(
			"the open frame's port %d is outside %d to %d", port, ForwardPortMin, ForwardPortMax)}
	}
	return port, nil
}

// ReadForwardAnswer reads exactly one answer frame: nil for ready, a
// *ForwardRefusedError for refused, a *FrameError for anything else. The host
// reads the same frames in Swift; this reader serves the tests.
func ReadForwardAnswer(r io.Reader) error {
	var h [HeaderLength]byte
	if _, err := io.ReadFull(r, h[:]); err != nil {
		return err
	}
	length := binary.BigEndian.Uint32(h[:4])
	switch {
	case h[4] == ForwardTypeReady && length == 0:
		return nil
	case h[4] == ForwardTypeRefused && length == ForwardRefusedPayload:
		var b [1]byte
		if _, err := io.ReadFull(r, b[:]); err != nil {
			return io.ErrUnexpectedEOF
		}
		return &ForwardRefusedError{Reason: ForwardRefusal(b[0])}
	}
	return &FrameError{Detail: fmt.Sprintf("not a forward answer: type %d, length %d", h[4], length)}
}

// ForwardRefusedError is a refused frame read by ReadForwardAnswer.
type ForwardRefusedError struct{ Reason ForwardRefusal }

func (e *ForwardRefusedError) Error() string { return "forward refused: " + e.Reason.String() }
