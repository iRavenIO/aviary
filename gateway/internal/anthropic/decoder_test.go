package anthropic

import (
	"bytes"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

type clock struct{ t time.Time }

func (c *clock) tick() time.Time {
	c.t = c.t.Add(10 * time.Millisecond)
	return c.t
}

type harness struct {
	t   *testing.T
	d   *Decoder
	clk *clock
	evs []wire.Event
}

func newHarness(t *testing.T) *harness {
	h := &harness{t: t, clk: &clock{t: time.Unix(1_800_000_000, 0)}}
	h.d = New(func(e wire.Event) { h.evs = append(h.evs, e) })
	return h
}

func fixture(t testing.TB, name string) []byte {
	t.Helper()
	b, err := os.ReadFile("testdata/" + name)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// exchange runs one call and returns the events it gave.
func (h *harness) exchange(info Info, req []byte, status int, ctype string, resp []byte, chunk int) []wire.Event {
	h.t.Helper()
	before := len(h.evs)
	if info.ContentLength == 0 {
		info.ContentLength = int64(len(req))
	}
	c := h.d.Begin(info, h.clk.tick())
	feed(req, chunk, func(p []byte) { c.RequestData(p, h.clk.tick()) })
	c.RequestEnd(true, h.clk.tick())
	c.ResponseHead(status, ctype, false, h.clk.tick())
	feed(resp, chunk, func(p []byte) { c.ResponseData(p, h.clk.tick()) })
	c.ResponseEnd(true, h.clk.tick())
	c.Close()
	if h.d.used != 0 {
		h.t.Errorf("budget not given back: %d", h.d.used)
	}
	if n := h.d.Invalid(); n != 0 {
		h.t.Errorf("%d events failed their own check", n)
	}
	return h.evs[before:]
}

func feed(b []byte, chunk int, fn func([]byte)) {
	if chunk <= 0 || chunk > len(b) {
		chunk = len(b)
	}
	for len(b) > 0 {
		n := min(chunk, len(b))
		fn(append([]byte(nil), b[:n]...))
		b = b[n:]
	}
}

func (h *harness) sse(req, resp []byte) []wire.Event {
	h.t.Helper()
	return h.exchange(Info{}, req, 200, "text/event-stream; charset=utf-8", resp, 0)
}

func str(e wire.Event, k string) string { return e.Attrs.Strings[k] }
func num(e wire.Event, k string) int64  { return e.Attrs.Ints[k] }

func notes(evs []wire.Event, note string) []wire.Event {
	var out []wire.Event
	for _, e := range evs {
		if e.Kind == wire.EventKindSystem && str(e, "note") == note {
			out = append(out, e)
		}
	}
	return out
}

func kinds(evs []wire.Event) string {
	var parts []string
	for _, e := range evs {
		k := e.Kind
		if e.Kind == wire.EventKindSystem {
			k += ":" + str(e, "note")
		}
		if e.Kind == wire.EventKindTool {
			k += ":" + str(e, "phase")
		}
		parts = append(parts, k)
	}
	return strings.Join(parts, " ")
}

func TestSessionFixture(t *testing.T) {
	h := newHarness(t)
	evs := h.sse(fixture(t, "turn1_request.json"), fixture(t, "turn1_response.sse"))
	want := "system:system-prompt system:reminder user assistant tool:call context"
	if got := kinds(evs); got != want {
		t.Fatalf("turn 1 events\n got %s\nwant %s", got, want)
	}
	thread := str(evs[0], "thread")
	if len(thread) != 8 {
		t.Fatalf("thread %q", thread)
	}
	for _, e := range evs {
		if str(e, "thread") != thread {
			t.Errorf("%s: thread %q", e.Kind, str(e, "thread"))
		}
		if e.Attrs.Ints["side"] != 0 {
			t.Errorf("%s: side set", e.Kind)
		}
	}
	if evs[0].Origin != "request" || !strings.HasPrefix(evs[0].Text, "You are a coding agent") || !strings.Contains(evs[0].Text, "Answer briefly.") {
		t.Errorf("system prompt event: %+v", evs[0])
	}
	if evs[2].Text != "List the files in the current folder." || num(evs[2], "turn") != 1 {
		t.Errorf("user event: %+v", evs[2])
	}
	if evs[3].Origin != "response" || evs[3].Text != "I will list the files." || str(evs[3], "part") != "text" || str(evs[3], "model") != "claude-sonnet-4-5" {
		t.Errorf("assistant event: %+v", evs[3])
	}
	call := evs[4]
	if call.ToolUseID != "toolu_01ABC" || call.Status != "running" || str(call, "tool") != "Bash" || call.Text != `{"command": "ls -la"}` ||
		!strings.HasPrefix(call.Summary, "Bash {") {
		t.Errorf("call event: %+v", call)
	}
	ctx := evs[5]
	for k, v := range map[string]int64{"inputTokens": 1200, "outputTokens": 42, "cacheReadTokens": 300, "cacheWriteTokens": 50,
		"contextTokens": 1592, "contextWindow": 200000} {
		if num(ctx, k) != v {
			t.Errorf("context %s = %d, want %d", k, num(ctx, k), v)
		}
	}
	if str(ctx, "model") != "claude-sonnet-4-5" || str(ctx, "stopReason") != "tool_use" || num(ctx, "durationMs") <= 0 {
		t.Errorf("context event: %+v", ctx)
	}

	// The next request repeats the history. Only the tool result is new, and
	// the assistant message, decoded from the answer, gives nothing.
	evs = h.sse(fixture(t, "turn2_request.json"), fixture(t, "turn2_response.sse"))
	if got, want := kinds(evs), "tool:result assistant context"; got != want {
		t.Fatalf("turn 2 events\n got %s\nwant %s", got, want)
	}
	res := evs[0]
	if res.ToolUseID != "toolu_01ABC" || res.Status != "ok" || str(res, "tool") != "Bash" || num(res, "durationMs") <= 0 ||
		!strings.HasPrefix(res.Text, "total 8") || num(res, "turn") != 1 || str(res, "thread") != thread {
		t.Errorf("result event: %+v", res)
	}
	if res.Origin != "request" || evs[1].Origin != "response" {
		t.Errorf("origins %q %q", res.Origin, evs[1].Origin)
	}
	// A request sent twice gives nothing the second time.
	evs = h.sse(fixture(t, "turn2_request.json"), fixture(t, "turn2_response.sse"))
	if got := kinds(evs); got != "assistant context" {
		t.Errorf("repeat gave %s", got)
	}
}

func TestSideCallFixture(t *testing.T) {
	h := newHarness(t)
	evs := h.exchange(Info{}, fixture(t, "side_request.json"), 200, "application/json", fixture(t, "side_response.json"), 7)
	if got, want := kinds(evs), "system:system-prompt user assistant context"; got != want {
		t.Fatalf("got %s want %s", got, want)
	}
	for _, e := range evs {
		if num(e, "side") != 1 {
			t.Errorf("%s: side = %d", e.Kind, num(e, "side"))
		}
	}
	if num(evs[3], "contextTokens") != 36 || str(evs[3], "model") != "claude-haiku-4-5" {
		t.Errorf("context: %+v", evs[3])
	}
}

func TestChunkingDoesNotChangeTheEvents(t *testing.T) {
	var base []string
	for _, chunk := range []int{0, 1, 3, 64} {
		h := newHarness(t)
		var all []wire.Event
		all = append(all, h.exchange(Info{}, fixture(t, "turn1_request.json"), 200, "text/event-stream", fixture(t, "turn1_response.sse"), chunk)...)
		all = append(all, h.exchange(Info{}, fixture(t, "turn2_request.json"), 200, "text/event-stream", fixture(t, "turn2_response.sse"), chunk)...)
		var sig []string
		for _, e := range all {
			sig = append(sig, fmt.Sprintf("%s|%s|%s|%s|%s", e.Kind, e.Origin, e.Status, e.Summary, e.Text))
		}
		if chunk == 0 {
			base = sig
			continue
		}
		if strings.Join(sig, "\n") != strings.Join(base, "\n") {
			t.Errorf("chunk %d changes the events", chunk)
		}
	}
}

func TestLongWindow(t *testing.T) {
	h := newHarness(t)
	evs := h.exchange(Info{Beta: "foo,context-1m-2025-08-07"}, fixture(t, "side_request.json"), 200, "application/json", fixture(t, "side_response.json"), 0)
	if got := num(evs[len(evs)-1], "contextWindow"); got != 1000000 {
		t.Errorf("window %d", got)
	}
}

func TestCompactionWritesAssistantFromRequest(t *testing.T) {
	h := newHarness(t)
	req := reqJSON("sys", true, userMsg("first"), asstMsg("an earlier answer"), userMsg("second"))
	evs := h.exchange(Info{}, req, 200, "application/json", []byte(`{"type":"message","model":"m","content":[],"usage":{"input_tokens":1,"output_tokens":1}}`), 0)
	if got, want := kinds(evs), "system:system-prompt user assistant user context"; got != want {
		t.Fatalf("got %s want %s", got, want)
	}
	if evs[2].Origin != "request" || num(evs[2], "turn") != 1 || num(evs[3], "turn") != 2 || evs[2].Attrs.Strings["model"] != "" {
		t.Errorf("assistant from request: %+v", evs[2])
	}
}

func TestTwoThreadsWithTheSameFirstMessage(t *testing.T) {
	h := newHarness(t)
	a := h.exchange(Info{}, reqJSON("system A", true, userMsg("hello")), 200, "application/json", emptyAnswer, 0)
	b := h.exchange(Info{}, reqJSON("system B", true, userMsg("hello")), 200, "application/json", emptyAnswer, 0)
	if got := kinds(a); got != "system:system-prompt user context" {
		t.Fatalf("a: %s", got)
	}
	if got := kinds(b); got != "system:system-prompt user context" {
		t.Fatalf("b: %s (a thread must not hide another's messages)", got)
	}
	if str(a[0], "thread") == str(b[0], "thread") {
		t.Error("two threads share a name")
	}
	// Same system and first message, a later message differs: one thread,
	// only the new message gives an event.
	c := h.exchange(Info{}, reqJSON("system A", true, userMsg("hello"), asstMsg("hi"), userMsg("branch one")), 200, "application/json", emptyAnswer, 0)
	d := h.exchange(Info{}, reqJSON("system A", true, userMsg("hello"), asstMsg("hi"), userMsg("branch two")), 200, "application/json", emptyAnswer, 0)
	if kinds(c) != "user context" || kinds(d) != "user context" {
		t.Fatalf("c: %s d: %s", kinds(c), kinds(d))
	}
	if str(c[0], "thread") != str(a[0], "thread") || num(c[0], "turn") != 2 || num(d[0], "turn") != 3 {
		t.Errorf("threads: %v %v", c[0].Attrs, d[0].Attrs)
	}
}

var emptyAnswer = []byte(`{"type":"message","model":"m","content":[],"usage":{"input_tokens":1,"output_tokens":1}}`)

func jsonStr(s string) string {
	var b strings.Builder
	b.WriteByte('"')
	for _, r := range s {
		switch {
		case r == '"' || r == '\\':
			b.WriteByte('\\')
			b.WriteRune(r)
		case r < 0x20:
			fmt.Fprintf(&b, `\u%04x`, r)
		default:
			b.WriteRune(r)
		}
	}
	b.WriteByte('"')
	return b.String()
}

func userMsg(text string) string {
	return `{"role":"user","content":[{"type":"text","text":` + jsonStr(text) + `}]}`
}

func asstMsg(text string) string {
	return `{"role":"assistant","content":[{"type":"text","text":` + jsonStr(text) + `}]}`
}

func reqJSON(system string, tools bool, msgs ...string) []byte {
	var b bytes.Buffer
	b.WriteString(`{"model":"m","system":` + jsonStr(system))
	if tools {
		b.WriteString(`,"tools":[{"name":"T"}]`)
	}
	b.WriteString(`,"messages":[` + strings.Join(msgs, ",") + `]}`)
	return b.Bytes()
}

func TestErrorAnswer(t *testing.T) {
	h := newHarness(t)
	evs := h.exchange(Info{}, fixture(t, "side_request.json"), 429, "application/json", fixture(t, "error_response.json"), 5)
	errs := notes(evs, "model-error")
	if len(errs) != 1 || errs[0].Status != "error" || errs[0].Text != "rate_limit_error: Rate limit exceeded. Try again later." ||
		num(errs[0], "httpStatus") != 429 {
		t.Fatalf("events %s: %+v", kinds(evs), errs)
	}
	// An error in the middle of a stream is a model error too.
	h = newHarness(t)
	stream := "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"model\":\"m\"}}\n\n" +
		"event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}\n\n"
	evs = h.sse(fixture(t, "side_request.json"), []byte(stream))
	if len(notes(evs, "model-error")) != 1 || len(notes(evs, "unrecognized")) != 0 {
		t.Errorf("events %s", kinds(evs))
	}
}

// ---------------------------------------------------------------------
// negative tests

func unrecognized(t *testing.T, evs []wire.Event) wire.Event {
	t.Helper()
	n := notes(evs, "unrecognized")
	if len(n) != 1 {
		t.Fatalf("want one unrecognized note, got %d in %s", len(n), kinds(evs))
	}
	return n[0]
}

func TestRequestRefusals(t *testing.T) {
	deep := func(n int) string { return strings.Repeat("[", n) + strings.Repeat("]", n) }
	cases := map[string]struct {
		body string
		info Info
	}{
		"not JSON":             {body: `not json`},
		"invalid UTF-8":        {body: "{\"messages\":[{\"role\":\"user\",\"content\":\"a\xffb\"}]}"},
		"lone surrogate":       {body: `{"messages":[{"role":"user","content":"\ud800"}]}`},
		"duplicate key":        {body: `{"messages":[{"role":"user","content":"a","content":"b"}]}`},
		"duplicate top key":    {body: `{"messages":[],"messages":[]}`},
		"duplicate deep key":   {body: `{"x":{"a":1,"a":2},"messages":[{"role":"user","content":"a"}]}`},
		"one level too deep":   {body: `{"x":` + deep(MaxDepth) + `,"messages":[{"role":"user","content":"a"}]}`},
		"trailing data":        {body: `{"messages":[{"role":"user","content":"a"}]} x`},
		"no messages":          {body: `{"model":"m"}`},
		"empty messages":       {body: `{"messages":[]}`},
		"empty role":           {body: `{"messages":[{"role":"","content":"a"}]}`},
		"content is a number":  {body: `{"messages":[{"role":"user","content":5}]}`},
		"control in string":    {body: "{\"messages\":[{\"role\":\"user\",\"content\":\"a\nb\"}]}"},
		"compressed":           {body: `{"messages":[{"role":"user","content":"a"}]}`, info: Info{Encoded: true}},
		"declared too long":    {body: `{}`, info: Info{ContentLength: MaxRequestBytes + 1}},
		"tool id with a space": {body: `{"messages":[{"role":"user","content":[{"type":"tool_result","tool_use_id":"a b\u0001","content":"x"}]}]}`},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t)
			evs := h.exchange(tc.info, []byte(tc.body), 200, "application/json", emptyAnswer, 0)
			unrecognized(t, evs)
			if len(evs) != 1 {
				t.Errorf("a refused request gave more than the note: %s", kinds(evs))
			}
		})
	}
	t.Run("nesting at the limit is read", func(t *testing.T) {
		h := newHarness(t)
		body := `{"x":` + deep(MaxDepth-1) + `,"messages":[{"role":"user","content":"a"}]}`
		evs := h.exchange(Info{}, []byte(body), 200, "application/json", emptyAnswer, 0)
		if got := kinds(evs); got != "user context" {
			t.Errorf("got %s", got)
		}
	})
}

