package anthropic

import (
	"errors"
	"hash"
	"io"
	"math"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/streamread"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// jsonLimits are the bounds of the lexer for Anthropic traffic.
var jsonLimits = streamread.Limits{MaxDepth: MaxDepth, MaxObjectKeys: MaxObjectKeys, MaxKeyBytes: MaxKeyBytes}

func newLexer(data []byte) *streamread.Lexer { return streamread.NewLexer(data, jsonLimits) }

// Decoder is the state of one run: the threads, the chain hashes of the
// messages already decoded, and the tool calls that wait for a result. All of
// it is bounded. A Decoder is safe for use by several goroutines.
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
	prev   lastRequest // memory only; an evicted thread starts again as first
	// folds are the thread's fold points, newest last, at most
	// MaxFoldPoints. A thread id is only 32 bits of a hash of the system
	// prompt and the first message, so several conversations can share a
	// thread (parallel subagents started with the same prompt, or a
	// collision). Each keeps its own fold point, keyed by the chain hash it
	// was made at, so one conversation never makes another forget its fold.
	// Memory only: an evicted thread starts unfolded. foldGen counts changes.
	folds   []FoldPoint
	foldGen uint64
	// foldOff is the time until which the thread is not folded, set when
	// upstream refused a folded body (DropFolds).
	foldOff time.Time
}

