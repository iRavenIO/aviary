package proto

import "encoding/base64"

// The events channel of spec 14.3, port 1022 where the spec says 1026
// (amendment A1).
//
// The guest sends events, each with a sequence number. The host answers with
// acknowledgements, every 64 messages or every 100 ms. In M1 the only event
// is build step output. Sensor events and hook events are later milestones
// and guest metrics are not in M1 (amendment C2, plan ruling Q10), so every
// other event type is refused as unknown. Frames and JSON follow the rules
// of the control channel.

// Stream says which output stream of a build step a StepOutput carries.
type Stream string

const (
	StreamStdout Stream = "stdout"
	StreamStderr Stream = "stderr"
)

// GuestEvent is an event from the guest.
type GuestEvent interface {
	Message
	// EventSequence is the event's sequence number.
	EventSequence() int64
	guestEvent()
	withSequence(int64) GuestEvent
}

// StepOutput is a piece of a build step's output (spec 8.4 step 5, 14.5).
type StepOutput struct {
	// Sequence is the event's sequence number. Spec is silent: sequence
	// numbers start at 1 and rise by 1 per event, so that an
	// acknowledgement of 0 means nothing was received yet.
	Sequence int64
	// Index is the index of the provisionStep that wrote it.
	Index  int64
	Stream Stream
	// Data is the raw output, 1 to StepOutputBytes bytes. On the wire it is
	// standard base64 with padding (RFC 4648), since JSON cannot hold bytes.
	// Spec is silent on the encoding and the chunk size.
	Data []byte
}

func (StepOutput) Type() string           { return "stepOutput" }
func (StepOutput) guestEvent()            {}
func (m StepOutput) EventSequence() int64 { return m.Sequence }

func (m StepOutput) withSequence(n int64) GuestEvent {
	m.Sequence = n
	return m
}

func (m StepOutput) members() map[string]value {
	return map[string]value{
		"sequence": intValue(m.Sequence),
		"index":    intValue(m.Index),
		"stream":   stringValue(string(m.Stream)),
		"data":     stringValue(base64.StdEncoding.EncodeToString(m.Data)),
	}
}

func (m StepOutput) Validate() error {
	c := newCheck(contextGuestEvent, m)
	if err := firstError(
		c.integer(m.Sequence, "sequence", 1, MaxSafeInteger),
		c.integer(m.Index, "index", StepIndexMin, StepIndexMax),
	); err != nil {
		return err
	}
	if m.Stream != StreamStdout && m.Stream != StreamStderr {
		return refuse(c.context, "unknown stream %s", quoted(string(m.Stream)))
	}
	// Spec is silent: an empty chunk carries nothing, so it is refused.
	if len(m.Data) == 0 || len(m.Data) > StepOutputBytes {
		return refuse(c.context, `"data" is %d bytes, outside 1 to %d`, len(m.Data), StepOutputBytes)
	}
	return nil
}

// Ack is the host's acknowledgement on the events channel. Message type
// "ack".
type Ack struct {
	// Sequence confirms every event up to and including this sequence
	// number. Spec is silent: an acknowledgement is cumulative.
	Sequence int64
}

func (Ack) Type() string { return "ack" }

func (m Ack) members() map[string]value {
	return map[string]value{"sequence": intValue(m.Sequence)}
}

func (m Ack) Validate() error {
	return newCheck(contextAck, m).integer(m.Sequence, "sequence", 0, MaxSafeInteger)
}

// DecodeGuestEvent reads one event from the guest.
func DecodeGuestEvent(payload []byte) (GuestEvent, error) {
	typ, members, err := messageObject(payload, contextGuestEvent)
	if err != nil {
		return nil, err
	}
	var m GuestEvent
	switch typ {
	case "stepOutput":
		f := newFields(members, typ, "sequence", "index", "stream", "data")
		stream := f.string("stream")
		if f.err == nil && stream != string(StreamStdout) && stream != string(StreamStderr) {
			return nil, refuse(typ, "unknown stream %s", quoted(stream))
		}
		out := StepOutput{
			Sequence: f.integer("sequence"),
			Index:    f.integer("index"),
			Stream:   Stream(stream),
		}
		data := f.string("data")
		if f.err != nil {
			return nil, f.err
		}
		if out.Data, err = decodeBase64(data, typ); err != nil {
			return nil, err
		}
		m = out
	default:
		return nil, unknownType(typ, contextGuestEvent)
	}
	if err := m.Validate(); err != nil {
		return nil, err
	}
	return m, nil
}

// DecodeAck reads one acknowledgement from the host.
func DecodeAck(payload []byte) (Ack, error) {
	typ, members, err := messageObject(payload, contextAck)
	if err != nil {
		return Ack{}, err
	}
	if typ != "ack" {
		return Ack{}, unknownType(typ, contextAck)
	}
	f := newFields(members, typ, "sequence")
	m := Ack{Sequence: f.integer("sequence")}
	if f.err != nil {
		return Ack{}, f.err
	}
	if err := m.Validate(); err != nil {
		return Ack{}, err
	}
	return m, nil
}

// DecodeGuestEventFrame is DecodeGuestEvent for a frame. A frame of another
// type than FrameTypeJSON is a FrameError.
func DecodeGuestEventFrame(f Frame) (GuestEvent, error) {
	payload, err := f.JSONPayload()
	if err != nil {
		return nil, err
	}
	return DecodeGuestEvent(payload)
}

// DecodeAckFrame is DecodeAck for a frame. A frame of another type than
// FrameTypeJSON is a FrameError.
func DecodeAckFrame(f Frame) (Ack, error) {
	payload, err := f.JSONPayload()
	if err != nil {
		return Ack{}, err
	}
	return DecodeAck(payload)
}

// decodeBase64 is strict base64: the standard alphabet with padding, no line
// breaks, and only the one spelling the encoder writes, so the Swift and Go
// sides read the same bytes. Go's decoder skips line breaks, so the spelling
// is checked by encoding the result again.
func decodeBase64(text, context string) ([]byte, error) {
	longest := (StepOutputBytes + 2) / 3 * 4
	if len(text) > longest {
		return nil, refuse(context, `"data" is longer than %d characters`, longest)
	}
	data, err := base64.StdEncoding.Strict().DecodeString(text)
	if err != nil || base64.StdEncoding.EncodeToString(data) != text {
		return nil, refuse(context, `"data" is not canonical base64`)
	}
	return data, nil
}
