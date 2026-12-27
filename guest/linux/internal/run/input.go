package run

import (
	"io"
	"sync"
)

// inputQueue holds the bytes the host sent for the agent's input until the
// agent reads them, in order, with the end of input after them. It is bounded:
// beyond the limit push blocks, which stops the terminal reader, and the
// host's own flow control does the rest.
type inputQueue struct {
	mu     sync.Mutex
	cond   *sync.Cond
	chunks [][]byte
	held   int
	limit  int
	ended  bool // the host sent end of input
	closed bool // the agent is gone
}

func newInputQueue(limit int) *inputQueue {
	q := &inputQueue{limit: limit}
	q.cond = sync.NewCond(&q.mu)
	return q
}

// push queues data. Data after the end of input, or after the agent ended,
// is dropped.
func (q *inputQueue) push(data []byte) {
	q.mu.Lock()
	defer q.mu.Unlock()
	for !q.closed && !q.ended && q.held > 0 && q.held+len(data) > q.limit {
		q.cond.Wait()
	}
	if q.closed || q.ended {
		return
	}
	q.chunks = append(q.chunks, data)
	q.held += len(data)
	q.cond.Broadcast()
}

// end queues the end of input after the data already queued.
func (q *inputQueue) end() {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.ended = true
	q.cond.Broadcast()
}

// close drops what is queued and stops run.
func (q *inputQueue) close() {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.closed = true
	q.chunks = nil
	q.held = 0
	q.cond.Broadcast()
}

// run writes the queued data to w until the agent is gone. After the end of
// input and the last chunk it calls endInput once and returns.
func (q *inputQueue) run(w io.Writer, endInput func() error) {
	for {
		q.mu.Lock()
		for !q.closed && len(q.chunks) == 0 && !q.ended {
			q.cond.Wait()
		}
		if q.closed {
			q.mu.Unlock()
			return
		}
		if len(q.chunks) == 0 { // ended and drained
			q.mu.Unlock()
			_ = endInput()
			return
		}
		data := q.chunks[0]
		q.mu.Unlock()

		if _, err := w.Write(data); err != nil {
			q.close() // the agent no longer reads
			return
		}
		q.mu.Lock()
		if len(q.chunks) > 0 {
			q.chunks = q.chunks[1:]
			q.held -= len(data)
			q.cond.Broadcast()
		}
		q.mu.Unlock()
	}
}

// intake sits in front of an inputQueue so that the terminal reader does not
// wait behind a full queue: the reader hands data and end of input to intake,
// and one goroutine moves them, in order, into the queue, which may block.
// Intake holds up to limit bytes of its own; only when that is full too does
// data wait, so a resize or a signal frame is applied as long as the input
// that is outstanding stays below two limits.
type intake struct {
	q *inputQueue

	mu     sync.Mutex
	cond   *sync.Cond
	items  []intakeItem
	held   int
	limit  int
	closed bool
}

type intakeItem struct {
	data []byte
	end  bool
}

func newIntake(q *inputQueue, limit int) *intake {
	in := &intake{q: q, limit: limit}
	in.cond = sync.NewCond(&in.mu)
	go in.loop()
	return in
}

// data hands bytes over. It waits only while intake itself is full.
func (in *intake) data(b []byte) {
	in.mu.Lock()
	defer in.mu.Unlock()
	for !in.closed && in.held > 0 && in.held+len(b) > in.limit {
		in.cond.Wait()
	}
	if in.closed {
		return
	}
	in.items = append(in.items, intakeItem{data: b})
	in.held += len(b)
	in.cond.Broadcast()
}

// end hands the end of input over, after the data handed before.
func (in *intake) end() {
	in.mu.Lock()
	defer in.mu.Unlock()
	if in.closed {
		return
	}
	in.items = append(in.items, intakeItem{end: true})
	in.cond.Broadcast()
}

// close drops what is held and stops the queue too.
func (in *intake) close() {
	in.mu.Lock()
	in.closed = true
	in.items = nil
	in.held = 0
	in.cond.Broadcast()
	in.mu.Unlock()
	in.q.close()
}

func (in *intake) loop() {
	for {
		in.mu.Lock()
		for !in.closed && len(in.items) == 0 {
			in.cond.Wait()
		}
		if in.closed {
			in.mu.Unlock()
			return
		}
		it := in.items[0]
		in.items = in.items[1:]
		in.mu.Unlock()

		if it.end {
			in.q.end()
		} else {
			in.q.push(it.data) // may block; returns when the queue is closed
		}

		in.mu.Lock()
		in.held -= len(it.data)
		in.cond.Broadcast()
		in.mu.Unlock()
	}
}
