package proxy

import (
	"bytes"
	"encoding/json"
	"io"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/httpcanon"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// The tee (rulings E25, E26). Every inspected exchange is copied into a
// bounded queue that one goroutine drains. That goroutine sends the capture
// records and feeds the model decoders. The traffic never waits for it and
// never fails because of it: a full queue drops the rest of a part and marks
// it cut, and a panic is recovered.
const (
	// CapturePartBytes is the most of one part (headers, or a body) kept.
	CapturePartBytes = 1 << 20
	// CaptureRunBytes is the most captured in a run. Over it capture stops.
	CaptureRunBytes = 256 << 20
	// CaptureChunkBytes is the size of one capture record's data. It is
	// below the wire limit so a run of parts shares the frame budget evenly.
	CaptureChunkBytes = 64 << 10
	// TapQueueItems and TapQueueBytes bound the data items that wait for
	// the drain goroutine. Control items (heads, ends, flushes) are few and
	// small and always get in.
	TapQueueItems = 4096
	TapQueueBytes = 16 << 20
	// TapFinishWait bounds the wait of an exchange's end for its capture
	// records to be sent, so that they come before the exchange record.
	TapFinishWait = 5 * time.Second
)

// Capture parts, as indexes.
const (
	partReqHeaders = iota
	partReqBody
	partRespHeaders
	partRespBody
	numParts
)

var partNames = [numParts]string{
	wire.CapturePartRequestHeaders, wire.CapturePartRequestBody,
	wire.CapturePartResponseHeaders, wire.CapturePartResponseBody,
}

// redactedHeaders hold a credential or a session. Their values never leave
// the proxy (ruling E25). av-proxy sees only the run's placeholder in a
// request, since the injector swaps in the real credential on its side of
// the stream, but an answer or a guest may carry any value.
var redactedHeaders = map[string]bool{
	"authorization": true, "proxy-authorization": true, "x-api-key": true, "cookie": true, "set-cookie": true,
	"x-auth-token": true, "x-amz-security-token": true,
}

// redactedHeader reports whether the value of a header is kept out of the
// capture: the fixed names, and any name that ends in -api-key, -token,
// -secret or -auth, in any case. Values a guest sends under other names stay
// as sent.
func redactedHeader(name string) bool {
	n := strings.ToLower(name)
	if redactedHeaders[n] {
		return true
	}
	for _, suffix := range []string{"-api-key", "-token", "-secret", "-auth"} {
		if strings.HasSuffix(n, suffix) {
			return true
		}
	}
	return false
}

const redactedValue = "[redacted]"

// headersJSON returns the headers as a JSON array of [name, value] pairs in
// the order seen, with the credential values replaced.
func headersJSON(h httpcanon.Header) []byte {
	var b bytes.Buffer
	b.WriteByte('[')
	for i, f := range h {
		if i > 0 {
			b.WriteByte(',')
		}
		v := f.Value
		if redactedHeader(f.Name) {
			v = redactedValue
		}
		pair, _ := json.Marshal([2]string{f.Name, v})
		b.Write(pair)
	}
	b.WriteByte(']')
	return b.Bytes()
}

type itemKind uint8

const (
	itemBegin itemKind = iota // create the decoder call
	itemData                  // bytes of a body
	itemEnd                   // a body ended
	itemPart                  // a whole part (headers)
	itemHead                  // the answer's head, for the decoder
	itemFn                    // run a function in the drain goroutine
)

type tapItem struct {
	kind     itemKind
	tap      *tap
	part     int
	data     []byte
	complete bool
	cut      bool // the part is cut: the capture says so
	gap      bool // the tee dropped bytes: the decoder says so
	at       time.Time
	info     decodeInfo
	status   int
	ctype    string
	encoded  bool
	fn       func()
}

// tapper is the tee of one run.
type tapper struct {
	s        *Server
	off      bool // capture and decoding are both off
	capture  bool
	decode   bool
	decoders decoderSet // by schema id
	keys     atomic.Uint64
	stopped  atomic.Bool // capture stopped for the run

	mu      sync.Mutex
	queue   []tapItem
	items   int
	qbytes  int64
	closed  bool
	running bool
	wake    chan struct{}
	done    chan struct{}

	captured int64 // drain goroutine only

	// Limits; tests lower them. A zero value means the constant.
	runLimit int64
	maxItems int
	// finishWait and stopWait replace TapFinishWait and StopGrace when set.
	finishWait time.Duration
	stopWait   time.Duration
	// fault, when set, is called at a stage ("feed" or "handle") so a test
	// can raise a panic there.
	fault func(stage string)
}

func (t *tapper) runBytes() int64 {
	if t.runLimit > 0 {
		return t.runLimit
	}
	return CaptureRunBytes
}

func (t *tapper) itemLimit() int {
	if t.maxItems > 0 {
		return t.maxItems
	}
	return TapQueueItems
}

func newTapper(s *Server) *tapper {
	t := &tapper{
		s: s, capture: !s.cfg.DisableCapture, decode: !s.cfg.DisableDecoder,
		wake: make(chan struct{}, 1), done: make(chan struct{}),
	}
	t.off = !t.capture && !t.decode
	if t.decode {
		t.decoders = newDecoderSet(func(e wire.Event) { s.record(e) })
	}
	return t
}

func (t *tapper) start() {
	t.mu.Lock()
	t.running = true
	t.mu.Unlock()
	go t.drain()
}

// stop ends the drain goroutine after it has handled what is queued.
func (t *tapper) stop() {
	t.mu.Lock()
	running := t.running
	t.closed = true
	t.mu.Unlock()
	if !running {
		return
	}
	select {
	case t.wake <- struct{}{}:
	default:
	}
	// A drain that is blocked in a record write (the daemon does not read)
	// must not hold the shutdown: after the grace the queue is abandoned.
	wait := t.stopWait
	if wait <= 0 {
		wait = StopGrace
	}
	select {
	case <-t.done:
	case <-time.After(wait):
		t.s.log.Error("tap did not stop in time; its queue is abandoned")
	}
}

// put adds an item. A data item is refused when the queue is full; any other
// item always gets in. It reports whether the item was queued.
func (t *tapper) put(it tapItem) bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.closed || !t.running {
		return false
	}
	if it.kind == itemData || it.kind == itemPart {
		// Every item that carries bytes counts against the same bound.
		if t.items >= t.itemLimit() || t.qbytes+int64(len(it.data)) > TapQueueBytes {
			return false
		}
		t.items++
		t.qbytes += int64(len(it.data))
	}
	t.queue = append(t.queue, it)
	select {
	case t.wake <- struct{}{}:
	default:
	}
	return true
}

