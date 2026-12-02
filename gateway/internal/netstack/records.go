package netstack

import (
	"context"
	"io"
	"sync"

	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// RecordQueueLength is the records waiting to be written at once. Over it a
// record is dropped and counted as record-overflow, so a slow reader of the
// record descriptor never stalls the stack. Spec is silent: 1024.
const RecordQueueLength = 1024

// Recorder writes records to the record descriptor in order. Send never
// blocks.
type Recorder struct {
	counters *Counters
	queue    chan wire.Message
	mu       sync.Mutex
	closed   bool
	done     chan struct{}
}

// NewRecorder returns a recorder that counts its own drops in counters.
func NewRecorder(counters *Counters, length int) *Recorder {
	if length <= 0 {
		length = RecordQueueLength
	}
	return &Recorder{counters: counters, queue: make(chan wire.Message, length), done: make(chan struct{})}
}

// Send queues m. An invalid record is dropped and counted, never written,
// so the record descriptor only ever carries valid frames.
func (r *Recorder) Send(m wire.Message) {
	if err := m.Validate(); err != nil {
		r.counters.Add(KindRecordInvalid)
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closed {
		r.counters.Add(KindRecordOverflow)
		return
	}
	select {
	case r.queue <- m:
	default:
		r.counters.Add(KindRecordOverflow)
	}
}

// Close stops taking records. Run writes the ones already queued and
// returns.
func (r *Recorder) Close() {
	r.mu.Lock()
	defer r.mu.Unlock()
	if !r.closed {
		r.closed = true
		close(r.queue)
	}
}

// Run writes queued records to w until Close, or until ctx is done. It
// returns the first write error; the caller then ends the run, since
// aviaryd no longer sees what the VM does.
func (r *Recorder) Run(ctx context.Context, out io.Writer) error {
	defer close(r.done)
	w := wire.NewWriter(out)
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case m, ok := <-r.queue:
			if !ok {
				return nil
			}
			if err := wire.WriteMessage(w, m); err != nil {
				return err
			}
		}
	}
}

// Done is closed when Run has returned.
func (r *Recorder) Done() <-chan struct{} { return r.done }