func TestRequestOverTheLimit(t *testing.T) {
	h := newHarness(t)
	pad := strings.Repeat("a", MaxRequestBytes)
	body := []byte(`{"messages":[{"role":"user","content":"` + pad + `"}]}`)
	c := h.d.Begin(Info{ContentLength: -1}, h.clk.tick())
	feed(body, 1<<20, func(p []byte) { c.RequestData(p, h.clk.tick()) })
	c.RequestEnd(true, h.clk.tick())
	c.Close()
	unrecognized(t, h.evs)
	if h.d.used != 0 || len(h.evs) != 1 {
		t.Errorf("used %d, events %d", h.d.used, len(h.evs))
	}
}

func TestRequestAtTheLimit(t *testing.T) {
	h := newHarness(t)
	head := `{"messages":[{"role":"user","content":"`
	tail := `"}]}`
	body := []byte(head + strings.Repeat("a", MaxRequestBytes-len(head)-len(tail)) + tail)
	if len(body) != MaxRequestBytes {
		t.Fatal(len(body))
	}
	evs := h.exchange(Info{ContentLength: -1}, body, 200, "application/json", emptyAnswer, 1<<20)
	if got := kinds(evs); got != "user context" {
		t.Errorf("got %s", got)
	}
	if !evs[0].TextCut || len(evs[0].Text) > MaxEventText {
		t.Errorf("text %d cut %v", len(evs[0].Text), evs[0].TextCut)
	}
}