func (t *tapper) drain() {
	defer close(t.done)
	for {
		t.mu.Lock()
		batch := t.queue
		t.queue = nil
		closed := t.closed
		t.mu.Unlock()
		if len(batch) == 0 {
			if closed {
				return
			}
			<-t.wake
			continue
		}
		for i := range batch {
			t.handle(batch[i])
			batch[i] = tapItem{}
		}
	}
}

// handle runs one item. A panic is recovered: the exchange it belongs to
// loses its capture and decoding, nothing else.
func (t *tapper) handle(it tapItem) {
	if it.kind == itemData || it.kind == itemPart {
		t.mu.Lock()
		t.items--
		t.qbytes -= int64(len(it.data))
		t.mu.Unlock()
	}
	defer func() {
		if r := recover(); r != nil {
			t.s.log.Error("tap fault recovered", "panic", true)
			if it.tap != nil {
				it.tap.dead = true
			}
			if it.kind == itemFn && it.fn != nil {
				// the waiter must not hang
				func() { defer func() { _ = recover() }(); it.fn() }()
			}
		}
	}()
	tp := it.tap
	if it.kind == itemFn {
		it.fn()
		return
	}
	if t.fault != nil {
		t.fault("handle")
	}
	if tp == nil || tp.dead || tp.closed || tp.abandoned.Load() {
		return
	}
	switch it.kind {
	case itemBegin:
		if tp.decode {
			tp.call = tp.dec.Begin(it.info, it.at)
		}
	case itemData:
		t.capData(tp, it.part, it.data)
		if tp.call != nil {
			if it.part == partReqBody {
				tp.call.RequestData(it.data, it.at)
			} else {
				tp.call.ResponseData(it.data, it.at)
			}
		}
	case itemEnd:
		t.capEnd(tp, it.part, it.cut)
		if tp.call != nil {
			if it.part == partReqBody {
				if it.gap {
					tp.call.Gap(true, it.at)
				} else {
					tp.call.RequestEnd(it.complete, it.at)
				}
			} else {
				if it.gap {
					tp.call.Gap(false, it.at)
				} else {
					tp.call.ResponseEnd(it.complete, it.at)
				}
			}
		}
	case itemPart:
		t.capData(tp, it.part, it.data)
		t.capEnd(tp, it.part, it.cut)
	case itemHead:
		if tp.call != nil {
			tp.call.ResponseHead(it.status, it.ctype, it.encoded, it.at)
		}
	}
}

