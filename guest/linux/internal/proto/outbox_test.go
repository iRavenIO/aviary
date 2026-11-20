package proto

import (
	"bytes"
	"errors"
	"io"
	"strings"
	"sync"
	"testing"
	"time"
)

func chunk(text string) StepOutput {
	return StepOutput{Index: 0, Stream: StreamStdout, Data: []byte(text)}
}

// sequencesIn decodes every event frame in b and returns the sequence
// numbers and the data, in order.
func sequencesIn(t *testing.T, b []byte) ([]int64, []string) {
	t.Helper()
	frames, err := DecodeAll(b)
	if err != nil {
		t.Fatal(err)
	}
	var seqs []int64
	var data []string
	for _, f := range frames {
		e, err := DecodeGuestEventFrame(f)
		if err != nil {
			t.Fatal(err)
		}
		seqs = append(seqs, e.EventSequence())
		data = append(data, string(e.(StepOutput).Data))
	}
	return seqs, data
}

func mustSend(t *testing.T, o *Outbox, e GuestEvent) int64 {
	t.Helper()
	n, err := o.Send(e)
	if err != nil {
		t.Fatal(err)
	}
	return n
}

func mustAttach(t *testing.T, o *Outbox, w io.Writer) func() {
	t.Helper()
	detach, err := o.Attach(w)
	if err != nil {
		t.Fatal(err)
	}
	return detach
}

func TestOutboxNumbersEventsFromOne(t *testing.T) {
	o := NewOutbox(0)
	if o.limit != OutboxLimit || OutboxLimit != 8<<20 {
		t.Fatalf("limit %d", o.limit)
	}
	var w bytes.Buffer
	mustAttach(t, o, &w)
	for i, text := range []string{"a", "b", "c"} {
		e := chunk(text)
		e.Sequence = 99 // replaced by the outbox
		if n := mustSend(t, o, e); n != int64(i+1) {
			t.Fatalf("sequence %d, want %d", n, i+1)
		}
	}
	seqs, data := sequencesIn(t, w.Bytes())
	if !equalInts(seqs, 1, 2, 3) || strings.Join(data, "") != "abc" {
		t.Fatalf("%v %v", seqs, data)
	}
	if o.LastSequence() != 3 || o.Pending() != 3 {
		t.Fatalf("last %d, pending %d", o.LastSequence(), o.Pending())
	}
}

func equalInts(got []int64, want ...int64) bool {
	if len(got) != len(want) {
		return false
	}
	for i := range got {
		if got[i] != want[i] {
			return false
		}
	}
	return true
}

func TestOutboxRefusesAnInvalidEvent(t *testing.T) {
	o := NewOutbox(0)
	if _, err := o.Send(StepOutput{Stream: StreamStdout}); !isMessageError(err) {
		t.Fatalf("empty chunk: %v", err)
	}
	if n := mustSend(t, o, chunk("x")); n != 1 {
		t.Fatalf("the refused event used a sequence number: %d", n)
	}
}

func TestOutboxAcknowledgements(t *testing.T) {
	o := NewOutbox(0)
	for range 5 {
		mustSend(t, o, chunk("x"))
	}
	if err := o.Acknowledge(Ack{Sequence: 0}); err != nil || o.Pending() != 5 {
		t.Fatalf("ack 0: %v, %d", err, o.Pending())
	}
	if err := o.Acknowledge(Ack{Sequence: 3}); err != nil || o.Pending() != 2 {
		t.Fatalf("ack 3: %v, %d", err, o.Pending())
	}
	// A lower acknowledgement than an earlier one changes nothing.
	if err := o.Acknowledge(Ack{Sequence: 2}); err != nil || o.Pending() != 2 {
		t.Fatalf("ack 2: %v, %d", err, o.Pending())
	}
	// An acknowledgement of an event never sent is refused.
	if err := o.Acknowledge(Ack{Sequence: 6}); !isMessageError(err) {
		t.Fatalf("ack 6: %v", err)
	}
	if err := o.Acknowledge(Ack{Sequence: -1}); !isMessageError(err) {
		t.Fatalf("ack -1: %v", err)
	}
	if err := o.Acknowledge(Ack{Sequence: 5}); err != nil || o.Pending() != 0 || o.PendingBytes() != 0 {
		t.Fatalf("ack 5: %v, %d, %d", err, o.Pending(), o.PendingBytes())
	}
}