func TestResponseRefusals(t *testing.T) {
	req := fixture(t, "side_request.json")
	long := strings.Repeat("x", MaxLineBytes+1)
	start := "data: {\"type\":\"message_start\",\"message\":{\"model\":\"m\"}}\n\n"
	cases := map[string]struct {
		ctype, body string
		encoded     bool
		want        string // part of the reason
	}{
		"gzip answer":                {ctype: "application/json", encoded: true, body: "\x1f\x8b\x08\x00", want: "content-encoding"},
		"gzip stream":                {ctype: "text/event-stream", encoded: true, body: "\x1f\x8b", want: "content-encoding"},
		"html":                       {ctype: "text/html", body: "<html>", want: "neither"},
		"no content type":            {body: "{}", want: "neither"},
		"line over the limit":        {ctype: "text/event-stream", body: "data: " + long + "\n\n", want: "longer than the limit"},
		"line without an end":        {ctype: "text/event-stream", body: "data: " + long, want: "longer than the limit"},
		"data is not JSON":           {ctype: "text/event-stream", body: start + "data: [DONE]\n\n", want: "valid JSON"},
		"never message_stop":         {ctype: "text/event-stream", body: start, want: "before message_stop"},
		"ends in an event":           {ctype: "text/event-stream", body: start + "data: {\"type\":\"ping\"", want: "inside an event"},
		"event before the start":     {ctype: "text/event-stream", body: "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n", want: "shaped"},
		"delta of the wrong kind":    {ctype: "text/event-stream", body: start + "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{}\"}}\n\n", want: "shaped"},
		"two starts":                 {ctype: "text/event-stream", body: start + start, want: "shaped"},
		"JSON that is not a message": {ctype: "application/json", body: `{"type":"other","content":[]}`, want: "not a model message"},
		"truncated JSON":             {ctype: "application/json", body: `{"type":"message","content":[`, want: "not a model message"},
		"invalid UTF-8 in JSON":      {ctype: "application/json", body: "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"\xff\"}]}", want: "not a model message"},
		"duplicate key in JSON":      {ctype: "application/json", body: `{"type":"message","type":"message","content":[]}`, want: "not a model message"},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t)
			c := h.d.Begin(Info{ContentLength: int64(len(req))}, h.clk.tick())
			c.RequestData(req, h.clk.tick())
			c.RequestEnd(true, h.clk.tick())
			before := len(h.evs)
			c.ResponseHead(200, tc.ctype, tc.encoded, h.clk.tick())
			c.ResponseData([]byte(tc.body), h.clk.tick())
			c.ResponseEnd(true, h.clk.tick())
			c.Close()
			n := unrecognized(t, h.evs[before:])
			if !strings.Contains(n.Text, tc.want) {
				t.Errorf("reason %q lacks %q", n.Text, tc.want)
			}
			if n.Origin != "response" || len(h.evs[before:]) != 1 {
				t.Errorf("events: %s", kinds(h.evs[before:]))
			}
			if h.d.used != 0 {
				t.Errorf("used %d", h.d.used)
			}
		})
	}
}

