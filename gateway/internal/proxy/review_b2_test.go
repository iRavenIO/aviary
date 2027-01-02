package proxy

import (
	"bufio"
	"bytes"
	"errors"
	"fmt"
	"github.com/iRavenIO/aviary/gateway/internal/passfd"
	"io"
	"net/http"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// Negative tests for the body budget, streams and compression.

func smallBudget(size int64, wait time.Duration) func(*Config) {
	return func(c *Config) {
		c.BodyBudget = size
		c.BodyWait = wait
	}
}

func TestBudgetSemaphore(t *testing.T) {
	b := newBudget(100)
	if err := b.acquire(101, time.Second); !errors.Is(err, errNoBudget) {
		t.Fatalf("more than the whole budget: %v", err)
	}
	if err := b.acquire(80, time.Second); err != nil {
		t.Fatal(err)
	}
	start := time.Now()
	if err := b.acquire(30, 50*time.Millisecond); !errors.Is(err, errNoBudget) {
		t.Fatalf("over budget: %v", err)
	}
	if time.Since(start) < 40*time.Millisecond {
		t.Fatal("did not wait")
	}
	// A waiter is served when budget comes back.
	got := make(chan error, 1)
	go func() { got <- b.acquire(30, 5*time.Second) }()
	time.Sleep(20 * time.Millisecond)
	b.release(80)
	if err := <-got; err != nil {
		t.Fatalf("after release: %v", err)
	}
	if b.held() != 30 {
		t.Fatalf("held %d", b.held())
	}
	// close wakes a waiter and refuses later requests.
	go func() { got <- b.acquire(90, 5*time.Second) }()
	time.Sleep(20 * time.Millisecond)
	b.close()
	if err := <-got; !errors.Is(err, errNoBudget) {
		t.Fatalf("after close: %v", err)
	}
	if err := b.acquire(1, time.Second); !errors.Is(err, errNoBudget) {
		t.Fatalf("closed: %v", err)
	}
	b.release(30)
	if b.held() != 0 {
		t.Fatalf("held %d after all released", b.held())
	}
}

// slowReader returns its data in small reads, as a chunked body arrives.
type slowReader struct {
	data []byte
	step int
}

func (r *slowReader) Read(p []byte) (int, error) {
	if len(r.data) == 0 {
		return 0, io.EOF
	}
	n := min(len(p), r.step, len(r.data))
	copy(p, r.data[:n])
	r.data = r.data[n:]
	return n, nil
}

func TestReadBudgetedUnknownLength(t *testing.T) {
	data := bytes.Repeat([]byte("a"), 300<<10)
	b := newBudget(1 << 20)
	body, held, err := readBudgeted(&slowReader{data: data, step: 4096}, -1, 1<<20, b, time.Second, 0)
	if err != nil || !bytes.Equal(body, data) {
		t.Fatalf("read: %v", err)
	}
	if held != int64(cap(body)) || held > 1<<20 || b.held() != held {
		t.Fatalf("held %d, cap %d, budget %d", held, cap(body), b.held())
	}
	b.release(held)

	// A body that would grow past the free budget fails and holds nothing.
	if err := b.acquire(900<<10, time.Second); err != nil {
		t.Fatal(err)
	}
	_, held, err = readBudgeted(&slowReader{data: data, step: 4096}, -1, 1<<20, b, 50*time.Millisecond, 0)
	if !errors.Is(err, errNoBudget) || held != 0 || b.held() != 900<<10 {
		t.Fatalf("err %v, held %d, budget %d", err, held, b.held())
	}
	b.release(900 << 10)

	// Longer than the limit, declared or not.
	if _, _, err := readBudgeted(bytes.NewReader(data), int64(len(data)), 1000, b, time.Second, 0); !errors.Is(err, errBodyTooLong) {
		t.Fatalf("declared: %v", err)
	}
	if _, _, err := readBudgeted(&slowReader{data: data, step: 4096}, -1, 1000, b, time.Second, 0); !errors.Is(err, errBodyTooLong) {
		t.Fatalf("unknown: %v", err)
	}
	if b.held() != 0 {
		t.Fatalf("budget holds %d after refusals", b.held())
	}
}

// gatedReader holds its first read until every reader of the group has made
// one, so all of them hold their first buffer before any buffer grows.
type gatedReader struct {
	slowReader
	group *sync.WaitGroup
	once  sync.Once
}

func (r *gatedReader) Read(p []byte) (int, error) {
	r.once.Do(func() {
		r.group.Done()
		r.group.Wait()
	})
	return r.slowReader.Read(p)
}

// Bodies that all hold budget and all wait to grow can never free any. One is
// refused at once, so the other is read, with no wait for the deadline.
func TestReadBudgetedGrowDeadlock(t *testing.T) {
	const size = 3 * bodyFirstBuffer
	b := newBudget(size)
	data := bytes.Repeat([]byte("c"), bodyFirstBuffer+1)
	var group sync.WaitGroup
	group.Add(2)
	got := make(chan error, 2)
	for range 2 {
		go func() {
			r := &gatedReader{slowReader: slowReader{data: data, step: 8192}, group: &group}
			_, held, err := readBudgeted(r, -1, 2*bodyFirstBuffer-1, b, time.Hour, 0)
			b.release(held)
			got <- err
		}()
	}
	ok, refused := 0, 0
	for range 2 {
		select {
		case err := <-got:
			switch {
			case err == nil:
				ok++
			case errors.Is(err, errNoBudget):
				refused++
			default:
				t.Errorf("read: %v", err)
			}
		case <-time.After(30 * time.Second):
			t.Fatalf("deadlock: both bodies wait to grow, held %d", b.held())
		}
	}
	if ok != 1 || refused != 1 || b.held() != 0 {
		t.Fatalf("ok %d, refused %d, held %d", ok, refused, b.held())
	}
}

// Many bodies at once never hold more than the budget, and give it all back.
// The wait never ends in the test, so the load of the machine decides nothing.
func TestReadBudgetedConcurrent(t *testing.T) {
	const size = 1 << 20
	b := newBudget(size)
	data := bytes.Repeat([]byte("b"), 200<<10)
	var wg sync.WaitGroup
	var mu sync.Mutex
	ok, refused := 0, 0
	for i := 0; i < 24; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			body, held, err := readBudgeted(&slowReader{data: data, step: 8192}, -1, 512<<10, b, time.Hour, 0)
			if h := b.held(); h > size {
				t.Errorf("budget holds %d", h)
			}
			mu.Lock()
			defer mu.Unlock()
			switch {
			case err == nil && bytes.Equal(body, data):
				ok++
				b.release(held)
			case errors.Is(err, errNoBudget):
				refused++
			default:
				t.Errorf("read: %v", err)
			}
		}()
	}
	wg.Wait()
	if ok == 0 || b.held() != 0 {
		t.Fatalf("ok %d, refused %d, held %d", ok, refused, b.held())
	}
}

