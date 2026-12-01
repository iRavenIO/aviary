package run

import (
	"net"
	"sync"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// hub holds the agent's output until a host connection takes it, and puts
// it on the terminal channel in the order it was made.
//
// Output made before the host connects, or while it is away, waits here. Its
// size is bounded: beyond the limit push blocks, so the pump stops reading,
// and the agent blocks on its own write. A frame leaves the queue only after
// it was written in full, so a connection that drops loses nothing.
type hub struct {
	mu    sync.Mutex
	cond  *sync.Cond
	q     []hubItem
	held  int // bytes of data and stderr in q
	limit int
	conn  net.Conn
	shut  bool
	log   func(format string, args ...any)

	exitWritten chan struct{}
	exitOnce    sync.Once
}

type hubItem struct {
	frame proto.TerminalFrame
	size  int
	exit  bool
}

func newHub(limit int, log func(string, ...any)) *hub {
	h := &hub{limit: limit, log: log, exitWritten: make(chan struct{})}
	h.cond = sync.NewCond(&h.mu)
	return h
}

// push queues output of one kind: proto.TerminalTypeData or
// proto.TerminalTypeStderr. It blocks while the queue is full. False when the
// hub is shut.
func (h *hub) push(typ byte, data []byte) bool {
	var frame proto.TerminalFrame
	if typ == proto.TerminalTypeStderr {
		frame = proto.TerminalStderr{Bytes: data}
	} else {
		frame = proto.TerminalData{Bytes: data}
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	// An empty queue always takes the next chunk, so a chunk larger than the
	// limit cannot wait forever.
	for !h.shut && h.held > 0 && h.held+len(data) > h.limit {
		h.cond.Wait()
	}
	if h.shut {
		return false
	}
	h.q = append(h.q, hubItem{frame: frame, size: len(data)})
	h.held += len(data)
	h.cond.Broadcast()
	return true
}

// finish queues the exit frame. It goes after everything pushed before, and
// is queued after shutdown as well.
func (h *hub) finish(code, signal int64) {
	h.mu.Lock()
	defer h.mu.Unlock()
	// Also after shutdown: only data is dropped there, the exit frame is not.
	h.q = append(h.q, hubItem{frame: proto.TerminalExit{Code: code, Signal: signal}, exit: true})
	h.cond.Broadcast()
}

// shutdown drops the data that is queued, refuses more, and wakes every
// waiter. The exit frame, queued later by finish, is still sent.
func (h *hub) shutdown() {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.shut = true
	h.q = nil
	h.held = 0
	h.cond.Broadcast()
}

// attach makes c the connection that takes the queue. A connection attached
// before is replaced; its writer ends.
func (h *hub) attach(c net.Conn) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.conn = c
	h.cond.Broadcast()
}

func (h *hub) detach(c net.Conn) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.conn == c {
		h.conn = nil
	}
	h.cond.Broadcast()
}

// write sends the queue to c until c is detached or a write fails. A failed
// write closes c, so the reader of c ends too.
func (h *hub) write(c net.Conn) {
	h.mu.Lock()
	for {
		// After shutdown the writer stays: the exit frame can still be queued.
		for h.conn == c && len(h.q) == 0 {
			h.cond.Wait()
		}
		if h.conn != c {
			h.mu.Unlock()
			return
		}
		it := h.q[0]
		h.mu.Unlock()

		b, err := proto.MarshalTerminalFrame(it.frame, proto.FromGuest)
		if err == nil {
			_, err = c.Write(b)
		}

		h.mu.Lock()
		if err != nil {
			h.mu.Unlock()
			h.log("terminal channel: write failed, output kept: %v", err)
			_ = c.Close()
			return
		}
		if h.conn == c && len(h.q) > 0 {
			h.q = h.q[1:]
			h.held -= it.size
			h.cond.Broadcast()
		}
		if it.exit {
			h.exitOnce.Do(func() { close(h.exitWritten) })
		}
	}
}