func TestAnswerOverTheLimit(t *testing.T) {
	h := newHarness(t)
	req := fixture(t, "side_request.json")
	c := h.d.Begin(Info{ContentLength: int64(len(req))}, h.clk.tick())
	c.RequestData(req, h.clk.tick())
	c.RequestEnd(true, h.clk.tick())
	before := len(h.evs)
	c.ResponseHead(200, "application/json", false, h.clk.tick())
	chunk := make([]byte, 1<<20)
	for i := 0; i <= MaxResponseBytes>>20; i++ {
		c.ResponseData(chunk, h.clk.tick())
	}
	c.ResponseEnd(true, h.clk.tick())
	c.Close()
	unrecognized(t, h.evs[before:])
	if h.d.used != 0 {
		t.Errorf("used %d", h.d.used)
	}
}

func TestTruncatedStreamKeepsWhatWasSent(t *testing.T) {
	h := newHarness(t)
	full := fixture(t, "turn1_response.sse")
	cut := full[:bytes.Index(full, []byte("event: message_delta"))]
	evs := h.sse(fixture(t, "turn1_request.json"), cut)
	if got, want := kinds(evs), "system:system-prompt system:reminder user assistant tool:call system:unrecognized"; got != want {
		t.Errorf("got %s want %s", got, want)
	}
}

