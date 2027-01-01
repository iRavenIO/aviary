package proxy

import (
	"bytes"
	"errors"
	"io"
	"math/rand/v2"
	"net/http"
	"runtime"
	"slices"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/modelcheck"
)

func (b *budget) queued() int {
	b.mu.Lock()
	defer b.mu.Unlock()
	return len(b.waiters)
}

// Two bodies wait for 32 MiB each and a small one asks to grow. The free
// budget holds the small one, so it is served and not refused.
func TestBudgetSmallBodyServedBesideLargeWaiters(t *testing.T) {
	const half, large, small = 16 << 20, 32 << 20, 64 << 10
	b := newBudget(BodyBudgetBytes)
	for _, n := range []int64{half, half, small} {
		if err := b.acquire(n, time.Hour); err != nil {
			t.Fatal(err)
		}
	}
	got := make(chan error, 2)
	for i := range 2 {
		go func() { got <- b.acquireHolding(large, half, time.Hour) }()
		for b.queued() != i+1 {
			runtime.Gosched()
		}
	}
	if err := b.acquireHolding(2*small, small, time.Hour); err != nil {
		t.Fatalf("small body refused with its budget free: %v", err)
	}
	if h := b.held(); h != 2*half+3*small || b.queued() != 2 {
		t.Fatalf("held %d, queued %d", h, b.queued())
	}
	// The small body ends, and then the large ones in turn.
	b.release(small)
	b.release(2 * small)
	if err := <-got; err != nil {
		t.Fatal(err)
	}
	b.release(half + large)
	if err := <-got; err != nil {
		t.Fatal(err)
	}
	b.release(half + large)
	if h := b.held(); h != 0 {
		t.Fatalf("held %d", h)
	}
}

var errBroken = errors.New("broken")

// edgeReader gives n bytes and then err. With together set, the last bytes
// come in the same call as err.
type edgeReader struct {
	n        int
	err      error
	together bool
}

func (r *edgeReader) Read(p []byte) (int, error) {
	k := min(len(p), r.n, 1<<20)
	r.n -= k
	if r.n == 0 && (r.together || k == 0) {
		return k, r.err
	}
	return k, nil
}

// A body of unknown length up to the limit is read with the run's real
// budget; one byte more is too long, not a full budget.
func TestReadBudgetedAtTheLimit(t *testing.T) {
	for _, limit := range []int64{modelcheck.MaxBodyBytes, 0, 1, bodyFirstBuffer - 1, 4 * bodyFirstBuffer} {
		for _, over := range []int64{-1, 0, 1} {
			for _, together := range []bool{false, true} {
				for _, end := range []error{io.EOF, errBroken} {
					n := limit + over
					if n < 0 {
						continue
					}
					b := newBudget(BodyBudgetBytes)
					r := &edgeReader{n: int(n), err: end, together: together}
					body, held, err := readBudgeted(r, -1, limit, b, time.Hour, 0)
					var want error
					switch {
					case over > 0:
						want = errBodyTooLong
					case end != io.EOF:
						want = end
					}
					if !errors.Is(err, want) {
						t.Fatalf("limit %d, over %d, together %v, end %v: %v", limit, over, together, end, err)
					}
					if want == nil && (int64(len(body)) != n || int64(cap(body)) > limit || held != int64(cap(body))) {
						t.Fatalf("limit %d, over %d: len %d, cap %d, held %d", limit, over, len(body), cap(body), held)
					}
					if b.held() != held || (err != nil && held != 0) {
						t.Fatalf("limit %d, over %d: held %d, budget %d", limit, over, held, b.held())
					}
					b.release(held)
				}
			}
		}
	}
}