// A model API body that gets no budget in time is answered 503 by
// Aviary and recorded; it never reaches the injector.
func TestModelBodyBudgetFull(t *testing.T) {
	h := newHarness(t, allowlist(modelRule()), smallBudget(4096, 100*time.Millisecond))
	if err := h.srv.bodies.acquire(4096-10, time.Second); err != nil {
		t.Fatal(err)
	}
	resp, _ := modelRequest(t, h, validMessages, "X-Api-Key: "+placeholder+"\r\n")
	if resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("status %d", resp.StatusCode)
	}
	mustContain(t, bodyOf(resp), "Aviary", ReasonBodyBudget)
	ex := h.exchanges()
	if len(ex) != 1 || ex[0].Status != http.StatusServiceUnavailable || ex[0].Reason != ReasonBodyBudget {
		t.Fatalf("exchanges %+v", ex)
	}
	if n := len(h.inj.requests()); n != 0 {
		t.Fatalf("injector got %d requests", n)
	}

	// With the budget back the same request goes through, and its budget
	// is returned once the body is sent.
	h.srv.bodies.release(4096 - 10)
	resp, _ = modelRequest(t, h, validMessages, "X-Api-Key: "+placeholder+"\r\n")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status %d: %s", resp.StatusCode, bodyOf(resp))
	}
	if held := h.srv.bodies.held(); held != 0 {
		t.Fatalf("budget holds %d after the exchange", held)
	}
}