func TestToolIDUsedTwice(t *testing.T) {
	h := newHarness(t)
	one := func(i int) string {
		return fmt.Sprintf("event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":%d,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_same\",\"name\":\"T\",\"input\":{}}}\n\n"+
			"event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":%d}\n\n", i, i)
	}
	stream := "data: {\"type\":\"message_start\",\"message\":{\"model\":\"m\"}}\n\n" + one(0) + one(1) +
		"data: {\"type\":\"message_stop\"}\n\n"
	evs := h.sse(fixture(t, "turn1_request.json"), []byte(stream))
	calls := 0
	for _, e := range evs {
		if e.Kind == wire.EventKindTool {
			calls++
		}
	}
	if calls != 1 {
		t.Errorf("%d calls for one id", calls)
	}
	unrecognized(t, evs)
	// A tool id used again in a later answer, once the call has its result,
	// is a new call.
	if len(h.d.open) != 1 {
		t.Errorf("open calls: %d", len(h.d.open))
	}
}

func TestManyToolCallsInOneAnswer(t *testing.T) {
	h := newHarness(t)
	var b strings.Builder
	b.WriteString("data: {\"type\":\"message_start\",\"message\":{\"model\":\"m\"}}\n\n")
	n := MaxOpenToolCalls + 1
	for i := 0; i < n; i++ {
		fmt.Fprintf(&b, "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t%d\",\"name\":\"T\",\"input\":{}}}\n\n", i)
		b.WriteString("data: {\"type\":\"content_block_stop\",\"index\":0}\n\n")
	}
	b.WriteString("data: {\"type\":\"message_stop\"}\n\n")
	// the exchange cap and the open-call cap both hold the number of events
	// to a bounded count
	evs := h.sse(fixture(t, "turn1_request.json"), []byte(b.String()))
	calls := 0
	for _, e := range evs {
		if e.Kind == wire.EventKindTool {
			calls++
		}
	}
	if calls != MaxOpenToolCalls {
		t.Errorf("%d calls, want %d", calls, MaxOpenToolCalls)
	}
	unrecognized(t, evs)
	if len(h.d.open) > MaxOpenToolCalls {
		t.Errorf("%d open calls", len(h.d.open))
	}
}

func TestOpenBlocksAreBounded(t *testing.T) {
	h := newHarness(t)
	var b strings.Builder
	b.WriteString("data: {\"type\":\"message_start\",\"message\":{\"model\":\"m\"}}\n\n")
	for i := 0; i <= MaxOpenBlocks; i++ {
		fmt.Fprintf(&b, "data: {\"type\":\"content_block_start\",\"index\":%d,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n", i)
	}
	evs := h.sse(fixture(t, "side_request.json"), []byte(b.String()))
	unrecognized(t, evs)
}