func TestOutboxSendsAgainAfterAReconnect(t *testing.T) {
	o := NewOutbox(0)
	var first bytes.Buffer
	detach := mustAttach(t, o, &first)
	for _, text := range []string{"1", "2", "3"} {
		mustSend(t, o, chunk(text))
	}
	if err := o.Acknowledge(Ack{Sequence: 1}); err != nil {
		t.Fatal(err)
	}
	// The connection ends. Events sent meanwhile are kept, not written.
	detach()
	mustSend(t, o, chunk("4"))
	if seqs, _ := sequencesIn(t, first.Bytes()); !equalInts(seqs, 1, 2, 3) {
		t.Fatalf("first connection got %v", seqs)
	}
	var second bytes.Buffer
	mustAttach(t, o, &second)
	mustSend(t, o, chunk("5"))
	seqs, data := sequencesIn(t, second.Bytes())
	if !equalInts(seqs, 2, 3, 4, 5) || strings.Join(data, "") != "2345" {
		t.Fatalf("second connection got %v %v", seqs, data)
	}
}

func TestOutboxTakesOneConnectionAtATime(t *testing.T) {
	o := NewOutbox(0)
	var a, b bytes.Buffer
	detachA := mustAttach(t, o, &a)
	if _, err := o.Attach(&b); !errors.Is(err, ErrAttached) {
		t.Fatalf("second attach: %v", err)
	}
	detachA()
	detachB := mustAttach(t, o, &b)
	// A late detach of the old connection does not detach the new one.
	detachA()
	if !o.Attached() {
		t.Fatal("the stale detach detached the new connection")
	}
	mustSend(t, o, chunk("x"))
	if a.Len() != 0 || b.Len() == 0 {
		t.Fatalf("a %d bytes, b %d bytes", a.Len(), b.Len())
	}
	detachB()
	if o.Attached() {
		t.Fatal("still attached")
	}
}

// failingWriter fails every write after the first n.
type failingWriter struct {
	n   int
	buf bytes.Buffer
}

func (w *failingWriter) Write(p []byte) (int, error) {
	if w.n == 0 {
		return 0, io.ErrClosedPipe
	}
	w.n--
	return w.buf.Write(p)
}

func TestOutboxKeepsAnEventWhoseWriteFailed(t *testing.T) {
	o := NewOutbox(0)
	mustAttach(t, o, &failingWriter{n: 1})
	mustSend(t, o, chunk("a"))
	if _, err := o.Send(chunk("b")); !errors.Is(err, io.ErrClosedPipe) {
		t.Fatalf("send: %v", err)
	}
	if o.Attached() {
		t.Fatal("the failed connection is still attached")
	}
	// A resend that fails leaves the outbox without a connection.
	if _, err := o.Attach(&failingWriter{n: 1}); !errors.Is(err, io.ErrClosedPipe) {
		t.Fatalf("attach: %v", err)
	}
	if o.Attached() {
		t.Fatal("attached after a failed resend")
	}
	var w bytes.Buffer
	mustAttach(t, o, &w)
	if seqs, data := sequencesIn(t, w.Bytes()); !equalInts(seqs, 1, 2) || strings.Join(data, "") != "ab" {
		t.Fatalf("%v %v", seqs, data)
	}
}

func TestOutboxKeepsUpToEightMebibytes(t *testing.T) {
	o := NewOutbox(0)
	full := StepOutput{Stream: StreamStderr, Data: bytes.Repeat([]byte{0xAB}, StepOutputBytes)}
	frame, err := MarshalFrame(full.withSequence(1))
	if err != nil {
		t.Fatal(err)
	}
	fit := OutboxLimit / len(frame)
	total := fit + 10
	for range total {
		mustSend(t, o, full)
	}
	if o.PendingBytes() > OutboxLimit {
		t.Fatalf("keeps %d bytes", o.PendingBytes())
	}
	// Sequence numbers of 1 to 8 digits change the frame length slightly,
	// so allow one event either way.
	if p := o.Pending(); p < fit-1 || p > fit {
		t.Fatalf("keeps %d events, about %d fit", p, fit)
	}
	if o.Dropped() != int64(total-o.Pending()) {
		t.Fatalf("dropped %d of %d, kept %d", o.Dropped(), total, o.Pending())
	}
	// The oldest are gone; what is left is the newest, in order.
	var w bytes.Buffer
	mustAttach(t, o, &w)
	seqs, _ := sequencesIn(t, w.Bytes())
	first := int64(total - len(seqs) + 1)
	for i, s := range seqs {
		if s != first+int64(i) {
			t.Fatalf("kept sequence %d at %d, want %d", s, i, first+int64(i))
		}
	}
	if seqs[len(seqs)-1] != int64(total) {
		t.Fatalf("last kept %d", seqs[len(seqs)-1])
	}
}

