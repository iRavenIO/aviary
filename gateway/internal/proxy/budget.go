package proxy

import (
	"errors"
	"io"
	"slices"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/streamread"
)

// Body budget.
//
// A request on a rule that names a schema is read into memory whole before
// the model API check. All such bodies of one run share BodyBudgetBytes.
// A body takes budget for the buffer it needs before the buffer exists: the
// declared length when there is one, otherwise a small first buffer that
// grows by doubling, each step taken from the budget before it is made. A
// request that cannot get its budget within BodyBudgetWait is answered 503.
//
// A body that grows holds its old buffer while it waits, so it is served
// before bodies that hold nothing yet. When all the budget is held by bodies
// that wait to grow and the first of them does not fit, one behind it that
// does fit is served: it can end and give its budget back. When none fits,
// none can ever go on: the last of them is refused at once, and its budget
// lets the others go on.
//
// No buffer is larger than the limit of its body. A body of unknown length
// that fills the limit reads one more byte into a small array to learn
// whether it has ended.
//
// Worst case memory held for request bodies by one av-proxy: BodyBudgetBytes
// (64 MiB), whatever the number of streams. The window of a compressed body
// takes budget too while the body is opened. While a buffer doubles, the old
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
	n    int64
	held int64 // budget the caller keeps while it waits
	// refused is set before ready is closed: no budget was taken.
	refused bool
	ready   chan struct{}
}

func newBudget(size int64) *budget {
	return &budget{free: size, size: size, stop: make(chan struct{})}
}

// acquire takes n bytes, waiting up to wait. It fails at once when n is more
// than the whole budget or the budget is closed.
func (b *budget) acquire(n int64, wait time.Duration) error {
	return b.acquireHolding(n, 0, wait)
}

// acquireHolding is acquire for a caller that keeps held bytes of the budget
// while it waits.
func (b *budget) acquireHolding(n, held int64, wait time.Duration) error {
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
	// A caller that holds budget goes before those that hold none.
	at := len(b.waiters)
	if held > 0 {
		for at > 0 && b.waiters[at-1].held == 0 {
			at--
		}
	}
	if at == 0 && b.free >= n {
		b.free -= n
		b.mu.Unlock()
		return nil
	}
	w := &budgetWaiter{n: n, held: held, ready: make(chan struct{})}
	b.waiters = slices.Insert(b.waiters, at, w)
	b.grantLocked()
	b.mu.Unlock()

	t := time.NewTimer(wait)
	defer t.Stop()
	select {
	case <-w.ready:
		if w.refused {
			return errNoBudget
		}
		return nil
	case <-t.C:
	case <-b.stop:
	}
	b.mu.Lock()
	select {
	case <-w.ready:
		// Granted while the timer fired: give it back.
		if !w.refused {
			b.free += n
		}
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

// grantLocked serves waiters in order while the first one fits. When that
// stops for good, unstickLocked serves or refuses one, and it goes on.
func (b *budget) grantLocked() {
	for {
		for len(b.waiters) > 0 && b.waiters[0].n <= b.free {
			b.serveLocked(0)
		}
		if !b.unstickLocked() {
			return
		}
	}
}

// serveLocked takes the budget of waiter i and wakes it.
func (b *budget) serveLocked(i int) {
	w := b.waiters[i]
	b.waiters = slices.Delete(b.waiters, i, i+1)
	b.free -= w.n
	close(w.ready)
}

// unstickLocked acts when the waiters hold all the budget that is taken, so
// that nothing else can give budget back. It serves the first waiter that
// holds budget and fits in what is free; when none fits, it refuses the last
// one that holds budget. It reports whether it did either.
//
// Waiters that hold nothing are never served out of order, and a new one
// queues behind all the others, so they do not starve those in front.
func (b *budget) unstickLocked() bool {
	var held int64
	last := -1
	for i, w := range b.waiters {
		if w.held > 0 {
			held += w.held
			last = i
		}
	}
	if last < 0 || held < b.size-b.free {
		return false
	}
	for i, w := range b.waiters {
		if w.held > 0 && w.n <= b.free {
			b.serveLocked(i)
			return true
		}
	}
	w := b.waiters[last]
	b.waiters = slices.Delete(b.waiters, last, last+1)
	w.refused = true
	close(w.ready)
	return true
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
// holds; the caller releases them. On an error it holds nothing. before is what
// the caller holds already.
func readBudgeted(r io.Reader, known, limit int64, b *budget, wait time.Duration, before int64) ([]byte, int64, error) {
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
	if first > limit {
		first = limit
	}
	if err := b.acquireHolding(first, before, time.Until(deadline)); err != nil {
		return nil, 0, err
	}
	held := first
	buf := make([]byte, 0, first)
	for {
		if len(buf) == cap(buf) {
			if int64(len(buf)) >= limit {
				if err := atEnd(r); err != nil {
					b.release(held)
					return nil, 0, err
				}
				return buf, held, nil
			}
			next := 2 * int64(cap(buf))
			if next > limit {
				next = limit
			}
			if err := b.acquireHolding(next, before+held, time.Until(deadline)); err != nil {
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
			return buf, held, nil
		}
		if err != nil {
			b.release(held)
			return nil, 0, err
		}
	}
}

// openBudgeted reads the body that was sent with coding, as readBudgeted does.
// The window of the coding takes budget for as long as it reads; held is what
// the caller holds for body.
func openBudgeted(coding string, body []byte, limit int64, b *budget, wait time.Duration, held int64) ([]byte, int64, error) {
	deadline := time.Now().Add(wait)
	window := streamread.Window(coding, body)
	if err := b.acquireHolding(window, held, wait); err != nil {
		return nil, 0, err
	}
	defer b.release(window)
	return readBudgeted(streamread.Open(coding, body), -1, limit, b, time.Until(deadline), held+window)
}

// atEnd reads past a body that has reached its limit. It returns nil at the
// end of r and errBodyTooLong when r holds one more byte.
func atEnd(r io.Reader) error {
	var one [1]byte
	for {
		n, err := r.Read(one[:])
		switch {
		case n > 0:
			return errBodyTooLong
		case errors.Is(err, io.EOF):
			return nil
		case err != nil:
			return err
		}
	}
}