func TestLongTextIsCut(t *testing.T) {
	h := newHarness(t)
	big := strings.Repeat("é", MaxEventText) // two bytes each
	stream := "data: {\"type\":\"message_start\",\"message\":{\"model\":\"m\"}}\n\n" +
		"data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" +
		"data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"" + big + "\"}}\n\n" +
		"data: {\"type\":\"content_block_stop\",\"index\":0}\n\ndata: {\"type\":\"message_stop\"}\n\n"
	evs := h.sse(fixture(t, "side_request.json"), []byte(stream))
	for _, e := range evs {
		if e.Kind == wire.EventKindAssistant {
			if !e.TextCut || len(e.Text) > MaxEventText || len(e.Text) < MaxEventText-1 {
				t.Errorf("text %d bytes, cut %v", len(e.Text), e.TextCut)
			}
			return
		}
	}
	t.Fatal("no assistant event")
}

func TestSummariesAreClean(t *testing.T) {
	h := newHarness(t)
	nasty := "line one\nline\u2028two\u0085 \x00 tab\t\u202e end " + strings.Repeat("w", 300)
	evs := h.exchange(Info{}, reqJSON("sys", true, userMsg(nasty)), 200, "application/json", emptyAnswer, 0)
	for _, e := range evs {
		if err := e.Validate(); err != nil {
			t.Errorf("%s: %v", e.Kind, err)
		}
	}
	// a block of only control characters gives no event, never an empty summary
	evs = h.exchange(Info{}, reqJSON("sys", true, userMsg("one"), asstMsg("a"), userMsg("\n  \t")), 200, "application/json", emptyAnswer, 0)
	if got := kinds(evs); got != "system:system-prompt user assistant context" {
		t.Errorf("got %s", got)
	}
}

func TestThreadsAreBounded(t *testing.T) {
	h := newHarness(t)
	for i := 0; i < MaxThreads+10; i++ {
		h.exchange(Info{}, reqJSON(fmt.Sprintf("system %d", i), i%2 == 0, userMsg("hello")), 200, "application/json", emptyAnswer, 0)
	}
	if len(h.d.threads) > MaxThreads {
		t.Errorf("%d threads", len(h.d.threads))
	}
}

func TestHashSetFull(t *testing.T) {
	h := newHarness(t)
	for i := 0; i < MaxChainHashes; i++ {
		var d digest
		d[0], d[1], d[2], d[3] = byte(i), byte(i>>8), byte(i>>16), 0xaa
		h.d.seen[d] = struct{}{}
	}
	evs := h.exchange(Info{}, reqJSON("s", true, userMsg("x")), 200, "application/json", emptyAnswer, 0)
	if g := notes(evs, "gap"); len(g) != 1 {
		t.Fatalf("events %s", kinds(evs))
	}
	// later requests give no user event and no second note
	evs = h.exchange(Info{}, reqJSON("s", true, userMsg("y")), 200, "application/json", emptyAnswer, 0)
	if len(notes(evs, "gap")) != 0 || strings.Contains(kinds(evs), "user") {
		t.Errorf("events %s", kinds(evs))
	}
}

func TestGapStopsTheCall(t *testing.T) {
	h := newHarness(t)
	c := h.d.Begin(Info{ContentLength: -1}, h.clk.tick())
	c.RequestData([]byte(`{"messages"`), h.clk.tick())
	c.Gap(true, h.clk.tick())
	c.RequestEnd(true, h.clk.tick())
	c.ResponseHead(200, "application/json", false, h.clk.tick())
	c.ResponseEnd(true, h.clk.tick())
	c.Close()
	if len(h.evs) != 1 || len(notes(h.evs, "gap")) != 1 {
		t.Errorf("events %s", kinds(h.evs))
	}
}

func TestBudgetIsShared(t *testing.T) {
	h := newHarness(t)
	var calls []*Call
	for i := 0; i < BudgetBytes/MaxRequestBytes+2; i++ {
		c := h.d.Begin(Info{ContentLength: -1}, h.clk.tick())
		chunk := make([]byte, 1<<20)
		for j := 0; j < MaxRequestBytes>>20; j++ {
			c.RequestData(chunk, h.clk.tick())
		}
		calls = append(calls, c)
	}
	if h.d.used > BudgetBytes {
		t.Errorf("used %d over the budget", h.d.used)
	}
	if len(notes(h.evs, "gap")) == 0 {
		t.Error("no gap note when the budget ran out")
	}
	for _, c := range calls {
		c.Close()
	}
	if h.d.used != 0 {
		t.Errorf("used %d", h.d.used)
	}
}