// Random bodies in a random order, one step at a time: each step ends when
// every caller has returned or is queued, so a seed gives one history. The
// budget holds exactly what the bodies hold and never more than its size, a
// body is refused only when no queued body that holds budget fits, and every
// body ends.
func TestBudgetRandomOrders(t *testing.T) {
	const size = 64
	type body struct {
		held, want, limit int64
		waiting           bool
	}
	type result struct {
		id  int
		err error
	}
	for seed := range uint64(300) {
		rng := rand.New(rand.NewPCG(seed, 10))
		b := newBudget(size)
		results := make(chan result, 16)
		bodies := make([]body, 2+rng.IntN(10))
		live := make([]int, len(bodies))
		for i := range bodies {
			bodies[i].limit = 1 + rng.Int64N(size/2)
			live[i] = i
		}
		waiting := 0
		// old is the buffer a served body has not yet released.
		old := make([]int64, len(bodies))
		settle := func() {
			for waiting > b.queued() {
				r := <-results
				waiting--
				x := &bodies[r.id]
				x.waiting = false
				if r.err == nil {
					old[r.id], x.held = x.held, x.want // released at the next step
					continue
				}
				b.mu.Lock()
				for _, w := range b.waiters {
					if w.held > 0 && w.n <= b.free {
						t.Errorf("seed %d: refused while %d fits in %d", seed, w.n, b.free)
					}
				}
				if x.want <= b.free {
					t.Errorf("seed %d: refused %d with %d free", seed, x.want, b.free)
				}
				b.mu.Unlock()
				b.release(x.held)
				x.held = 0
				live = slices.DeleteFunc(live, func(i int) bool { return i == r.id })
			}
		}
		for len(live) > 0 {
			var ready []int
			for _, i := range live {
				if !bodies[i].waiting {
					ready = append(ready, i)
				}
			}
			if len(ready) == 0 {
				t.Fatalf("seed %d: every body waits, held %d", seed, b.held())
			}
			id := ready[rng.IntN(len(ready))]
			x := &bodies[id]
			switch {
			case old[id] > 0:
				b.release(old[id])
				old[id] = 0
			case x.held == x.limit || (x.held > 0 && rng.IntN(3) == 0):
				b.release(x.held)
				x.held = 0
				live = slices.DeleteFunc(live, func(i int) bool { return i == id })
			default:
				held := x.held
				x.want = min(2*held, x.limit)
				if held == 0 {
					x.want = 1 + rng.Int64N(x.limit)
				}
				x.waiting = true
				waiting++
				queued, want, done := b.queued(), x.want, len(results)
				go func() { results <- result{id, b.acquireHolding(want, held, time.Hour)} }()
				for b.queued() == queued && len(results) == done {
					runtime.Gosched()
				}
			}
			settle()
			var sum int64
			for i := range bodies {
				sum += bodies[i].held + old[i]
			}
			if h := b.held(); h != sum || h > size {
				t.Fatalf("seed %d: budget holds %d, bodies %d", seed, h, sum)
			}
		}
		if h := b.held(); h != 0 || b.queued() != 0 {
			t.Fatalf("seed %d: held %d at the end", seed, h)
		}
	}
}

// Readers of random lengths, limits and step sizes share one small budget.
func TestReadBudgetedRandomBodies(t *testing.T) {
	const size = 1 << 20
	rng := rand.New(rand.NewPCG(1, 6))
	for range 20 {
		b := newBudget(size)
		var wg sync.WaitGroup
		for range 16 {
			limit := rng.Int64N(size / 2)
			data := make([]byte, rng.Int64N(limit+limit/4+1))
			step := 1024 + rng.IntN(64<<10)
			wg.Add(1)
			go func() {
				defer wg.Done()
				body, held, err := readBudgeted(&slowReader{data: data, step: step}, -1, limit, b, time.Hour, 0)
				if h := b.held(); h > size {
					t.Errorf("budget holds %d", h)
				}
				switch {
				case errors.Is(err, errNoBudget):
				case int64(len(data)) > limit:
					if !errors.Is(err, errBodyTooLong) {
						t.Errorf("len %d, limit %d: %v", len(data), limit, err)
					}
				case err != nil || !bytes.Equal(body, data):
					t.Errorf("len %d, limit %d: %v", len(data), limit, err)
				}
				b.release(held)
			}()
		}
		wg.Wait()
		if h := b.held(); h != 0 {
			t.Fatalf("held %d at the end", h)
		}
	}
}

// A chunked model body over the rule's limit is answered with the limit.
func TestModelBodyOverLimitText(t *testing.T) {
	r := modelRule()
	r.MaxRequestBytes = 16
	h := newHarness(t, allowlist(r))
	resp, text, _ := h.call("api.anthropic.com", "POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\n"+
		"Transfer-Encoding: chunked\r\nX-Api-Key: "+placeholder+"\r\n\r\n11\r\n01234567890123456\r\n0\r\n\r\n")
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("status %d", resp.StatusCode)
	}
	mustContain(t, string(text), "over the limit of 16 bytes", "Send a smaller request")
	if n := len(h.inj.requests()); n != 0 {
		t.Fatalf("injector got %d requests", n)
	}
}