// lastRequest is what a thread remembers of its last request that finished
// with a usage.
type lastRequest struct {
	has         bool
	start       time.Time
	read, write int64
	// oneHour is true when the request wrote one-hour cache tokens; input
	// is its input plus cache read plus cache write tokens, and window the
	// context window the decoder used for it.
	oneHour bool
	input   int64
	window  int64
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

// Info is what the decoder takes from the request head.
type Info struct {
	// ContentLength is the declared length of the request body, or -1.
	ContentLength int64
	// Coding is the content-encoding of the request body that the decoder opens, or "".
	Coding string
	// Encoded is true when the request has a content-encoding that is not opened.
	Encoded bool
	// Beta is the value of the anthropic-beta header, or "".
	Beta string
	// RequestClass is the value of the x-claude-code-request-class header
	// as RequestClassOf gives it: one of wire.RequestClasses, or "".
	RequestClass string
	// Fold is what the gateway's fold did to the forwarded body.
	// The decoder still reads the original body.
	Fold Fold
}

// RequestClassHeader names the request header of the request class. The
// gateway reads it and passes it on unchanged.
const RequestClassHeader = "x-claude-code-request-class"

// RequestClassOf returns the request class of a request from the values of
// its RequestClassHeader: the one value when there is exactly one and it is
// in wire.RequestClasses, compared exactly; "" otherwise.
func RequestClassOf(values []string) string {
	if len(values) != 1 || !wire.IsRequestClass(values[0]) {
		return ""
	}
	return values[0]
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
	window int64
	class  string // one of wire.RequestClasses, or ""
	fold   Fold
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
	tip      digest
	tipOK    bool
	sizes    *reqSizes // the parts of the request, nil when not counted

	// answer
	status  int
	mode    respMode
	body    []byte // a whole JSON answer, or an error answer
	model   string
	effort  string // the request's output_config.effort, one of effortLevels
	usage   usage
	stop    string
	done    bool
	started bool

	// server-sent events
	sse    streamread.SSE
	blocks map[int64]*blockState
	asst   *msgHasher
	asstOK bool
}

type usage struct {
	in, out, cr, cw     int64
	hin, hout, hcr, hcw bool
	w5, w1              int64 // cache writes by lifetime, 5 minutes and 1 hour
	hw5, hw1            bool
}

type blockState struct {
	typ, id, name string
	idBad         bool
	text          []byte // at most MaxEventText bytes
	total         int
	sum           hash.Hash
	input         []byte
	over          bool
}

// Begin starts a call. at is the time of the request.
func (d *Decoder) Begin(info Info, at time.Time) *Call {
	c := &Call{d: d, start: at, window: ContextWindow, coding: info.Coding}
	if wire.IsRequestClass(info.RequestClass) {
		c.class = info.RequestClass
	}
	if wire.IsFoldReason(info.Fold.Reason) {
		c.fold = info.Fold
	}
	if strings.Contains(strings.ToLower(info.Beta), "context-1m") {
		c.window = ContextWindowLong
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	switch {
	case info.Encoded:
		c.fail(wire.EventOriginRequest, "the request body has a content-encoding", at)
	case info.ContentLength > MaxRequestBytes:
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
	c.req, c.body, c.blocks = nil, nil, nil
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
		c.blocks = map[int64]*blockState{}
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
		switch {
		case !complete:
			c.fail(wire.EventOriginResponse, "the stream ended early", at)
		case c.sse.Pending():
			c.fail(wire.EventOriginResponse, "the stream ended inside an event", at)
		default:
			c.fail(wire.EventOriginResponse, "the stream ended before message_stop", at)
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

// fail sends the unrecognized note once and stops the call.
func (c *Call) fail(origin, reason string, at time.Time) {
	if !c.unrec {
		c.unrec = true
		what := "request"
		if origin == wire.EventOriginResponse {
			what = "response"
		}
		c.send(ev{kind: wire.EventKindSystem, origin: origin, status: wire.EventStatusOK,
			summary: "Unrecognized model " + what, text: []byte(reason), strs: kv("note", "unrecognized")}, at, true)
	}
	c.off = true
}

// gap sends the gap note and stops the call. A gap is the host's own fact,
// so it is never sent as read from a request.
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
	mcp                                   []wire.MCPServer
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
	w.MCPServers = e.mcp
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
// reports false when there is no other thread to give up (needed
// the hashes of the threads in use, not of all history).
func (d *Decoder) add(c *Call, th *thread, h digest, at time.Time) bool {
	for len(d.seen) >= MaxChainHashes {
		v := d.victim(th)
		if v == nil {
			c.noteGap("one conversation holds as many messages as the decoder may", at)
			return false
		}
		d.evict(v)
		c.noteGap("the decoder gave up the oldest conversation to make room", at)
	}
	d.seen[h] = struct{}{}
	th.hashes = append(th.hashes, h)
	return true
}

func (d *Decoder) closeCall(id string) {
	if oc, ok := d.open[id]; ok {
		if oc.req {
			d.openReq--
		}
		delete(d.open, id)
	}
}

// ---------------------------------------------------------------------
// the request

type reqParts struct {
	model, system, messages, tools []byte
	hasTools                       bool
	effort                         string
}

// effortLevels are the values of output_config.effort a request may carry.
// Only these reach the event, so the field can hold nothing else.
var effortLevels = map[string]bool{"low": true, "medium": true, "high": true, "xhigh": true, "max": true}

// requestEffort reads output_config.effort: the effort the agent asked for
// on this request. Any other shape or
// value gives "".
func requestEffort(raw []byte) string {
	var effort string
	l := newLexer(raw)
	err := l.Object(func(key string) error {
		if key != "effort" {
			return l.Skip()
		}
		v, _, _, err := l.Text(16)
		if err == nil && effortLevels[string(v)] {
			effort = string(v)
		}
		return err
	})
	if err != nil {
		return ""
	}
	return effort
}

func nonEmptyList(raw []byte) bool {
	t := strings.TrimSpace(string(raw))
	if !strings.HasPrefix(t, "[") {
		return false
	}
	return strings.TrimSpace(t[1:]) != "]"
}

// parsedRequest is a request body read and hashed, before any event.
type parsedRequest struct {
	p      reqParts
	sys    []byte
	sysSum digest
	sizes  *reqSizes
	msgs   []msg
}

// parseFault says how far parseRequest came. Each fault has its own text in
// decodeRequest.
type parseFault uint8

const (
	parseOK parseFault = iota
	parseNotJSON
	parseSystem
	parseMessages
)

// parseRequest reads a request body and hashes its messages. The decoder
// and the gateway's fold (ReadRequestKey) both use it, so the thread id and
// chain hashes are made by one code path.
//
// maxMsgs, when above zero, refuses a body with more messages than that.
func parseRequest(body []byte, maxMsgs int) (parsedRequest, parseFault) {
	var r parsedRequest
	var p reqParts
	l := newLexer(body)
	err := l.Object(func(key string) error {
		var err error
		switch key {
		case "model":
			p.model, _, _, err = l.Text(200)
		case "system":
			p.system, err = l.Raw()
		case "tools":
			var raw []byte
			raw, err = l.Raw()
			p.hasTools = nonEmptyList(raw)
			p.tools = raw
		case "messages":
			p.messages, err = l.Raw()
		case "output_config":
			var raw []byte
			raw, err = l.Raw()
			p.effort = requestEffort(raw)
		default:
			err = l.Skip()
		}
		return err
	})
	if err == nil {
		err = l.End()
	}
	r.p = p
	if err != nil || p.messages == nil {
		return r, parseNotJSON
	}
	sys, err := systemText(p.system)
	if err != nil {
		return r, parseSystem
	}
	sysSum := sum(sys)
	prev := chainBase(sysSum)
	sizes := &reqSizes{}
	sizes.add(&sizes.system, len(sys))
	sizes.toolDefs(p.tools)
	var msgs []msg
	ml := newLexer(p.messages)
	ml.Depth = 1
	err = ml.Array(func(i int) error {
		if maxMsgs > 0 && i >= maxMsgs {
			return streamread.ErrShape
		}
		span, err := ml.Raw()
		if err != nil {
			return err
		}
		role, content, err := parseMessage(span)
		if err != nil {
			return err
		}
		h := newMsgHasher(role)
		count := func(b *block) error {
			sizes.block(role, b)
			return h.block(b)
		}
		if err := readBlocks(content, 2, count); err != nil {
			return err
		}
		m := msg{role: role, content: content, digest: h.sum()}
		m.chain = chainNext(prev, m.digest)
		prev = m.chain
		msgs = append(msgs, m)
		return nil
	})
	if err == nil {
		err = ml.End()
	}
	r.sys, r.sysSum, r.sizes = sys, sysSum, sizes
	if err != nil || len(msgs) == 0 {
		return r, parseMessages
	}
	r.msgs = msgs
	return r, parseOK
}

func (c *Call) decodeRequest(at time.Time) {
	d := c.d
	r, fault := parseRequest(c.req, 0)
	switch fault {
	case parseNotJSON:
		c.fail(wire.EventOriginRequest, "the request is not the JSON of a model request", at)
		return
	case parseSystem:
		c.fail(wire.EventOriginRequest, "the system prompt is not text", at)
		return
	}
	c.effort = r.p.effort
	if fault != parseOK {
		c.fail(wire.EventOriginRequest, "the messages are not what a model request holds", at)
		return
	}
	p, sys, sysSum, sizes, msgs := r.p, r.sys, r.sysSum, r.sizes, r.msgs

	c.side = !p.hasTools
	c.sizes = sizes
	c.threadID = threadID(sysSum, msgs[0].digest)
	th, created := d.threadFor(c.threadID, c.side)
	c.th = th
	if created && !d.has(msgs[0].chain) && len(sys) > 0 {
		c.send(ev{kind: wire.EventKindSystem, origin: wire.EventOriginRequest, status: wire.EventStatusOK,
			summary: "System prompt", text: sys, strs: kv("note", "system-prompt")}, at, false)
	}
	for _, m := range msgs {
		if c.off {
			return
		}
		if d.has(m.chain) {
			continue
		}
		if !d.add(c, th, m.chain, at) {
			c.off = true
			return
		}
		var err error
		switch m.role {
		case "user":
			err = c.userEvents(m, at)
		case "assistant":
			if created {
				err = c.assistantEvents(m, at)
			}
		default:
			err = c.contextEvents(m, at)
		}
		if err != nil {
			c.fail(wire.EventOriginRequest, "a message is not what a model request holds", at)
			return
		}
	}
	c.tip, c.tipOK = msgs[len(msgs)-1].chain, true
}

const reminderPrefix = "<system-reminder>"

func (c *Call) userEvents(m msg, at time.Time) error {
	d := c.d
	return readBlocks(m.content, 2, func(b *block) error {
		switch b.typ {
		case "text":
			if len(b.text) == 0 {
				return nil
			}
			if isReminder(b.text) {
				c.send(ev{kind: wire.EventKindSystem, origin: wire.EventOriginRequest, status: wire.EventStatusOK,
					summary: string(b.text), text: b.text, strs: kv("note", "reminder")}, at, false)
				c.taskEnds(b.text, at)
				return nil
			}
			c.th.turn++
			c.send(ev{kind: wire.EventKindUser, origin: wire.EventOriginRequest, status: wire.EventStatusOK,
				summary: string(b.text), text: b.text}, at, false)
			c.taskEnds(b.text, at)
		case "tool_result":
			if b.idBad || b.id == "" {
				c.fail(wire.EventOriginRequest, "a tool result has no usable tool_use_id", at)
				return nil
			}
			e := ev{kind: wire.EventKindTool, origin: wire.EventOriginRequest, status: wire.EventStatusOK, toolID: b.id,
				text: b.text, strs: kv("phase", "result"), ints: map[string]int64{}}
			if b.isError {
				e.status = wire.EventStatusError
			}
			name := "Tool result"
			if oc, ok := d.open[b.id]; ok {
				e.strs["tool"] = oc.name
				name = oc.name
				if ms := at.Sub(oc.at).Milliseconds(); ms >= 0 {
					e.ints["durationMs"] = ms
				}
				d.closeCall(b.id)
			}
			e.summary = name + " " + string(b.text)
			if len(b.text) == 0 {
				e.summary = name + " (no output)"
			}
			c.send(e, at, false)
		}
		return nil
	})
}

// contextEvents writes a message that is neither the user's nor the
// assistant's, such as one with the role "system": text the harness adds to
// the conversation. It is not a turn.
func (c *Call) contextEvents(m msg, at time.Time) error {
	return readBlocks(m.content, 2, func(b *block) error {
		if b.typ != "text" || len(b.text) == 0 {
			return nil
		}
		c.send(ev{kind: wire.EventKindSystem, origin: wire.EventOriginRequest, status: wire.EventStatusOK,
			summary: string(b.text), text: b.text, strs: kv("note", "reminder")}, at, false)
		c.taskEnds(b.text, at)
		return nil
	})
}

// assistantEvents writes an assistant message from the request, for a
// thread the decoder has not seen before (for example after a compaction).
func (c *Call) assistantEvents(m msg, at time.Time) error {
	return readBlocks(m.content, 2, func(b *block) error {
		switch b.typ {
		case "text", "thinking":
			if len(b.text) == 0 {
				return nil
			}
			c.send(ev{kind: wire.EventKindAssistant, origin: wire.EventOriginRequest, status: wire.EventStatusOK,
				summary: string(b.text), text: b.text, strs: kv("part", b.typ)}, at, false)
		case "tool_use":
			c.toolCall(wire.EventOriginRequest, b.id, b.idBad, b.name, b.input, false, at)
		}
		return nil
	})
}

// toolCall sends the call event of a tool and keeps the call open.
func (c *Call) toolCall(origin, id string, idBad bool, name string, input []byte, over bool, at time.Time) {
	d := c.d
	if idBad || id == "" {
		c.fail(origin, "a tool call has no usable id", at)
		return
	}
	if _, dup := d.open[id]; dup {
		// A tool id used twice is not a second call.
		c.fail(origin, "a tool id was used twice", at)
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
		summary: name + " " + string(text[:min(len(text), 512)]), text: text, textCut: over,
		strs: kv("phase", "call", "tool", name)}, at, false)
}

// ---------------------------------------------------------------------
// the answer

func (c *Call) modelError(body []byte, at time.Time) {
	var typ, msg []byte
	if len(body) > 0 {
		l := newLexer(body)
		err := l.Object(func(key string) error {
			if key != "error" {
				return l.Skip()
			}
			return l.Object(func(k string) error {
				var err error
				switch k {
				case "type":
					typ, _, _, err = l.Text(100)
				case "message":
					msg, _, _, err = l.Text(MaxEventText)
				default:
					err = l.Skip()
				}
				return err
			})
		})
		if err != nil || l.End() != nil {
			typ, msg = nil, nil
		}
	}
	e := ev{kind: wire.EventKindSystem, origin: wire.EventOriginResponse, status: wire.EventStatusError,
		strs: kv("note", "model-error")}
	e.summary = "Model error"
	if c.status < 200 || c.status > 299 {
		e.ints = map[string]int64{"httpStatus": int64(max(c.status, 0))}
		e.summary += " " + strconv.Itoa(c.status)
	}
	if len(typ)+len(msg) > 0 {
		e.text = []byte(string(typ) + ": " + string(msg))
		e.summary += " " + string(e.text)
	}
	c.foldAttrs(&e)
	c.send(e, at, false)
	c.done = true
	c.off = true
}

// foldAttrs puts the fold of the forwarded body on e, so an answer to a
// folded body shows the fold whether it succeeded or failed.
func (c *Call) foldAttrs(e *ev) {
	if c.fold.Reason == "" {
		return
	}
	if e.strs == nil {
		e.strs = map[string]string{}
	}
	if e.ints == nil {
		e.ints = map[string]int64{}
	}
	e.strs[wire.AttrFoldReason] = c.fold.Reason
	e.ints[wire.AttrFoldedTurns] = int64(c.fold.Turns)
	e.ints[wire.AttrFoldedBytes] = int64(c.fold.Bytes)
}

func (c *Call) decodeJSONAnswer(at time.Time) {
	var typ, model, stop, content, usageSpan []byte
	l := newLexer(c.body)
	err := l.Object(func(key string) error {
		var err error
		switch key {
		case "type":
			typ, _, _, err = l.Text(32)
		case "model":
			model, _, _, err = l.Text(200)
		case "stop_reason":
			stop, _, _, err = l.Text(64)
		case "content":
			content, err = l.Raw()
		case "usage":
			usageSpan, err = l.Raw()
		default:
			err = l.Skip()
		}
		return err
	})
	if err == nil {
		err = l.End()
	}
	if err != nil || string(typ) != "message" || len(content) == 0 || strings.TrimSpace(string(content))[0] != '[' {
		c.fail(wire.EventOriginResponse, "the answer is not a model message", at)
		return
	}
	c.model, c.stop = string(model), string(stop)
	if err := c.readUsage(usageSpan); err != nil {
		c.fail(wire.EventOriginResponse, "the usage of the answer is not what is expected", at)
		return
	}
	c.asst, c.asstOK = newMsgHasher("assistant"), true
	err = readBlocks(content, 1, func(b *block) error {
		if c.off {
			return nil
		}
		bs := &blockState{typ: b.typ, id: b.id, name: b.name, idBad: b.idBad, total: len(b.text)}
		bs.text, _ = func() ([]byte, bool) { t, cut := cutText(b.text); return []byte(t), cut }()
		if b.typ == "text" {
			s := sum(b.text)
			c.emitBlock(bs, s, at)
			return nil
		}
		if b.typ == "tool_use" {
			bs.input = b.input
		}
		c.emitBlock(bs, digest{}, at)
		return nil
	})
	if err != nil {
		c.fail(wire.EventOriginResponse, "the content of the answer is not what is expected", at)
		return
	}
	if !c.off {
		c.finishMessage(at)
	}
}

// emitBlock sends the event of a finished block of the answer and adds the
// block to the digest of the assistant message.
func (c *Call) emitBlock(bs *blockState, textSum digest, at time.Time) {
	switch bs.typ {
	case "text":
		if bs.total == 0 {
			return
		}
		c.asst.text(textSum)
		c.send(ev{kind: wire.EventKindAssistant, origin: wire.EventOriginResponse, status: wire.EventStatusOK,
			summary: string(bs.text), text: bs.text, textCut: bs.total > len(bs.text),
			strs: kv("part", "text", "model", c.model)}, at, false)
	case "thinking":
		if bs.total == 0 {
			return
		}
		c.send(ev{kind: wire.EventKindAssistant, origin: wire.EventOriginResponse, status: wire.EventStatusOK,
			summary: string(bs.text), text: bs.text, textCut: bs.total > len(bs.text),
			strs: kv("part", "thinking", "model", c.model)}, at, false)
	case "tool_use":
		in, err := digest{}, error(nil)
		if bs.over {
			err = streamread.ErrShape
		} else {
			in, err = inputDigest(bs.input)
		}
		if err != nil {
			c.asstOK = false
		} else {
			c.asst.tool(bs.id, bs.name, in)
		}
		c.toolCall(wire.EventOriginResponse, bs.id, bs.idBad, bs.name, bs.input, bs.over, at)
	}
}

// finishMessage sends the context event and records the chain hash of the
// assistant message, so the next request does not give its events again.
func (c *Call) finishMessage(at time.Time) {
	c.done = true
	u := c.usage
	e := ev{kind: wire.EventKindContext, origin: wire.EventOriginResponse, status: wire.EventStatusOK,
		strs: map[string]string{}, ints: map[string]int64{"contextWindow": c.window}}
	if c.model != "" {
		e.strs["model"] = c.model
	}
	if c.stop != "" {
		e.strs["stopReason"] = c.stop
	}
	if c.effort != "" {
		e.strs["effort"] = c.effort
	}
	if c.class != "" {
		e.strs[wire.AttrRequestClass] = c.class
	}
	if ms := at.Sub(c.start).Milliseconds(); ms >= 0 {
		e.ints["durationMs"] = ms
	}
	if u.hin {
		e.ints["inputTokens"] = u.in
	}
	if u.hout {
		e.ints["outputTokens"] = u.out
	}
	if u.hcr {
		e.ints["cacheReadTokens"] = u.cr
	}
	if u.hcw {
		e.ints["cacheWriteTokens"] = u.cw
	}
	c.cacheAttrs(&e, u)
	c.foldAttrs(&e)
	e.summary = "Model call"
	if c.model != "" {
		e.summary = c.model
	}
	if u.hin && u.hout {
		n := u.in + u.cr + u.cw + u.out
		e.ints["contextTokens"] = n
		e.summary += ": " + strconv.FormatInt(n, 10) + " tokens in the window"
	}
	c.sizes.put(e.ints)
	e.mcp = c.sizes.mcpServers()
	c.send(e, at, false)
	if c.th != nil && c.tipOK && c.asstOK && c.asst != nil {
		c.d.add(c, c.th, chainNext(c.tip, c.asst.sum()), at)
	}
}

// cacheAttrs adds the cache attributes and updates the thread's memory. A
// request with no usage at all adds nothing and leaves the memory unchanged.
func (c *Call) cacheAttrs(e *ev, u usage) {
	if c.th == nil || !u.hin && !u.hout && !u.hcr && !u.hcw {
		return
	}
	if u.w5 > 0 {
		e.ints["cacheWrite5mTokens"] = u.w5
	}
	if u.w1 > 0 {
		e.ints["cacheWrite1hTokens"] = u.w1
	}
	if c.side {
		// A side request shares the thread id but not its cache: it neither
		// reads nor updates the memory.
		return
	}
	read, write := u.cr, u.cw
	p := c.th.prev
	state := "miss"
	switch {
	case !p.has && read == 0 && write == 0:
		state = "none"
	case !p.has:
		state = "first"
	default:
		if ms := c.start.Sub(p.start).Milliseconds(); ms >= 0 {
			e.ints["sinceLastMs"] = ms
		}
		expected := satAdd(p.read, p.write)
		e.ints["cacheExpectedTokens"] = expected
		switch {
		case read == 0 && write == 0:
			state = "none"
		case expected == 0:
			if read > 0 {
				state = "hit"
			}
		case read >= expected/2+expected%2: // read*2 >= expected, without overflow
			state = "hit"
		}
	}
	e.strs["cacheState"] = state
	// Requests that finish out of order: an older start never replaces a newer one.
	if !p.has || !c.start.Before(p.start) {
		c.th.prev = lastRequest{has: true, start: c.start, read: read, write: write,
			oneHour: u.w1 > 0, input: satAdd(satAdd(u.in, read), write), window: c.window}
	}
}

// satAdd adds two counts and stops at the largest value instead of wrapping.
func satAdd(a, b int64) int64 {
	if a < 0 || b < 0 {
		return 0
	}
	if a > math.MaxInt64-b {
		return math.MaxInt64
	}
	return a + b
}

func (c *Call) readUsage(span []byte) error {
	if span == nil {
		return nil
	}
	l := newLexer(span)
	l.Depth = 1
	err := l.Object(func(key string) error {
		var dst *int64
		var has *bool
		switch key {
		case "input_tokens":
			dst, has = &c.usage.in, &c.usage.hin
		case "output_tokens":
			dst, has = &c.usage.out, &c.usage.hout
		case "cache_read_input_tokens":
			dst, has = &c.usage.cr, &c.usage.hcr
		case "cache_creation_input_tokens":
			dst, has = &c.usage.cw, &c.usage.hcw
		case "cache_creation":
			return c.readCacheCreation(l)
		default:
			return l.Skip()
		}
		n, ok, err := l.Count()
		if ok {
			*dst, *has = n, true
		}
		return err
	})
	if err == nil {
		err = l.End()
	}
	return err
}

// readCacheCreation reads the cache writes by lifetime. A value that is not an
// object is skipped; so is every key but the two lifetimes.
func (c *Call) readCacheCreation(l *streamread.Lexer) error {
	if b, err := l.Peek(); err != nil || b != '{' {
		if err != nil {
			return err
		}
		return l.Skip()
	}
	return l.Object(func(key string) error {
		var dst *int64
		var has *bool
		switch key {
		case "ephemeral_5m_input_tokens":
			dst, has = &c.usage.w5, &c.usage.hw5
		case "ephemeral_1h_input_tokens":
			dst, has = &c.usage.w1, &c.usage.hw1
		default:
			return l.Skip()
		}
		n, ok, err := l.Count()
		if ok {
			*dst, *has = n, true
		}
		return err
	})
}