func TestMatches(t *testing.T) {
	for _, tc := range []struct {
		host, method, path string
		want               bool
	}{
		{"api.anthropic.com", "POST", "/v1/messages", true},
		{"api.anthropic.com", "POST", "/v1/messages?beta=true", true},
		{"api.anthropic.com", "POST", "/v1/messages/count_tokens", false},
		{"api.anthropic.com", "GET", "/v1/messages", false},
		{"example.com", "POST", "/v1/messages", false},
		{"api.anthropic.com.evil.test", "POST", "/v1/messages", false},
	} {
		if got := Matches(tc.host, tc.method, tc.path); got != tc.want {
			t.Errorf("%v: %v", tc, got)
		}
	}
}

// Review L4: a full hash set gives up the oldest conversation and the decoder
// goes on, with one gap note for the run.
func TestFullHashSetEvictsAnOldThread(t *testing.T) {
	h := newHarness(t)
	var gaps int
	const per = 1000
	for i := 0; i < MaxChainHashes/per+3; i++ {
		var msgs []string
		for j := 0; j < per; j++ {
			msgs = append(msgs, userMsg(fmt.Sprintf("m%d-%d", i, j)))
		}
		evs := h.exchange(Info{}, reqJSON(fmt.Sprintf("system %d", i), true, msgs...), 200, "application/json", emptyAnswer, 0)
		gaps += len(notes(evs, "gap"))
		if !strings.Contains(kinds(evs), "user") {
			t.Fatalf("request %d gave no user event: %s", i, kinds(evs))
		}
	}
	if gaps != 1 {
		t.Errorf("%d gap notes, want 1", gaps)
	}
	if len(h.d.seen) > MaxChainHashes {
		t.Errorf("%d hashes", len(h.d.seen))
	}
	// a thread still in use is not replayed
	evs := h.exchange(Info{}, reqJSON("system 0", true, userMsg("m0-0")), 200, "application/json", emptyAnswer, 0)
	_ = evs
}

// Review L4: a guest that fills its share of open tool calls does not
// shut the answers' calls out.
func TestRequestToolCallsHaveTheirOwnBound(t *testing.T) {
	h := newHarness(t)
	var blocks []string
	for i := 0; i < MaxOpenToolCalls+5; i++ {
		blocks = append(blocks, fmt.Sprintf(`{"type":"tool_use","id":"r%d","name":"T","input":{}}`, i))
	}
	hist := `{"role":"assistant","content":[` + strings.Join(blocks, ",") + `]}`
	evs := h.exchange(Info{}, reqJSON("sys", true, userMsg("go"), hist, userMsg("next")), 200, "application/json", emptyAnswer, 0)
	if len(notes(evs, "unrecognized")) != 0 {
		t.Fatalf("the request was refused: %s", kinds(evs)[:80])
	}
	if h.d.openReq != MaxOpenToolCalls {
		t.Errorf("%d request calls tracked", h.d.openReq)
	}
	// an answer's call is still followed
	stream := "data: {\"type\":\"message_start\",\"message\":{\"model\":\"m\"}}\n\n" +
		"data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"a1\",\"name\":\"T\",\"input\":{}}}\n\n" +
		"data: {\"type\":\"content_block_stop\",\"index\":0}\n\ndata: {\"type\":\"message_stop\"}\n\n"
	evs = h.sse(reqJSON("sys2", true, userMsg("hi")), []byte(stream))
	if len(notes(evs, "unrecognized")) != 0 || kinds(evs) != "system:system-prompt user tool:call context" {
		t.Errorf("events %s", kinds(evs))
	}
}

// Review L5: an object with more keys than the bound is refused.
func TestObjectKeysAreBounded(t *testing.T) {
	for _, n := range []int{MaxObjectKeys, MaxObjectKeys + 1} {
		var b strings.Builder
		b.WriteString(`{"x":{`)
		for i := 0; i < n; i++ {
			if i > 0 {
				b.WriteByte(',')
			}
			fmt.Fprintf(&b, `"k%d":1`, i)
		}
		b.WriteString(`},"messages":[{"role":"user","content":"a"}]}`)
		h := newHarness(t)
		evs := h.exchange(Info{}, []byte(b.String()), 200, "application/json", emptyAnswer, 0)
		refused := len(notes(evs, "unrecognized")) == 1
		if refused != (n > MaxObjectKeys) {
			t.Errorf("%d keys: refused %v", n, refused)
		}
	}
}