// A body with an encoding that the gateway does not open is refused by name, before any
// body budget is taken.
func TestModelBodyContentEncoding(t *testing.T) {
	for name, hdr := range map[string]string{
		"gzip twice": "Content-Encoding: gzip, gzip\r\n",
		"upper":      "Content-Encoding: DEFLATE\r\n",
		"list":       "Content-Encoding: identity, compress\r\n",
		"two fields": "Content-Encoding: identity\r\nContent-Encoding: deflate\r\n",
	} {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t, allowlist(modelRule()), smallBudget(4096, 50*time.Millisecond))
			// The whole budget is taken: a refusal after buffering would be
			// a 503, so a 403 shows the body was never buffered.
			if err := h.srv.bodies.acquire(4096, time.Second); err != nil {
				t.Fatal(err)
			}
			resp, _ := modelRequest(t, h, validMessages, "X-Api-Key: "+placeholder+"\r\n"+hdr)
			if resp.StatusCode != http.StatusForbidden {
				t.Fatalf("status %d", resp.StatusCode)
			}
			mustContain(t, bodyOf(resp), "Aviary", "content-encoding")
			ex := h.exchanges()
			if len(ex) != 1 || ex[0].Decision != wire.DecisionBlocked || !strings.Contains(ex[0].Reason, "content-encoding") {
				t.Fatalf("exchanges %+v", ex)
			}
			if n := len(h.inj.requests()); n != 0 {
				t.Fatalf("injector got %d requests", n)
			}
		})
	}
	t.Run("identity passes", func(t *testing.T) {
		h := newHarness(t, allowlist(modelRule()))
		resp, _ := modelRequest(t, h, validMessages, "X-Api-Key: "+placeholder+"\r\nContent-Encoding: identity\r\n")
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("status %d: %s", resp.StatusCode, bodyOf(resp))
		}
	})
}

// A stream that cannot be made fails that request with 503 and a
// record; the run goes on and the next request goes through.
func TestStreamUnavailableFailsOneRequest(t *testing.T) {
	h := newHarness(t, allowlist(rule("docs", "docs.example.com")))
	h.inj.mu.Lock()
	h.inj.openErr = fmt.Errorf("%w: socket pair: %w", ErrStreamUnavailable, syscall.EMFILE)
	h.inj.mu.Unlock()
	c, _ := h.dial("docs.example.com", 80)
	resp := roundTrip(t, c, bufio.NewReader(c), "GET / HTTP/1.1\r\nHost: docs.example.com\r\n\r\n")
	if resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("status %d", resp.StatusCode)
	}
	mustContain(t, bodyOf(resp), "Aviary")
	_ = c.Close()

	h.inj.mu.Lock()
	h.inj.openErr = nil
	h.inj.mu.Unlock()
	c, _ = h.dial("docs.example.com", 80)
	resp = roundTrip(t, c, bufio.NewReader(c), "GET / HTTP/1.1\r\nHost: docs.example.com\r\n\r\n")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("second request: status %d", resp.StatusCode)
	}
	_ = c.Close()
	select {
	case err := <-h.done:
		h.runErr, h.finished = err, true
		t.Fatalf("Run ended: %v", err)
	default:
	}
	// Records are written after the answer, so wait for them.
	var found bool
	deadline := time.Now().Add(5 * time.Second)
	for !found && time.Now().Before(deadline) {
		for _, e := range h.exchanges() {
			if e.Status == http.StatusServiceUnavailable && e.Reason == ReasonNoStream {
				found = true
			}
		}
		if !found {
			time.Sleep(5 * time.Millisecond)
		}
	}
	if !found {
		t.Fatalf("no 503 record: %+v", h.exchanges())
	}
}

// At the channel: a failed socket pair is ErrStreamUnavailable and
// leaves the channel usable.
func TestInjectorChannelSocketPairFails(t *testing.T) {
	a, b := unixPair(t)
	ch := NewInjectorChannel(a)
	passfd.Socketpair = func(int, int, int) ([2]int, error) { return [2]int{}, syscall.EMFILE }
	t.Cleanup(func() { passfd.Socketpair = syscall.Socketpair })
	_, err := ch.Open()
	if !errors.Is(err, ErrStreamUnavailable) || !errors.Is(err, syscall.EMFILE) || errors.Is(err, ErrInjectorChannel) {
		t.Fatalf("open: %v", err)
	}
	passfd.Socketpair = syscall.Socketpair
	local, err := ch.Open()
	if err != nil {
		t.Fatalf("open after a failed pair: %v", err)
	}
	_ = local.Close()
	f, err := ReceiveInjectorStream(b)
	if err != nil {
		t.Fatal(err)
	}
	_ = f.Close()
}