// ---------------------------------------------------------------------
// capture records, in the drain goroutine

type partState struct {
	buf        []byte
	seq        int
	kept       int
	cut        bool
	terminated bool
}

func (t *tapper) capData(tp *tap, part int, data []byte) {
	if tp.key == 0 {
		return
	}
	ps := &tp.ps[part]
	if ps.terminated {
		return
	}
	if room := CapturePartBytes - ps.kept; len(data) > room {
		data = data[:room]
		ps.cut = true
	}
	ps.kept += len(data)
	ps.buf = append(ps.buf, data...)
	for len(ps.buf) >= CaptureChunkBytes && !ps.terminated {
		t.chunk(tp, part, ps.buf[:CaptureChunkBytes], false)
		ps.buf = ps.buf[CaptureChunkBytes:]
	}
}

func (t *tapper) capEnd(tp *tap, part int, cut bool) {
	if tp.key == 0 {
		return
	}
	ps := &tp.ps[part]
	if ps.terminated {
		return
	}
	if cut {
		ps.cut = true
	}
	t.chunk(tp, part, ps.buf, true)
	ps.buf = nil
}

// chunk sends one capture record. When the run's budget is out it stops
// capture for the run, says so once, and ends the part with a cut mark.
func (t *tapper) chunk(tp *tap, part int, data []byte, last bool) {
	ps := &tp.ps[part]
	if t.stopped.Load() || t.captured+int64(len(data)) > t.runBytes() {
		if t.stopped.CompareAndSwap(false, true) {
			t.s.record(wire.Event{
				Ts: t.s.micros(), Kind: wire.EventKindSystem, Origin: wire.EventOriginResponse, Status: wire.EventStatusOK,
				Summary: "Capture stopped: the run reached its limit",
				Attrs:   wire.Attrs{Strings: map[string]string{"note": "capture-stopped"}},
			})
		}
		data, last, ps.cut = nil, true, true
	}
	t.captured += int64(len(data))
	t.s.record(wire.Capture{
		Exchange: tp.key, Part: partNames[part], Seq: ps.seq, Data: append([]byte(nil), data...), Last: last, Cut: last && ps.cut,
	})
	ps.seq++
	if last {
		ps.terminated = true
	}
}

// ---------------------------------------------------------------------
// one exchange

type tap struct {
	t      *tapper
	key    uint64
	decode bool
	dec    decoder // set with decode
	now    func() time.Time

	// drain goroutine only
	ps     [numParts]partState
	call   decodeCall
	dead   bool
	closed bool

	mu      sync.Mutex
	fed     [numParts]int
	started [numParts]bool
	ended   [numParts]bool
	dropped [numParts]bool
	over    [numParts]bool
	fin     atomic.Bool
	// abandoned is set when the exchange record went out without waiting
	// any longer; the drain then skips what is left of the exchange.
	abandoned atomic.Bool
}