func TestOutboxKeepsTheNewestEventEvenWhenLarge(t *testing.T) {
	o := NewOutbox(10)
	mustSend(t, o, chunk("first"))
	mustSend(t, o, chunk("second"))
	if o.Pending() != 1 || o.Dropped() != 1 {
		t.Fatalf("pending %d, dropped %d", o.Pending(), o.Dropped())
	}
}

// blockingWriter blocks every write until release is closed.
type blockingWriter struct {
	entered chan struct{}
	release chan struct{}
	once    sync.Once
}

func (w *blockingWriter) Write(p []byte) (int, error) {
	w.once.Do(func() { close(w.entered) })
	<-w.release
	return len(p), nil
}

func TestABlockedWriteDoesNotStopAcknowledgements(t *testing.T) {
	o := NewOutbox(0)
	mustSend(t, o, chunk("kept while detached"))
	w := &blockingWriter{entered: make(chan struct{}), release: make(chan struct{})}
	done := make(chan error, 1)
	go func() {
		_, err := o.Attach(w)
		done <- err
	}()
	<-w.entered
	acked := make(chan error, 1)
	go func() { acked <- o.Acknowledge(Ack{Sequence: 1}) }()
	select {
	case err := <-acked:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("Acknowledge waited for a blocked write")
	}
	close(w.release)
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if o.Pending() != 0 {
		t.Fatalf("pending %d", o.Pending())
	}
}

func TestOutboxReadsAcknowledgements(t *testing.T) {
	o := NewOutbox(0)
	for range 70 {
		mustSend(t, o, chunk("x"))
	}
	var host bytes.Buffer
	for _, n := range []int64{64, 70} {
		if err := WriteMessage(&host, Ack{Sequence: n}); err != nil {
			t.Fatal(err)
		}
	}
	if err := o.ReadAcks(bytes.NewReader(host.Bytes())); err != nil {
		t.Fatal(err)
	}
	if o.Pending() != 0 {
		t.Fatalf("pending %d", o.Pending())
	}
	// A bad frame, a bad message and an acknowledgement of an event never
	// sent each end the loop with an error.
	var fe *FrameError
	if err := o.ReadAcks(bytes.NewReader([]byte{0, 0, 0, 0, 2})); !errors.As(err, &fe) {
		t.Fatalf("bad frame: %v", err)
	}
	bad, err := Frame{Type: FrameTypeJSON, Payload: []byte(`{"type":"ack","sequence":1,"x":1}`)}.Encode()
	if err != nil {
		t.Fatal(err)
	}
	if err := o.ReadAcks(bytes.NewReader(bad)); !isMessageError(err) {
		t.Fatalf("bad message: %v", err)
	}
	var future bytes.Buffer
	if err := WriteMessage(&future, Ack{Sequence: 71}); err != nil {
		t.Fatal(err)
	}
	if err := o.ReadAcks(&future); !isMessageError(err) {
		t.Fatalf("unsent: %v", err)
	}
	if err := o.ReadAcks(bytes.NewReader([]byte{0, 0})); !errors.As(err, &fe) {
		t.Fatalf("cut short: %v", err)
	}
}

func TestOutboxIsSafeForConcurrentUse(t *testing.T) {
	o := NewOutbox(64 * 1024)
	var w bytes.Buffer
	var wmu sync.Mutex
	mustAttach(t, o, writerFunc(func(p []byte) (int, error) {
		wmu.Lock()
		defer wmu.Unlock()
		return w.Write(p)
	}))
	var wg sync.WaitGroup
	for range 4 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for range 200 {
				if _, err := o.Send(chunk("concurrent")); err != nil {
					t.Error(err)
					return
				}
			}
		}()
	}
	wg.Add(1)
	go func() {
		defer wg.Done()
		for range 200 {
			if err := o.Acknowledge(Ack{Sequence: o.LastSequence()}); err != nil {
				t.Error(err)
				return
			}
		}
	}()
	wg.Wait()
	wmu.Lock()
	defer wmu.Unlock()
	seqs, _ := sequencesIn(t, w.Bytes())
	if len(seqs) != 800 {
		t.Fatalf("%d events written", len(seqs))
	}
	for i, s := range seqs {
		if s != int64(i+1) {
			t.Fatalf("event %d has sequence %d: writes are out of order", i, s)
		}
	}
}

type writerFunc func([]byte) (int, error)

func (f writerFunc) Write(p []byte) (int, error) { return f(p) }
