package proto

import (
	"errors"
	"io"
	"sync"
)

// OutboxLimit is how much the guest keeps of events the host has not
// acknowledged: 8 MiB (spec 14.3).
//
// Spec is silent: what counts. Here it is the framed bytes of each event,
// header included, as they go on the wire.
const OutboxLimit = 8 << 20

// ErrAttached is returned by Attach while a host connection is attached.
// The guest takes one host connection per channel at a time, so a reconnect
// comes only after the old connection was detached (amendment A1, Q3).
var ErrAttached = errors.New("proto: the events outbox already has a host connection")

// Outbox keeps the events the host has not acknowledged and sends them again
// after a reconnect (spec 14.3).
//
// Send gives each event the next sequence number, keeps it, and writes it to
// the attached connection, if there is one. Attach writes every kept event,
// in order, to a new connection before any new event. Acknowledge drops what
// the host confirmed.
//
// Writes block (spec 14.3: the guest writes in blocking mode). A blocked
// write never stops Acknowledge, which takes a different lock, so a host
// that reads acknowledgements and events on one connection cannot deadlock
// with the guest.
//
// Spec is silent: what happens beyond OutboxLimit. The oldest events are
// dropped and counted in Dropped. The host then sees a gap in the sequence
// numbers, which raises its GAP event (spec 14.3, 11.2). The newest event is
// always kept, even when it alone is larger than the limit.
type Outbox struct {
	writeMu sync.Mutex // orders writes: Send and Attach

	mu      sync.Mutex // guards the fields below
	limit   int
	next    int64 // the sequence number of the next event
	acked   int64 // the highest acknowledgement so far
	queue   []pendingEvent
	bytes   int
	dropped int64
	w       io.Writer
	gen     uint64 // counts attachments, so a stale detach does nothing
}

type pendingEvent struct {
	sequence int64
	frame    []byte
}

// NewOutbox returns an outbox that keeps up to limit bytes. A limit of 0 or
// less means OutboxLimit.
func NewOutbox(limit int) *Outbox {
	if limit <= 0 {
		limit = OutboxLimit
	}
	return &Outbox{limit: limit, next: 1}
}

// Send gives the event the next sequence number, replacing the one it has,
// keeps it until the host acknowledges it, and writes it to the attached
// connection. It returns the sequence number.
//
// An event that fails validation is refused and uses no sequence number. When
// the write fails, the connection is detached and the error returned; the
// event stays kept and goes out again on the next Attach.
func (o *Outbox) Send(e GuestEvent) (int64, error) {
	o.writeMu.Lock()
	defer o.writeMu.Unlock()

	o.mu.Lock()
	sequence := o.next
	frame, err := MarshalFrame(e.withSequence(sequence))
	if err != nil {
		o.mu.Unlock()
		return 0, err
	}
	o.next++
	o.queue = append(o.queue, pendingEvent{sequence: sequence, frame: frame})
	o.bytes += len(frame)
	for o.bytes > o.limit && len(o.queue) > 1 {
		o.bytes -= len(o.queue[0].frame)
		o.queue[0] = pendingEvent{}
		o.queue = o.queue[1:]
		o.dropped++
	}
	w, gen := o.w, o.gen
	o.mu.Unlock()

	if w == nil {
		return sequence, nil
	}
	if _, err := w.Write(frame); err != nil {
		o.detach(gen)
		return sequence, err
	}
	return sequence, nil
}

// Attach makes w the host connection. It first writes every kept event to
// w, in sequence order, and returns a function that detaches w again; the
// caller calls it when the connection ends and closes the connection itself.
// Calling it after w was already detached does nothing.
//
// Attach returns ErrAttached while another connection is attached. When a
// write fails, w is not attached and the error returned.
func (o *Outbox) Attach(w io.Writer) (detach func(), err error) {
	o.writeMu.Lock()
	defer o.writeMu.Unlock()

	o.mu.Lock()
	if o.w != nil {
		o.mu.Unlock()
		return nil, ErrAttached
	}
	frames := make([][]byte, 0, len(o.queue))
	for _, p := range o.queue {
		frames = append(frames, p.frame)
	}
	o.mu.Unlock()

	for _, frame := range frames {
		if _, err := w.Write(frame); err != nil {
			return nil, err
		}
	}
	o.mu.Lock()
	o.gen++
	o.w = w
	gen := o.gen
	o.mu.Unlock()
	return func() { o.detach(gen) }, nil
}

// Attached reports whether a host connection is attached.
func (o *Outbox) Attached() bool {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.w != nil
}

func (o *Outbox) detach(gen uint64) {
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.gen == gen {
		o.w = nil
	}
}

// Acknowledge drops every kept event up to and including a.Sequence.
//
// An acknowledgement of an event never sent is a MessageError: the host
// cannot have received it. Spec is silent: an acknowledgement lower than an
// earlier one changes nothing, since acknowledgements are cumulative.
func (o *Outbox) Acknowledge(a Ack) error {
	if err := a.Validate(); err != nil {
		return err
	}
	o.mu.Lock()
	defer o.mu.Unlock()
	if a.Sequence >= o.next {
		return refuse(contextAck+", ack",
			"acknowledges event %d, but the last event sent is %d", a.Sequence, o.next-1)
	}
	if a.Sequence <= o.acked {
		return nil
	}
	o.acked = a.Sequence
	n := 0
	for n < len(o.queue) && o.queue[n].sequence <= a.Sequence {
		o.bytes -= len(o.queue[n].frame)
		o.queue[n] = pendingEvent{}
		n++
	}
	o.queue = o.queue[n:]
	return nil
}

// ReadAcks reads acknowledgements from r, the host connection of the events
// channel, and applies them until r ends. It returns nil when r ends between
// two frames, and the first error otherwise: a refused frame or message, an
// acknowledgement of an event never sent, or an error of r.
func (o *Outbox) ReadAcks(r io.Reader) error {
	frames := NewReader(r)
	for {
		f, err := frames.ReadFrame()
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
		a, err := DecodeAckFrame(f)
		if err != nil {
			return err
		}
		if err := o.Acknowledge(a); err != nil {
			return err
		}
	}
}

// Pending is the number of kept events.
func (o *Outbox) Pending() int {
	o.mu.Lock()
	defer o.mu.Unlock()
	return len(o.queue)
}

// PendingBytes is the framed size of the kept events.
func (o *Outbox) PendingBytes() int {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.bytes
}

// Dropped is the number of events dropped, unacknowledged, beyond the limit.
func (o *Outbox) Dropped() int64 {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.dropped
}

// LastSequence is the sequence number of the last event sent, or 0.
func (o *Outbox) LastSequence() int64 {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.next - 1
}
