package proxy

import (
	"bufio"
	"crypto/sha512"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"hash"
	"io"
	"net"
	"net/http"
	"runtime"
	"runtime/metrics"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// Tests: every body is captured in full, a full queue
// makes the exchange wait, and the queue's bound keeps a body of any size out
// of the proxy's memory.

// digestSink takes the record frames in place of the harness buffer. It
// hashes capture records as they come, so a body of hundreds of MiB is never
// kept by the test, and passes every other record on.
type digestSink struct {
	next  io.Writer
	delay time.Duration // a slow reader: each capture write waits this long

	mu    sync.Mutex
	gate  chan struct{}
	parts map[string]*sinkPart
	errs  []string
}

type sinkPart struct {
	sum    hash.Hash
	size   uint64
	seq    uint64
	last   bool
	cut    bool
	wSize  uint64
	wSHA   string
	chunks int
}

func newDigestSink(delay time.Duration) (*digestSink, func(*Config)) {
	d := &digestSink{delay: delay, parts: map[string]*sinkPart{}}
	return d, func(c *Config) { d.next = c.Records; c.Records = d }
}

func (d *digestSink) block() (release func()) {
	g := make(chan struct{})
	d.mu.Lock()
	d.gate = g
	d.mu.Unlock()
	var once sync.Once
	return func() { once.Do(func() { close(g) }) }
}

func (d *digestSink) Write(p []byte) (int, error) {
	if len(p) < 4 || int(binary.BigEndian.Uint32(p)) != len(p)-4 {
		return d.next.Write(p)
	}
	m, err := wire.DecodeRecord(p[4:])
	c, ok := m.(wire.Capture)
	if err != nil || !ok {
		return d.next.Write(p)
	}
	d.mu.Lock()
	g := d.gate
	d.mu.Unlock()
	if g != nil {
		<-g
	}
	if d.delay > 0 {
		time.Sleep(d.delay)
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	key := fmt.Sprintf("%d/%s", c.Exchange, c.Part)
	sp := d.parts[key]
	if sp == nil {
		sp = &sinkPart{sum: sha512.New384()}
		d.parts[key] = sp
	}
	if sp.last {
		d.errs = append(d.errs, key+": chunk after the last")
	}
	if c.Seq != sp.seq {
		d.errs = append(d.errs, fmt.Sprintf("%s: seq %d, want %d", key, c.Seq, sp.seq))
	}
	if len(c.Data) > CaptureChunkBytes {
		d.errs = append(d.errs, fmt.Sprintf("%s: chunk of %d bytes", key, len(c.Data)))
	}
	sp.seq++
	sp.chunks++
	sp.sum.Write(c.Data)
	sp.size += uint64(len(c.Data))
	if c.Last {
		sp.last, sp.cut, sp.wSize, sp.wSHA = true, c.Cut, c.Size, c.SHA384
	}
	return len(p), nil
}

func (d *digestSink) part(t *testing.T, key uint64, name string) *sinkPart {
	t.Helper()
	d.mu.Lock()
	defer d.mu.Unlock()
	for _, e := range d.errs {
		t.Error(e)
	}
	return d.parts[fmt.Sprintf("%d/%s", key, name)]
}

// patternReader yields n bytes of a pattern that differs in every MiB, and
// hashes what it yields.
type patternReader struct {
	n, off int64
	sum    hash.Hash
}

func (r *patternReader) Read(p []byte) (int, error) {
	if r.off >= r.n {
		return 0, io.EOF
	}
	if int64(len(p)) > r.n-r.off {
		p = p[:r.n-r.off]
	}
	for i := range p {
		o := r.off + int64(i)
		p[i] = byte(o) ^ byte(o>>20) ^ byte(o>>13)
	}
	r.off += int64(len(p))
	r.sum.Write(p)
	return len(p), nil
}

// streamAnswer answers with n bytes of the pattern, written as they are made.
// The digest of what was sent is put on sent.
func streamAnswer(n int64, sent chan<- string) func(c net.Conn, req *http.Request, b []byte) {
	return func(c net.Conn, _ *http.Request, _ []byte) {
		_, _ = io.WriteString(c, "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: "+fmt.Sprint(n)+"\r\n\r\n")
		pr := &patternReader{n: n, sum: sha512.New384()}
		_, _ = io.CopyBuffer(c, pr, make([]byte, 256<<10))
		sent <- hex.EncodeToString(pr.sum.Sum(nil))
	}
}

// liveHeap returns what the last collection found reachable. HeapAlloc would
// add the garbage made since, which on a busy machine is most of it.
func liveHeap() uint64 {
	runtime.GC()
	live := []metrics.Sample{{Name: "/gc/heap/live:bytes"}}
	metrics.Read(live)
	return live[0].Value.Uint64()
}

// heapWatch samples the live heap until stopped and returns the peak.
func heapWatch(every time.Duration) (stop func() uint64) {
	var peak atomic.Uint64
	done := make(chan struct{})
	finished := make(chan struct{})
	go func() {
		defer close(finished)
		for {
			if h := liveHeap(); h > peak.Load() {
				peak.Store(h)
			}
			select {
			case <-done:
				return
			case <-time.After(every):
			}
		}
	}()
	return func() uint64 { close(done); <-finished; return peak.Load() }
}

// guestGet sends one GET and reads the answer's body into a hash as it
// comes, counting the bytes in got. It returns the body's digest.
func guestGet(t *testing.T, h *harness, got *atomic.Int64) (digest <-chan string, id uint64) {
	t.Helper()
	c, id := h.dial("api.example.com", 443)
	tc, err := h.tlsClient(c, "api.example.com")
	if err != nil {
		t.Fatalf("handshake: %v", err)
	}
	_ = tc.SetDeadline(time.Time{})
	out := make(chan string, 1)
	go func() {
		defer func() { _ = tc.Close() }()
		if _, err := io.WriteString(tc, "GET /v1/big HTTP/1.1\r\nHost: api.example.com\r\n\r\n"); err != nil {
			out <- "write: " + err.Error()
			return
		}
		resp, err := http.ReadResponse(bufio.NewReader(tc), nil)
		if err != nil {
			out <- "read: " + err.Error()
			return
		}
		sum := sha512.New384()
		buf := make([]byte, 256<<10)
		for {
			n, err := resp.Body.Read(buf)
			sum.Write(buf[:n])
			got.Add(int64(n))
			if err != nil {
				break
			}
		}
		out <- hex.EncodeToString(sum.Sum(nil))
	}()
	return out, id
}

func checkWholePart(t *testing.T, sp *sinkPart, size int64, digest string) {
	t.Helper()
	if sp == nil || !sp.last {
		t.Fatalf("the part did not end: %+v", sp)
	}
	if sp.cut {
		t.Error("the part is marked cut")
	}
	if sp.size != uint64(size) || sp.wSize != uint64(size) {
		t.Errorf("captured %d bytes, the last chunk says %d, want %d", sp.size, sp.wSize, size)
	}
	if got := hex.EncodeToString(sp.sum.Sum(nil)); got != digest || sp.wSHA != digest {
		t.Errorf("digest of the chunks %s, of the last chunk %s, want %s", got, sp.wSHA, digest)
	}
	if want := uint64((size + CaptureChunkBytes - 1) / CaptureChunkBytes); uint64(sp.chunks) < want {
		t.Errorf("%d chunks, want at least %d", sp.chunks, want)
	}
}

// A 300 MiB body, over every former limit (1 MiB a part, 256 MiB a run),
// arrives whole with the right digest, and the proxy does not hold it: the live
// heap stays under half of it. What is made while a collection runs counts as
// live, on a busy machine up to 80 MiB, for a body of 1200 MiB just the same.
func TestFullBodyOf300MiBIsCapturedWhole(t *testing.T) {
	if testing.Short() {
		t.Skip("streams 300 MiB")
	}
	const size = 300 << 20
	sink, opt := newDigestSink(0)
	h := newHarness(t, allowlist(rule("api", "api.example.com")), opt)
	waitRunning(t, h)
	sent := make(chan string, 1)
	h.script(streamAnswer(size, sent))
	base := liveHeap()
	stopWatch := heapWatch(100 * time.Millisecond)
	var got atomic.Int64
	digest, id := guestGet(t, h, &got)
	guestSum := <-digest
	peak := stopWatch()
	want := <-sent
	if guestSum != want || got.Load() != size {
		t.Fatalf("the guest got %d bytes (%s), want %d (%s)", got.Load(), guestSum, size, want)
	}
	h.connectionRecord(id)
	xs := h.exchanges()
	if len(xs) != 1 || xs[0].CaptureKey == 0 || xs[0].BytesDown != size {
		t.Fatalf("exchanges %+v", xs)
	}
	checkWholePart(t, sink.part(t, xs[0].CaptureKey, wire.CapturePartResponseBody), size, want)
	if peak > base && peak-base > size/2 {
		t.Errorf("live heap rose %d MiB above its start", (peak-base)>>20)
	}
}

// Security negative: a reader that does not read (the daemon stuck) cannot
// make the proxy hold a body larger than any former limit in memory. The
// exchange waits at the queue's bound; once the reader reads, nothing is lost.
func TestStuckReaderBoundsMemoryAndLosesNothing(t *testing.T) {
	if testing.Short() {
		t.Skip("streams 300 MiB")
	}
	const size = 300 << 20
	sink, opt := newDigestSink(0)
	h := newHarness(t, allowlist(rule("api", "api.example.com")), opt)
	waitRunning(t, h)
	sent := make(chan string, 1)
	h.script(streamAnswer(size, sent))
	release := sink.block()
	defer release()
	base := liveHeap()
	var got atomic.Int64
	digest, id := guestGet(t, h, &got)

	// Wait until the guest makes no progress: the exchange waits for room.
	last := int64(-1)
	for deadline := time.Now().Add(30 * time.Second); ; time.Sleep(300 * time.Millisecond) {
		n := got.Load()
		if n == last {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("the guest kept reading (%d bytes) while the reader was stuck", n)
		}
		last = n
	}
	if last >= size {
		t.Fatalf("the whole body (%d bytes) passed while the reader was stuck", last)
	}
	h.srv.tap.mu.Lock()
	queued := h.srv.tap.qbytes
	h.srv.tap.mu.Unlock()
	if queued > TapQueueBytes {
		t.Errorf("%d bytes queued over a bound of %d", queued, TapQueueBytes)
	}
	if held := liveHeap(); held > base && held-base > 64<<20 {
		t.Errorf("the proxy holds %d MiB while the reader is stuck", (held-base)>>20)
	}

	release()
	guestSum := <-digest
	want := <-sent
	if guestSum != want || got.Load() != size {
		t.Fatalf("the guest got %d bytes, want %d", got.Load(), size)
	}
	h.connectionRecord(id)
	xs := h.exchanges()
	if len(xs) != 1 || xs[0].CaptureKey == 0 {
		t.Fatalf("exchanges %+v", xs)
	}
	checkWholePart(t, sink.part(t, xs[0].CaptureKey, wire.CapturePartResponseBody), size, want)
}

// A slow reader with a small queue makes the exchange wait and loses
// nothing.
func TestSlowReaderMakesTheExchangeWait(t *testing.T) {
	const size = 4 << 20
	sink, opt := newDigestSink(time.Millisecond)
	h := newHarness(t, allowlist(rule("api", "api.example.com")), opt)
	waitRunning(t, h)
	h.srv.tap.maxBytes = 2 * CaptureChunkBytes
	h.srv.tap.maxItems = 2
	sent := make(chan string, 1)
	h.script(streamAnswer(size, sent))
	var got atomic.Int64
	digest, id := guestGet(t, h, &got)
	guestSum := <-digest
	want := <-sent
	if guestSum != want {
		t.Fatalf("the guest got other bytes")
	}
	h.connectionRecord(id)
	xs := h.exchanges()
	if len(xs) != 1 || xs[0].CaptureKey == 0 {
		t.Fatalf("exchanges %+v", xs)
	}
	checkWholePart(t, sink.part(t, xs[0].CaptureKey, wire.CapturePartResponseBody), size, want)
	if n := notesOf(h.events(), "gap"); len(n) != 0 {
		t.Errorf("a gap was marked: %s", kindList(h.events()))
	}
}

// A feeder that waits for room gives up when the tee stops, so a stop never
// hangs on a full queue.
func TestWaitingFeederLeavesOnStop(t *testing.T) {
	h := newHarness(t, allowlist(rule("api", "api.example.com")))
	waitRunning(t, h)
	h.srv.tap.stopWait = 100 * time.Millisecond
	h.srv.tap.maxItems = 1
	release := h.records.block()
	defer release()
	tp := &tap{t: h.srv.tap, key: 9, now: time.Now}
	tp.markStarted(partReqBody)
	done := make(chan struct{})
	go func() {
		// A full chunk makes the drain write a record, where it sticks.
		chunk := make([]byte, CaptureChunkBytes)
		for i := 0; i < 4; i++ {
			tp.feed(partReqBody, chunk)
		}
		tp.end(partReqBody, true)
		close(done)
	}()
	time.Sleep(100 * time.Millisecond)
	h.srv.tap.stop()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("the feeder still waits after the stop")
	}
	tp.mu.Lock()
	dropped := tp.dropped[partReqBody]
	tp.mu.Unlock()
	if !dropped {
		t.Error("the part lost bytes but is not marked dropped")
	}
	// The loss reaches the daemon: once the reader reads, the part ends
	// with a last chunk marked cut.
	release()
	select {
	case <-h.srv.tap.done:
	case <-time.After(5 * time.Second):
		t.Fatal("the drain did not end")
	}
	p := h.assemble()[9][wire.CapturePartRequestBody]
	if p == nil || !p.last || !p.cut {
		t.Fatalf("the part did not end marked cut: %+v", p)
	}
	if sum := sha512.Sum384(p.data); p.size != uint64(len(p.data)) || p.sha != hex.EncodeToString(sum[:]) {
		t.Errorf("size %d digest %s do not match the %d bytes sent", p.size, p.sha, len(p.data))
	}
}

// After the drain goroutine has ended, an exchange that still finishes ends
// its open parts with a last chunk marked cut instead of leaving them open.
func TestFinishAfterTheDrainMarksPartsCut(t *testing.T) {
	h := newHarness(t, allowlist(rule("api", "api.example.com")))
	waitRunning(t, h)
	tp := &tap{t: h.srv.tap, key: 11, now: time.Now}
	tp.markStarted(partRespBody)
	tp.feed(partRespBody, []byte("abc"))
	h.srv.tap.stop()
	<-h.srv.tap.done
	tp.finish()()
	p := h.assemble()[11][wire.CapturePartResponseBody]
	if p == nil || !p.last || !p.cut {
		t.Fatalf("the open part did not end marked cut: %+v", p)
	}
}

// An exchange that is given up (a late HTTP/2 handler) still ends every part it
// began with a last chunk marked cut, so the daemon writes the loss.
func TestGivenUpExchangeEndsItsPartsCut(t *testing.T) {
	h := newHarness(t, allowlist(rule("api", "api.example.com")))
	waitRunning(t, h)
	release := h.records.block()
	defer release()
	tp := &tap{t: h.srv.tap, key: 21, now: time.Now}
	tp.headers(partReqHeaders, nil)
	tp.markStarted(partRespBody)
	tp.feed(partRespBody, []byte("half of the answer"))
	tp.finish() // queues the ends and the closing
	tp.abandoned.Store(true)
	release()
	waitDrained(t, h)
	parts := h.assemble()[21]
	for _, name := range []string{wire.CapturePartRequestHeaders, wire.CapturePartResponseBody} {
		if p := parts[name]; p == nil || !p.last {
			t.Errorf("part %s did not end: %+v", name, p)
		}
	}
	if p := parts[wire.CapturePartResponseBody]; p != nil && !p.cut {
		t.Error("the given-up body is not marked cut")
	}
}

// A header part that cannot be queued (the tee closed while the drain runs)
// still ends, marked cut.
func TestUnqueuedHeadersEndCut(t *testing.T) {
	h := newHarness(t, allowlist(rule("api", "api.example.com")))
	waitRunning(t, h)
	h.srv.tap.stopWait = 50 * time.Millisecond
	release := h.records.block()
	defer release()
	tp := &tap{t: h.srv.tap, key: 22, now: time.Now}
	tp.headers(partReqHeaders, nil) // in flight, blocked
	time.Sleep(50 * time.Millisecond)
	h.srv.tap.stop() // closes the tee; the drain still runs
	tp.headers(partRespHeaders, nil)
	release()
	waitDrained(t, h)
	p := h.assemble()[22][wire.CapturePartResponseHeaders]
	if p == nil || !p.last || !p.cut {
		t.Fatalf("the unqueued header part did not end marked cut: %+v", p)
	}
}

func waitDrained(t *testing.T, h *harness) {
	t.Helper()
	h.srv.tap.stop()
	select {
	case <-h.srv.tap.done:
	case <-time.After(5 * time.Second):
		t.Fatal("the drain did not end")
	}
}
