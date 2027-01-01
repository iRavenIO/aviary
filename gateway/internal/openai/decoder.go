package openai

import (
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"hash"
	"io"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/iRavenIO/aviary/gateway/internal/streamread"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// jsonLimits are the bounds of the lexer for Responses traffic.
var jsonLimits = streamread.Limits{MaxDepth: MaxDepth, MaxObjectKeys: MaxObjectKeys, MaxKeyBytes: MaxKeyBytes}

func newLexer(data []byte) *streamread.Lexer { return streamread.NewLexer(data, jsonLimits) }

// Adapter is the decoder as av-proxy's dispatch sees it. It reads no request
// header: nothing of the request head but its length and encoding reaches
// the decoder, so no credential can reach an event.
type Adapter struct {
	D *Decoder
}

// NewAdapter returns the adapter of a new run decoder.
func NewAdapter(emit func(wire.Event)) Adapter { return Adapter{D: New(emit)} }

// Matches reports whether an exchange is a Responses call.
func (Adapter) Matches(host, method, path string) bool { return Matches(host, method, path) }

// MaxRequestBytes is the most of a request body the decoder takes.
func (Adapter) MaxRequestBytes() int { return MaxRequestBytes }

// MaxResponseBytes is the most of an answer the decoder takes.
func (Adapter) MaxResponseBytes() int { return MaxResponseBytes }

// Start starts a call from the request head: the declared body length (-1
// when unknown) and whether the body has a content-encoding.
func (a Adapter) Start(contentLength int64, coding string, encoded bool, at time.Time) *Call {
	return a.D.Begin(contentLength, coding, encoded, at)
}

// Decoder is the state of one run: the threads, the chain hashes of the
// input items already decoded, and the tool calls that wait for a result.
// All of it is bounded. A Decoder is safe for use by several goroutines.
type Decoder struct {
	mu      sync.Mutex
	emit    func(wire.Event)
	threads map[string]*thread
	tick    uint64
	seen    map[digest]struct{}
	gapSent bool
	openReq int // open calls read from requests; they have a bound of their own
	open    map[string]openCall
	used    int64
	invalid int
}

type thread struct {
	id     string
	hashes []digest
	turn   int64
	side   bool
	last   uint64
}

type openCall struct {
	name string
	at   time.Time
	req  bool // read from a request, not from an answer
}

// New returns a Decoder that hands each event to emit. emit is called with
// the lock held: it must not call back into the decoder and should not block.
func New(emit func(wire.Event)) *Decoder {
	return &Decoder{
		emit: emit, threads: map[string]*thread{}, seen: map[digest]struct{}{}, open: map[string]openCall{},
	}
}

// Invalid is the number of events the decoder dropped because they failed
// their own record check. It is a fault of the decoder; tests expect zero.
func (d *Decoder) Invalid() int {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.invalid
}

type respMode uint8

const (
	respNone respMode = iota
	respSSE
	respJSON
	respError
	respSkip
)

// Call is one request and its answer.
type Call struct {
	d      *Decoder
	start  time.Time
	coding string // the content-encoding of the request body, or ""
	held   int64
	closed bool
	off    bool // nothing more is decoded
	unrec  bool // the unrecognized note was sent
	events int

	// request
	req     []byte
	reqDone bool

	th       *thread
	threadID string
	side     bool

	// answer
	status    int
	mode      respMode
	body      []byte // a whole JSON answer, or an error answer
	respBytes int
	model     string
	usage     usage
	stop      string
	done      bool

	// server-sent events
	sse       streamread.SSE
	sseEvents int
	parts     map[partKey]*part
}

// Begin starts a call. at is the time of the request.
func (d *Decoder) Begin(contentLength int64, coding string, encoded bool, at time.Time) *Call {
	c := &Call{d: d, start: at, coding: coding}
	d.mu.Lock()
	defer d.mu.Unlock()
	switch {
	case encoded:
		c.fail(wire.EventOriginRequest, "the request body has a content-encoding", at)
	case contentLength > MaxRequestBytes:
		c.fail(wire.EventOriginRequest, "the request body is longer than the limit", at)
	}
	return c
}

// Close frees what the call holds. It is safe to call twice.
func (c *Call) Close() {
	c.d.mu.Lock()
	defer c.d.mu.Unlock()
	c.off = true
	if c.closed {
		return
	}
	c.closed = true
	c.d.used -= c.held
	c.held = 0
	c.req, c.body, c.parts = nil, nil, nil
	c.sse.Reset()
}

// RequestData gives the next bytes of the request body.
func (c *Call) RequestData(p []byte, at time.Time) {
	c.d.mu.Lock()
	defer c.d.mu.Unlock()
	if c.off || c.reqDone {
		return
	}
	if len(c.req)+len(p) > MaxRequestBytes {
		c.fail(wire.EventOriginRequest, "the request body is longer than the limit", at)
		c.drop(&c.req)
		return
	}
	if !c.appendHeld(&c.req, p) {
		c.gap(wire.EventOriginRequest, "the decoder holds too much data", at)
	}
}

// RequestEnd says the request body ended; complete is false when it ended
// with an error.
func (c *Call) RequestEnd(complete bool, at time.Time) {
	c.d.mu.Lock()
	defer c.d.mu.Unlock()
	if c.off || c.reqDone {
		return
	}
	c.reqDone = true
	if !complete {
		c.fail(wire.EventOriginRequest, "the request body ended early", at)
		return
	}
	if c.openRequest(at) {
		c.decodeRequest(at)
	}
	c.drop(&c.req)
}

// openRequest puts the opened body in the place of a compressed one.
func (c *Call) openRequest(at time.Time) bool {
	if c.coding == "" {
		return true
	}
	sent := c.req
	c.req = nil
	defer c.drop(&sent)
	r, piece := streamread.Open(c.coding, sent), make([]byte, 32<<10)
	for {
		n, err := r.Read(piece)
		if len(c.req)+n > MaxRequestBytes {
			c.fail(wire.EventOriginRequest, "the opened request body is longer than the limit", at)
			return false
		}
		if !c.appendHeld(&c.req, piece[:n]) {
			c.gap(wire.EventOriginRequest, "the decoder holds too much data", at)
			return false
		}
		if errors.Is(err, io.EOF) {
			return true
		}
		if err != nil {
			c.fail(wire.EventOriginRequest, "the request body has the content-encoding "+c.coding+", and "+err.Error(), at)
			return false
		}
	}
}

// Gap says the tee dropped bytes of the request or the answer. The call
// stops and one gap note is sent.
func (c *Call) Gap(request bool, at time.Time) {
	c.d.mu.Lock()
	defer c.d.mu.Unlock()
	if c.off {
		return
	}
	origin := wire.EventOriginResponse
	if request {
		origin = wire.EventOriginRequest
	}
	c.gap(origin, "the decoder fell behind and missed part of the traffic", at)
}

// ResponseHead gives the head of the answer. contentType is the value of the
// content-type header; encoded is true when it has a content-encoding.
func (c *Call) ResponseHead(status int, contentType string, encoded bool, at time.Time) {
	c.d.mu.Lock()
	defer c.d.mu.Unlock()
	if c.off || c.mode != respNone {
		return
	}
	c.status = status
	media := strings.ToLower(strings.TrimSpace(strings.SplitN(contentType, ";", 2)[0]))
	switch {
	case status < 200 || status > 299:
		if encoded {
			c.modelError(nil, at)
			c.mode = respSkip
			return
		}
		c.mode = respError
	case encoded:
		c.fail(wire.EventOriginResponse, "the answer has a content-encoding", at)
	case media == "text/event-stream":
		c.mode = respSSE
		c.sse = streamread.SSE{MaxLine: MaxLineBytes}
		c.parts = map[partKey]*part{}
	case media == "application/json":
		c.mode = respJSON
	default:
		c.fail(wire.EventOriginResponse, "the answer is neither server-sent events nor JSON", at)
	}
}

// ResponseData gives the next bytes of the answer body.
func (c *Call) ResponseData(p []byte, at time.Time) {
	c.d.mu.Lock()
	defer c.d.mu.Unlock()
	if c.off {
		return
	}
	switch c.mode {
	case respSSE:
		if c.respBytes += len(p); c.respBytes > MaxResponseBytes {
			c.fail(wire.EventOriginResponse, "the answer is longer than the limit", at)
			return
		}
		c.sseFeed(p, at)
	case respJSON, respError:
		limit := MaxResponseBytes
		if c.mode == respError {
			limit = MaxErrorBody
		}
		if len(c.body)+len(p) > limit {
			if c.mode == respError {
				// An error answer longer than the limit is not read.
				c.drop(&c.body)
				c.mode = respSkip
				c.modelError(nil, at)
				return
			}
			c.fail(wire.EventOriginResponse, "the answer is longer than the limit", at)
			c.drop(&c.body)
			return
		}
		if !c.appendHeld(&c.body, p) {
			c.gap(wire.EventOriginResponse, "the decoder holds too much data", at)
		}
	}
}

// ResponseEnd says the answer body ended; complete is false when it ended
// with an error.
func (c *Call) ResponseEnd(complete bool, at time.Time) {
	c.d.mu.Lock()
	defer c.d.mu.Unlock()
	if c.off {
		return
	}
	switch c.mode {
	case respSSE:
		if c.done {
			return
		}
		// A stream cut before its last event lost bytes the model sent: the
		// trace of the rest of the answer is a gap.
		switch {
		case !complete:
			c.gap(wire.EventOriginResponse, "the stream ended early", at)
		case c.sse.Pending():
			c.gap(wire.EventOriginResponse, "the stream ended inside an event", at)
		default:
			c.gap(wire.EventOriginResponse, "the stream ended before response.completed", at)
		}
	case respJSON:
		if !complete {
			c.fail(wire.EventOriginResponse, "the answer ended early", at)
			return
		}
		c.decodeJSONAnswer(at)
	case respError:
		c.modelError(c.body, at)
	}
}

// ---------------------------------------------------------------------
// bounds and notes

func (c *Call) reserve(n int) bool {
	if c.closed || c.d.used+int64(n) > BudgetBytes {
		return false
	}
	c.d.used += int64(n)
	c.held += int64(n)
	return true
}

func (c *Call) give(n int) {
	c.d.used -= int64(n)
	c.held -= int64(n)
}

func (c *Call) appendHeld(dst *[]byte, p []byte) bool {
	if !c.reserve(len(p)) {
		return false
	}
	*dst = append(*dst, p...)
	return true
}

func (c *Call) drop(b *[]byte) {
	if !c.closed {
		c.give(len(*b))
	}
	*b = nil
}

func (c *Call) unrecNote(origin, reason string, at time.Time) {
	if c.unrec {
		return
	}
	c.unrec = true
	what := "request"
	if origin == wire.EventOriginResponse {
		what = "response"
	}
	c.send(ev{kind: wire.EventKindSystem, origin: origin, status: wire.EventStatusOK,
		summary: "Unrecognized model " + what, text: []byte(reason), strs: kv("note", "unrecognized")}, at, true)
}

// fail sends the unrecognized note once and stops the call.
func (c *Call) fail(origin, reason string, at time.Time) {
	c.unrecNote(origin, reason, at)
	c.off = true
}

// unknown sends the unrecognized note once and goes on: an event or item
// type the decoder does not know is skipped, never guessed at.
func (c *Call) unknown(origin, reason string, at time.Time) {
	c.unrecNote(origin, reason, at)
}

// gap sends the gap note and stops the call.
func (c *Call) gap(origin, reason string, at time.Time) {
	c.send(ev{kind: wire.EventKindSystem, origin: origin, status: wire.EventStatusOK,
		summary: "Part of the model traffic was not decoded", text: []byte(reason), strs: kv("note", "gap")}, at, true)
	c.off = true
}

// noteGap sends the gap note of the decoder's own bounds, once per run. It
// does not stop the call.
func (c *Call) noteGap(reason string, at time.Time) {
	if c.d.gapSent {
		return
	}
	c.d.gapSent = true
	c.send(ev{kind: wire.EventKindSystem, origin: wire.EventOriginResponse, status: wire.EventStatusOK,
		summary: "Part of the model traffic was not decoded", text: []byte(reason), strs: kv("note", "gap")}, at, true)
}

// ---------------------------------------------------------------------
// events

type ev struct {
	kind, origin, status, toolID, summary string
	text                                  []byte
	textCut                               bool
	strs                                  map[string]string
	ints                                  map[string]int64
}

func kv(pairs ...string) map[string]string {
	m := make(map[string]string, len(pairs)/2)
	for i := 0; i+1 < len(pairs); i += 2 {
		m[pairs[i]] = pairs[i+1]
	}
	return m
}

// send writes one event. bypass skips the per-exchange cap, for the note
// that reports it.
func (c *Call) send(e ev, at time.Time, bypass bool) {
	d := c.d
	if !bypass {
		if c.events >= MaxEventsPerExchange {
			c.fail(e.origin, "too many events in one exchange", at)
			return
		}
		c.events++
	}
	w := wire.Event{
		Ts: at.UnixMicro(), Kind: e.kind, Origin: e.origin, Status: e.status, ToolUseID: e.toolID,
		Summary: oneLine(e.summary, wire.MaxEventSummaryRunes),
	}
	if w.Summary == "" {
		return
	}
	text, cut := cutText(e.text)
	w.Text, w.TextCut = text, cut || e.textCut
	w.Attrs.Strings = map[string]string{}
	for k, v := range e.strs {
		if v = oneLine(v, 200); v != "" {
			w.Attrs.Strings[k] = v
		}
	}
	w.Attrs.Ints = map[string]int64{}
	for k, v := range e.ints {
		w.Attrs.Ints[k] = v
	}
	if c.th != nil {
		w.Attrs.Strings["thread"] = c.threadID
		if c.th.turn > 0 {
			w.Attrs.Ints["turn"] = c.th.turn
		}
		if c.side {
			w.Attrs.Ints["side"] = 1
		}
	}
	if err := w.Validate(); err != nil {
		d.invalid++
		return
	}
	d.emit(w)
}

// toolCall sends the call event of a tool and keeps the call open.
func (c *Call) toolCall(origin, id, name string, input []byte, at time.Time) {
	d := c.d
	if !validToolID(id) {
		c.fail(origin, "a tool call has no usable call_id", at)
		return
	}
	if _, dup := d.open[id]; dup {
		// A call id used twice is not a second call.
		c.fail(origin, "a call_id was used twice", at)
		return
	}
	fromReq := origin == wire.EventOriginRequest
	switch {
	case fromReq && d.openReq >= MaxOpenToolCalls:
		// A guest can fill its own share. The call is still shown, but not
		// followed, and the answers' calls keep their room.
	case !fromReq && len(d.open)-d.openReq >= MaxOpenToolCalls:
		c.fail(origin, "too many tool calls without a result", at)
		return
	default:
		d.open[id] = openCall{name: name, at: at, req: fromReq}
		if fromReq {
			d.openReq++
		}
	}
	text := input
	if len(strings.TrimSpace(string(text))) == 0 {
		text = []byte("{}")
	}
	c.send(ev{kind: wire.EventKindTool, origin: origin, status: wire.EventStatusRunning, toolID: id,
		summary: name + " " + string(text[:min(len(text), 512)]), text: text,
		strs: kv("phase", "call", "tool", name)}, at, false)
}

// toolResult sends the result event of a tool call and closes the call.
func (c *Call) toolResult(id string, output []byte, at time.Time) {
	d := c.d
	if !validToolID(id) {
		c.fail(wire.EventOriginRequest, "a tool result has no usable call_id", at)
		return
	}
	e := ev{kind: wire.EventKindTool, origin: wire.EventOriginRequest, status: wire.EventStatusOK, toolID: id,
		text: output, strs: kv("phase", "result"), ints: map[string]int64{}}
	name := "Tool result"
	if oc, ok := d.open[id]; ok {
		e.strs["tool"] = oc.name
		name = oc.name
		if ms := at.Sub(oc.at).Milliseconds(); ms >= 0 {
			e.ints["durationMs"] = ms
		}
		if oc.req {
			d.openReq--
		}
		delete(d.open, id)
	}
	e.summary = name + " " + string(output)
	if len(output) == 0 {
		e.summary = name + " (no output)"
	}
	c.send(e, at, false)
}

// ---------------------------------------------------------------------
// threads and sets

// victim picks the thread to give up: a side thread before any other, then
// the least recently used. except is never picked.
func (d *Decoder) victim(except *thread) *thread {
	var best *thread
	for _, t := range d.threads {
		if t == except {
			continue
		}
		if best == nil || (t.side && !best.side) || (t.side == best.side && t.last < best.last) {
			best = t
		}
	}
	return best
}

// evict drops a thread and its chain hashes.
func (d *Decoder) evict(t *thread) {
	for _, h := range t.hashes {
		delete(d.seen, h)
	}
	t.hashes = nil
	delete(d.threads, t.id)
}

func (d *Decoder) threadFor(id string, side bool) (*thread, bool) {
	d.tick++
	if th, ok := d.threads[id]; ok {
		th.last = d.tick
		th.side = side
		return th, false
	}
	if len(d.threads) >= MaxThreads {
		if v := d.victim(nil); v != nil {
			d.evict(v)
		}
	}
	th := &thread{id: id, side: side, last: d.tick}
	d.threads[id] = th
	return th, true
}

func (d *Decoder) has(h digest) bool {
	_, ok := d.seen[h]
	return ok
}

// add records a chain hash of thread th. When the set is full it gives up the
// hashes of the least recently used other thread, and says so once; it
// reports false when there is no other thread to give up.
func (d *Decoder) add(c *Call, th *thread, h digest, at time.Time) bool {
	for len(d.seen) >= MaxChainHashes {
		v := d.victim(th)
		if v == nil {
			c.noteGap("one conversation holds as many items as the decoder may", at)
			return false
		}
		d.evict(v)
		c.noteGap("the decoder gave up the oldest conversation to make room", at)
	}
	d.seen[h] = struct{}{}
	th.hashes = append(th.hashes, h)
	return true
}

// ---------------------------------------------------------------------
// hashes and text

// digest is a SHA-256 sum.
type digest [sha256.Size]byte

func sum(b []byte) digest { return sha256.Sum256(b) }

// itemHasher builds the digest of a normalised input item: its type, its
// role, and per field a tag and the field's bytes, each with its length.
type itemHasher struct{ h hash.Hash }

func newItemHasher(typ, role string) *itemHasher {
	m := &itemHasher{h: sha256.New()}
	m.str(typ)
	m.str(role)
	return m
}

func (m *itemHasher) str(s string) { m.bytes([]byte(s)) }

func (m *itemHasher) bytes(b []byte) {
	var n [8]byte
	binary.BigEndian.PutUint64(n[:], uint64(len(b)))
	m.h.Write(n[:])
	m.h.Write(b)
}

func (m *itemHasher) field(tag byte, b []byte) {
	m.h.Write([]byte{tag})
	m.bytes(b)
}

func (m *itemHasher) sum() (d digest) {
	copy(d[:], m.h.Sum(nil))
	return d
}

// threadID is 8 hex characters of the hash of the instructions and the
// first input item.
func threadID(sys digest, first digest) string {
	h := sha256.New()
	h.Write([]byte("aviary-thread-openai\x00"))
	h.Write(sys[:])
	h.Write(first[:])
	return hex.EncodeToString(h.Sum(nil)[:4])
}

func chainNext(prev, m digest) digest {
	h := sha256.New()
	h.Write(prev[:])
	h.Write(m[:])
	var d digest
	copy(d[:], h.Sum(nil))
	return d
}

func chainBase(sys digest) digest {
	h := sha256.New()
	h.Write([]byte("aviary-chain-openai\x00"))
	h.Write(sys[:])
	var d digest
	copy(d[:], h.Sum(nil))
	return d
}

func validToolID(id string) bool {
	if id == "" || len(id) > wire.MaxToolUseIDBytes {
		return false
	}
	for i := 0; i < len(id); i++ {
		if id[i] < 0x21 || id[i] > 0x7e {
			return false
		}
	}
	return true
}

// oneLine turns s into one line of at most max characters: control
// characters, line and paragraph separators and white space become one
// space.
func oneLine(s string, max int) string {
	var b strings.Builder
	n := 0
	space := true // drops leading space
	for _, r := range s {
		if r < 0x20 || r == 0x7f || (r >= 0x80 && r < 0xa0) || r == 0x2028 || r == 0x2029 || r == ' ' || r == 0xa0 || r == 0xfeff || r == utf8.RuneError {
			if !space {
				b.WriteByte(' ')
				n++
				space = true
			}
		} else {
			b.WriteRune(r)
			n++
			space = false
		}
		if n >= max {
			break
		}
	}
	return strings.TrimRight(b.String(), " ")
}

// cutText returns b as text of at most MaxEventText bytes, and whether it
// was cut.
func cutText(b []byte) (string, bool) {
	if len(b) <= MaxEventText {
		return string(b), false
	}
	b = b[:MaxEventText]
	for len(b) > 0 && !utf8.Valid(b) {
		b = b[:len(b)-1]
	}
	return string(b), true
}