// begin makes the tap of an exchange that is about to be forwarded, or nil
// when nothing is to be copied. Only an exchange the record check takes is
// captured, so that its capture records are never orphans.
func (t *tapper) begin(ex *exchange) *tap {
	if t.off || !recordableHost(ex.rec.Host) {
		return nil
	}
	req := ex.req
	tp := &tap{t: t, now: t.s.cfg.Now}
	if t.capture && !t.stopped.Load() {
		tp.key = t.keys.Add(1)
	}
	// A WebSocket is never decoded: its frames pass no schema check.
	if t.decode && req.WebSocket == nil {
		if d := t.decoders.pick(ex.d.Schema, ex.rec.Host, req.Method, req.Path); d != nil {
			tp.decode, tp.dec = true, d
		}
	}
	if tp.key == 0 && !tp.decode {
		return nil
	}
	at := tp.now()
	var info decodeInfo
	if tp.decode {
		info = decodeInfo{ContentLength: req.ContentLength, Encoded: encodedBody(req.Header),
			Header: append(httpcanon.Header(nil), req.Header...)}
		if req.ContentLength == httpcanon.UnknownLength {
			info.ContentLength = -1
		}
	}
	t.put(tapItem{kind: itemBegin, tap: tp, info: info, at: at})
	if tp.key != 0 {
		tp.headers(partReqHeaders, req.Header)
	}
	return tp
}

// headers captures a header list as one whole part.
func (tp *tap) headers(part int, h httpcanon.Header) {
	if tp.key == 0 {
		return
	}
	defer tp.recoverFeed()
	data := headersJSON(h)
	cut := false
	if len(data) > CapturePartBytes {
		data, cut = data[:CapturePartBytes], true
	}
	if !tp.t.put(tapItem{kind: itemPart, tap: tp, part: part, data: data, cut: cut}) {
		// Not captured: a missing part says so.
		tp.mu.Lock()
		tp.dropped[part] = true
		tp.mu.Unlock()
	}
}

func (tp *tap) recoverFeed() {
	if r := recover(); r != nil {
		tp.t.s.log.Error("tap fault recovered", "panic", true)
		tp.mu.Lock()
		for i := range tp.dropped {
			tp.dropped[i] = true
		}
		tp.mu.Unlock()
	}
}

// limit is the most bytes of a body part the feeder queues.
func (tp *tap) limit(part int) int {
	if !tp.decode {
		return CapturePartBytes
	}
	if part == partReqBody {
		return tp.dec.MaxRequestBytes() + 1
	}
	return tp.dec.MaxResponseBytes() + 1
}

// feed copies bytes of a body into the queue. It never blocks. When the
// queue is full it drops this and every later byte of the part and marks the
// part dropped.
func (tp *tap) feed(part int, p []byte) {
	defer tp.recoverFeed()
	if tp.t.fault != nil {
		tp.t.fault("feed")
	}
	if len(p) == 0 {
		return
	}
	tp.mu.Lock()
	if tp.dropped[part] || tp.over[part] {
		tp.mu.Unlock()
		return
	}
	if room := tp.limit(part) - tp.fed[part]; len(p) > room {
		p = p[:room]
		tp.over[part] = true
	}
	tp.fed[part] += len(p)
	tp.mu.Unlock()
	if len(p) == 0 {
		return
	}
	if !tp.t.put(tapItem{kind: itemData, tap: tp, part: part, data: append([]byte(nil), p...), at: tp.now()}) {
		tp.mu.Lock()
		tp.dropped[part] = true
		tp.mu.Unlock()
	}
}

// end says a body part ended. Only the first call of a part counts.
func (tp *tap) end(part int, complete bool) {
	defer tp.recoverFeed()
	tp.mu.Lock()
	if tp.ended[part] || !tp.started[part] {
		tp.mu.Unlock()
		return
	}
	tp.ended[part] = true
	dropped, over := tp.dropped[part], tp.over[part]
	tp.mu.Unlock()
	// A part over the capture limit is cut. A part over the decoder's limit
	// is judged by the decoder, which got one byte more than it takes.
	tp.t.put(tapItem{kind: itemEnd, tap: tp, part: part, complete: complete, cut: dropped || over, gap: dropped, at: tp.now()})
}