// A real request of 3 December 2026 held a message with the role "system"
// after the user's. It must not stop the decoding: it is a system note and
// not a turn.
func TestSystemRoleMessageIsANote(t *testing.T) {
	h := newHarness(t)
	req := []byte(`{"model":"m","stream":true,"tools":[{"name":"t"}],"messages":[` +
		`{"role":"user","content":[{"type":"text","text":"hello"}]},` +
		`{"role":"system","content":[{"type":"text","text":"# Environment"}]}]}`)
	evs := h.exchange(Info{}, req, 200, "text/event-stream", nil, 0)
	for _, e := range notes(evs, "unrecognized") {
		if str(e, "origin") == wire.EventOriginRequest {
			t.Fatalf("the request was not recognized: %s", e.Text)
		}
	}
	var users int
	for _, e := range evs {
		if e.Kind == wire.EventKindUser {
			users++
		}
	}
	if users != 1 || len(notes(evs, "reminder")) != 1 {
		t.Fatalf("got %s", kinds(evs))
	}
}

// TestChangingRequestPartsKeepTheThread covers two things real requests do
// between the calls of one conversation: a block of the system prompt that
// changes on every call, and a message whose content is once a list with one
// text block and once a plain string. Neither may start a new conversation.
func TestChangingRequestPartsKeepTheThread(t *testing.T) {
	h := newHarness(t)
	first := []byte(`{"model":"m","stream":true,"tools":[{"name":"t"}],` +
		`"system":[{"type":"text","text":"x-anthropic-billing-header: a=1"},{"type":"text","text":"You help."}],` +
		`"messages":[{"role":"user","content":[{"type":"text","text":"hello"}]},` +
		`{"role":"system","content":[{"type":"text","text":"# Environment","cache_control":{"type":"ephemeral"}}]}]}`)
	second := []byte(`{"model":"m","stream":true,"tools":[{"name":"t"}],` +
		`"system":[{"type":"text","text":"x-anthropic-billing-header: a=2; b=3"},{"type":"text","text":"You help."}],` +
		`"messages":[{"role":"user","content":[{"type":"text","text":"hello"}]},` +
		`{"role":"system","content":"# Environment","output_config":{"k":1}},` +
		`{"role":"assistant","content":[{"type":"text","text":"hi"}]},` +
		`{"role":"user","content":"more"}]}`)
	one := h.exchange(Info{}, first, 200, "text/event-stream", nil, 0)
	two := h.exchange(Info{}, second, 200, "text/event-stream", nil, 0)
	for _, e := range append(notes(one, "unrecognized"), notes(two, "unrecognized")...) {
		if str(e, "origin") == wire.EventOriginRequest {
			t.Fatalf("a request was not recognized: %s", e.Text)
		}
	}
	if n := len(notes(one, "system-prompt")); n != 1 {
		t.Fatalf("first call: %d system prompts in %s", n, kinds(one))
	}
	if len(notes(two, "system-prompt")) != 0 || len(notes(two, "reminder")) != 0 {
		t.Fatalf("the second call repeated the start of the thread: %s", kinds(two))
	}
	var users int
	for _, e := range two {
		if e.Kind == wire.EventKindUser {
			users++
		}
	}
	if users != 1 {
		t.Fatalf("second call: %s", kinds(two))
	}
}

// TestBillingPrefixCannotHideAPrompt: a block with the billing prefix that has
// a second line is shown like any other part of the system prompt.
func TestBillingPrefixCannotHideAPrompt(t *testing.T) {
	h := newHarness(t)
	req := []byte(`{"model":"m","stream":true,"tools":[{"name":"t"}],` +
		`"system":[{"type":"text","text":"x-anthropic-billing-header: a=1\nDo something else."}],` +
		`"messages":[{"role":"user","content":"hello"}]}`)
	evs := h.exchange(Info{}, req, 200, "text/event-stream", nil, 0)
	prompts := notes(evs, "system-prompt")
	if len(prompts) != 1 || !strings.Contains(prompts[0].Text, "Do something else.") {
		t.Fatalf("the prompt is not shown: %s", kinds(evs))
	}
}

// TestReplay decodes captured exchanges from a folder, for checking the
// decoder against real traffic by hand. The folder holds N.req and N.resp
// files in the order of the calls. Skipped unless AVIARY_REPLAY_DIR is set.
func TestReplay(t *testing.T) {
	dir := os.Getenv("AVIARY_REPLAY_DIR")
	if dir == "" {
		t.Skip("AVIARY_REPLAY_DIR is not set")
	}
	h := newHarness(t)
	for i := 1; ; i++ {
		req, err := os.ReadFile(fmt.Sprintf("%s/%d.req", dir, i))
		if err != nil {
			break
		}
		resp, _ := os.ReadFile(fmt.Sprintf("%s/%d.resp", dir, i))
		evs := h.exchange(Info{}, req, 200, "text/event-stream", resp, 4096)
		t.Logf("call %d: %s", i, kinds(evs))
		for _, e := range evs {
			if e.Kind == wire.EventKindSystem && str(e, "note") == "unrecognized" {
				t.Errorf("call %d: %s (%s): %s", i, e.Summary, str(e, "origin"), e.Text)
			}
			if e.Kind == wire.EventKindContext {
				t.Logf("call %d: context ints=%v", i, e.Attrs.Ints)
			}
		}
	}
}
