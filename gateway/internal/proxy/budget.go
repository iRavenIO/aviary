package proxy

import (
	"errors"
	"io"
	"sync"
	"time"
)

// Body budget (review finding B2-1, survey G3, ruling G17).
//
// A request on a rule that names a schema is read into memory whole before
// the model API check. All such bodies of one run share BodyBudgetBytes.
// A body takes budget for the buffer it needs before the buffer exists: the
// declared length when there is one, otherwise a small first buffer that
// grows by doubling, each step taken from the budget before it is made. A
// request that cannot get its budget within BodyBudgetWait is answered 503.
//
// Worst case memory held for request bodies by one av-proxy: BodyBudgetBytes
// (64 MiB), whatever the number of streams. While a buffer doubles, the old
// and the new buffer both count, so the cap holds during the copy too. A
// released buffer stays in the heap until the garbage collector runs, so
// the process may briefly hold up to about twice that before collection. The
// model check's parse tree is not counted here; package modelcheck bounds it
// in proportion to the body.
const (
	// BodyBudgetBytes is the memory, in bytes, that all buffered request
	// bodies of a run may hold at once.
	BodyBudgetBytes = 64 << 20
	// BodyBudgetWait bounds the wait of one request for body budget.
	BodyBudgetWait = 10 * time.Second
	// bodyFirstBuffer is the first buffer for a body of unknown length.
	bodyFirstBuffer = 64 << 10
)

// ReasonBodyBudget is the record reason of a request that got no budget.
const ReasonBodyBudget = "request body memory budget is full"

// errNoBudget means the budget did not free up in time, or the server is
// stopping.
var errNoBudget = errors.New("proxy: no body budget")

// budget is a weighted semaphore of bytes. Waiters are served in order, so a
// large request is not starved by a run of small ones.
type budget struct {
	mu      sync.Mutex
	free    int64
	size    int64
	waiters []*budgetWaiter
	stop    chan struct{}
}

type budgetWaiter struct {
	n     int64
	ready chan struct{}
}

func newBudget(size int64) *budget {
	return &budget{free: size, size: size, stop: make(chan struct{})}
}

// acquire takes n bytes, waiting up to wait. It fails at once when n is more
// than the whole budget or the budget is closed.
func (b *budget) acquire(n int64, wait time.Duration) error {
	if n <= 0 {
		return nil
	}
	b.mu.Lock()
	if n > b.size {
		b.mu.Unlock()
		return errNoBudget
	}
	select {
	case <-b.stop:
		b.mu.Unlock()
		return errNoBudget
	default:
	}
	if len(b.waiters) == 0 && b.free >= n {
		b.free -= n
		b.mu.Unlock()
		return nil
	}
	w := &budgetWaiter{n: n, ready: make(chan struct{})}
	b.waiters = append(b.waiters, w)
	b.mu.Unlock()

	t := time.NewTimer(wait)
	defer t.Stop()
	select {
	case <-w.ready:
		return nil
	case <-t.C:
	case <-b.stop:
	}
	b.mu.Lock()
	select {
	case <-w.ready:
		// Granted while the timer fired: give it back.
		b.free += n
	default:
		for i, x := range b.waiters {
			if x == w {
				b.waiters = append(b.waiters[:i], b.waiters[i+1:]...)
				break
			}
		}
	}
	b.grantLocked()
	b.mu.Unlock()
	return errNoBudget
}

// release gives n bytes back.
func (b *budget) release(n int64) {
	if n <= 0 {
		return
	}
	b.mu.Lock()
	b.free += n
	if b.free > b.size {
		panic("proxy: body budget released more than it holds")
	}
	b.grantLocked()
	b.mu.Unlock()
}

// grantLocked serves waiters in order while the first one fits.
func (b *budget) grantLocked() {
	for len(b.waiters) > 0 && b.waiters[0].n <= b.free {
		w := b.waiters[0]
		b.waiters = b.waiters[1:]
		b.free -= w.n
		close(w.ready)
	}
}

// close wakes every waiter with a failure and refuses later requests.
func (b *budget) close() {
	b.mu.Lock()
	defer b.mu.Unlock()
	select {
	case <-b.stop:
	default:
		close(b.stop)
	}
}

// held returns the bytes taken now, for tests.
func (b *budget) held() int64 {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.size - b.free
}

// errBodyTooLong means the body is longer than the limit.
var errBodyTooLong = errors.New("proxy: body longer than the limit")

// readBudgeted reads r whole, up to limit bytes, taking budget for every
// buffer before it is made. known is the declared length, or a negative
// number when there is none. On success it returns the body and the bytes it
// holds; the caller releases them. On an error it holds nothing.
func readBudgeted(r io.Reader, known, limit int64, b *budget, wait time.Duration) ([]byte, int64, error) {
	deadline := time.Now().Add(wait)
	first := int64(bodyFirstBuffer)
	if known >= 0 {
		if known > limit {
			return nil, 0, errBodyTooLong
		}
		// One more byte shows a body longer than it said; httpcanon ends a
		// declared body at its length, so it is never used.
		first = known + 1
	}
	if first > limit+1 {
		first = limit + 1
	}
	if err := b.acquire(first, time.Until(deadline)); err != nil {
		return nil, 0, err
	}
	held := first
	buf := make([]byte, 0, first)
	for {
		if len(buf) == cap(buf) {
			if int64(len(buf)) > limit {
				b.release(held)
				return nil, 0, errBodyTooLong
			}
			next := 2 * int64(cap(buf))
			if next > limit+1 {
				next = limit + 1
			}
			if err := b.acquire(next, time.Until(deadline)); err != nil {
				b.release(held)
				return nil, 0, err
			}
			grown := make([]byte, len(buf), next)
			copy(grown, buf)
			b.release(held)
			buf, held = grown, next
		}
		n, err := r.Read(buf[len(buf):cap(buf)])
		buf = buf[:len(buf)+n]
		if errors.Is(err, io.EOF) {
			if int64(len(buf)) > limit {
				b.release(held)
				return nil, 0, errBodyTooLong
			}
			return buf, held, nil
		}
		if err != nil {
			b.release(held)
			return nil, 0, err
		}
	}
}