// markStarted notes that a body part is open.
func (tp *tap) markStarted(part int) {
	tp.mu.Lock()
	tp.started[part] = true
	tp.mu.Unlock()
}

// reader wraps a body so that the bytes read are copied to the tee. known is
// the declared length of the body, or a negative number. A writer that reads
// exactly that many bytes never sees the end of the stream, so the tee takes
// the last declared byte as the end.
func (tp *tap) reader(r io.Reader, part int, known int64) io.Reader {
	if r == nil {
		return nil
	}
	tp.markStarted(part)
	if known == 0 {
		tp.end(part, true)
	}
	return &teeReader{r: r, tp: tp, part: part, known: known}
}

type teeReader struct {
	r     io.Reader
	tp    *tap
	part  int
	known int64
	n     int64
}

func (t *teeReader) Read(p []byte) (int, error) {
	n, err := t.r.Read(p)
	t.observe(p[:n], err)
	return n, err
}

func (t *teeReader) observe(p []byte, err error) {
	defer t.tp.recoverFeed()
	t.tp.feed(t.part, p)
	t.n += int64(len(p))
	if err != nil {
		t.tp.end(t.part, err == io.EOF)
	} else if t.known >= 0 && t.n >= t.known {
		t.tp.end(t.part, true)
	}
}

// response copies the answer's head and wraps its body.
func (tp *tap) response(resp *httpcanon.Response) {
	defer tp.recoverFeed()
	tp.headers(partRespHeaders, resp.Header)
	if resp.WebSocket != nil {
		// A WebSocket upgrade is captured by its headers only.
		return
	}
	ct := ""
	if v := resp.Header.Values("content-type"); len(v) > 0 {
		ct = v[0]
	}
	tp.t.put(tapItem{kind: itemHead, tap: tp, status: resp.StatusCode, ctype: ct, encoded: encodedBody(resp.Header), at: tp.now()})
	tp.markStarted(partRespBody)
	if resp.NoBody || resp.Body == nil {
		tp.end(partRespBody, true)
		return
	}
	known := resp.ContentLength
	if known == httpcanon.UnknownLength {
		known = -1
	}
	resp.Body = tp.reader(resp.Body, partRespBody, known)
}

// finish ends the open parts and queues the closing of the exchange, at once
// and without waiting. The returned function waits, for a bounded time, until
// the drain goroutine has sent every record of the exchange; the exchange
// record is written after it returns. The caller runs it off the traffic's
// path.
func (tp *tap) finish() (wait func()) {
	if !tp.fin.CompareAndSwap(false, true) {
		return func() {}
	}
	defer tp.recoverFeed()
	tp.end(partReqBody, false)
	tp.end(partRespBody, false)
	done := make(chan struct{})
	queued := tp.t.put(tapItem{kind: itemFn, tap: tp, fn: func() {
		if tp.call != nil {
			tp.call.Close()
		}
		tp.closed = true
		close(done)
	}})
	if !queued {
		return func() {}
	}
	return func() {
		wait := tp.t.finishWait
		if wait <= 0 {
			wait = TapFinishWait
		}
		select {
		case <-done:
		case <-time.After(wait):
			tp.abandoned.Store(true)
			// The records of this exchange may now come after its own
			// record; the drain goroutine drops what is left of it.
			tp.mu.Lock()
			tp.dropped = [numParts]bool{true, true, true, true}
			tp.mu.Unlock()
		}
	}
}

// release frees the decoder's hold on an exchange that ended with no record
// of its own. It never waits.
func (tp *tap) release() {
	if !tp.fin.CompareAndSwap(false, true) {
		return
	}
	tp.t.put(tapItem{kind: itemFn, tap: tp, fn: func() {
		if tp.call != nil {
			tp.call.Close()
		}
		tp.closed = true
	}})
}
