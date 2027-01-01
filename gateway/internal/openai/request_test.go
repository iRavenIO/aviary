package openai

import (
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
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

func feed(b []byte, chunk int, fn func([]byte)) {
	if chunk <= 0 || chunk > len(b) {
		chunk = len(b)
	}
	for len(b) > 0 {
		n := min(chunk, len(b))
		fn(b[:n])
		b = b[n:]
	}
}

// check is what every exchange must leave: the budget given back and no
// event dropped by its own record check.
func (h *harness) check() {
	h.t.Helper()
	if h.d.used != 0 {
		h.t.Errorf("budget not given back: %d", h.d.used)
	}
	if n := h.d.Invalid(); n != 0 {
		h.t.Errorf("%d events failed their own check", n)
	}
}

// exchange runs one call and returns the events it gave.
func (h *harness) exchange(req []byte, status int, ctype string, resp []byte, chunk int) []wire.Event {
	h.t.Helper()
	before := len(h.evs)
	c := h.d.Begin(int64(len(req)), "", false, h.clk.tick())
	feed(req, chunk, func(p []byte) { c.RequestData(p, h.clk.tick()) })
	c.RequestEnd(true, h.clk.tick())
	c.ResponseHead(status, ctype, false, h.clk.tick())
	feed(resp, chunk, func(p []byte) { c.ResponseData(p, h.clk.tick()) })
	c.ResponseEnd(true, h.clk.tick())
	c.Close()
	h.check()
	return h.evs[before:]
}

// request runs a request with an empty finished answer, so only the request
// side gives events.
func (h *harness) request(req string) []wire.Event {
	h.t.Helper()
	return h.exchange([]byte(req), 200, "text/event-stream", []byte(completed("m", 1, 0, 1)), 0)
}

func completed(model string, in, cached, out int) string {
	return fmt.Sprintf("data: {\"type\":\"response.completed\",\"response\":{\"model\":%q,\"status\":\"completed\",\"usage\":"+
		"{\"input_tokens\":%d,\"input_tokens_details\":{\"cached_tokens\":%d},\"output_tokens\":%d}}}\n\n", model, in, cached, out)
}

func note(e wire.Event) string { return e.Attrs.Strings["note"] }

func notes(evs []wire.Event, n string) []wire.Event {
	var out []wire.Event
	for _, e := range evs {
		if e.Kind == wire.EventKindSystem && note(e) == n {
			out = append(out, e)
		}
	}
	return out
}

func kinds(evs []wire.Event) string {
	var s []string
	for _, e := range evs {
		k := e.Kind
		if n := note(e); n != "" {
			k += ":" + n
		}
		if p := e.Attrs.Strings["part"]; p != "" {
			k += ":" + p
		}
		if ph := e.Attrs.Strings["phase"]; ph != "" {
			k += ":" + ph
		}
		s = append(s, k)
	}
	return strings.Join(s, " ")
}

// allText is every event as JSON, to look for bytes that must never appear.
func allText(t *testing.T, evs []wire.Event) string {
	t.Helper()
	b, err := json.Marshal(evs)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

// Two turns of a Codex conversation: the second request repeats the first
// and adds the reasoning, the answer and the tool call it got back, and the
// tool result. Only the tool result is new.
func TestTurnsAndToolResult(t *testing.T) {
	for _, chunk := range []int{0, 1, 7, 64} {
		h := newHarness(t)
		evs := h.exchange(fixture(t, "turn1_request.json"), 200, "text/event-stream", fixture(t, "turn1_response.sse"), chunk)
		want := "system:system-prompt system:system-prompt user assistant:thinking assistant:text tool:call context"
		if got := kinds(evs); got != want {
			t.Fatalf("chunk %d: turn 1 %q, want %q", chunk, got, want)
		}
		if evs[0].Text != "You are Codex, a coding agent." || evs[1].Text != "Sandbox: workspace-write" || evs[2].Text != "List the files" {
			t.Errorf("request events %+v", evs[:3])
		}
		if evs[3].Text != "Need to list the files." || evs[4].Text != "I will run ls." || evs[4].Attrs.Strings["model"] != "gpt-5-codex" {
			t.Errorf("answer events %+v", evs[3:5])
		}
		call := evs[5]
		if call.ToolUseID != "call_1" || call.Status != wire.EventStatusRunning || call.Attrs.Strings["tool"] != "shell" || call.Text != `{"command":["ls"]}` {
			t.Errorf("tool call %+v", call)
		}
		thread := evs[0].Attrs.Strings["thread"]
		for _, e := range evs {
			if e.Attrs.Strings["thread"] != thread || len(thread) != 8 {
				t.Fatalf("thread %q on %+v", thread, e)
			}
			if _, side := e.Attrs.Ints["side"]; side {
				t.Fatalf("a request with tools is a side call: %+v", e)
			}
		}
		if evs[2].Attrs.Ints["turn"] != 1 {
			t.Errorf("turn %v", evs[2].Attrs.Ints)
		}

		evs = h.exchange(fixture(t, "turn2_request.json"), 200, "text/event-stream", fixture(t, "turn2_response.sse"), chunk)
		if got := kinds(evs); got != "tool:result assistant:text context" {
			t.Fatalf("chunk %d: turn 2 %q", chunk, got)
		}
		res := evs[0]
		if res.ToolUseID != "call_1" || res.Attrs.Strings["tool"] != "shell" || res.Text != "a.txt\nb.txt" || res.Attrs.Ints["durationMs"] <= 0 {
			t.Errorf("tool result %+v", res)
		}
		if res.Attrs.Strings["thread"] != thread {
			t.Errorf("turn 2 is in thread %q, want %q", res.Attrs.Strings["thread"], thread)
		}
		if len(h.d.open) != 0 || h.d.openReq != 0 {
			t.Errorf("open calls %v, %d", h.d.open, h.d.openReq)
		}
	}
}

// The encrypted reasoning is never written: not from the request, not from
// the stream, and not on a thread the decoder meets for the first time,
// where the request's reasoning is written as thinking.
func TestEncryptedContentNeverStored(t *testing.T) {
	const marker = "EncryptedReasoningMarker"
	h := newHarness(t)
	evs := h.exchange(fixture(t, "turn2_request.json"), 200, "text/event-stream", fixture(t, "turn1_response.sse"), 5)
	got := kinds(evs)
	if !strings.Contains(got, "assistant:thinking") || !strings.Contains(got, "tool:call") {
		t.Fatalf("a new thread is not written from its request: %s", got)
	}
	evs = append(evs, h.exchange([]byte(`{"input":[{"type":"reasoning","summary":[],"encrypted_content":"x`+marker+`"},{"role":"user","content":"hi"}]}`),
		200, "application/json", []byte(`{"model":"gpt-5","status":"completed","output":[{"type":"reasoning","summary":[{"type":"summary_text","text":"t"}],"encrypted_content":"y`+marker+`"}]}`), 0)...)
	if s := allText(t, evs); strings.Contains(s, marker) {
		t.Fatalf("encrypted content reached an event: %s", s)
	}
	// The digest of a reasoning item does not depend on it either.
	a, err1 := readItem([]byte(`{"type":"reasoning","summary":[],"encrypted_content":"a"}`), 0)
	b, err2 := readItem([]byte(`{"type":"reasoning","summary":[],"encrypted_content":"b"}`), 0)
	if err1 != nil || err2 != nil || a.digest != b.digest {
		t.Errorf("reasoning digest depends on the encrypted content: %v %v", err1, err2)
	}
}

// A changed instruction or a changed first item is another conversation: a
// thread of its own, with its system prompt again. The same prefix is the
// same thread and gives no event twice.
func TestThreadSplitOnChangedPrefix(t *testing.T) {
	h := newHarness(t)
	const tools = `"tools":[{"type":"function","name":"shell"}]`
	base := h.request(`{"instructions":"A",` + tools + `,"input":[{"role":"user","content":"one"}]}`)
	again := h.request(`{"instructions":"A",` + tools + `,"input":[{"role":"user","content":"one"},{"role":"assistant","content":"ok"},{"role":"user","content":"two"}]}`)
	otherSys := h.request(`{"instructions":"B",` + tools + `,"input":[{"role":"user","content":"one"}]}`)
	otherFirst := h.request(`{"instructions":"A",` + tools + `,"input":[{"role":"user","content":"zero"}]}`)
	th := func(evs []wire.Event) string { return evs[0].Attrs.Strings["thread"] }
	if kinds(base) != "system:system-prompt user context" || kinds(again) != "user context" {
		t.Fatalf("same prefix: %s / %s", kinds(base), kinds(again))
	}
	if again[0].Text != "two" || again[0].Attrs.Ints["turn"] != 2 || th(again) != th(base) {
		t.Errorf("second turn %+v", again[0])
	}
	if kinds(otherSys) != "system:system-prompt user context" || th(otherSys) == th(base) || otherSys[0].Text != "B" {
		t.Errorf("changed instructions: %s in %s", kinds(otherSys), th(otherSys))
	}
	if kinds(otherFirst) != "system:system-prompt user context" || th(otherFirst) == th(base) || th(otherFirst) == th(otherSys) {
		t.Errorf("changed first item: %s in %s", kinds(otherFirst), th(otherFirst))
	}
	// A request without tools is a side call.
	side := h.request(`{"input":"title please"}`)
	if kinds(side) != "user context" || side[0].Attrs.Ints["side"] != 1 || side[0].Text != "title please" {
		t.Errorf("side call %s %+v", kinds(side), side)
	}
}

// Every bound of the request side ends in one note and gives the budget
// back.
func TestRequestRefusals(t *testing.T) {
	deep := strings.Repeat("[", MaxDepth+1) + strings.Repeat("]", MaxDepth+1)
	var keys strings.Builder
	keys.WriteString(`{"input":"x"`)
	for i := 0; i <= MaxObjectKeys; i++ {
		fmt.Fprintf(&keys, `,"k%d":0`, i)
	}
	keys.WriteString("}")
	cases := map[string]string{
		"not JSON":             `{"input":`,
		"no input":             `{"model":"m"}`,
		"input of numbers":     `{"input":5}`,
		"empty input":          `{"input":[]}`,
		"over-deep JSON":       `{"input":` + deep + `}`,
		"over-deep item":       `{"input":[{"role":"user","content":[{"type":"input_text","text":"a","x":` + deep + `}]}]}`,
		"too many keys":        keys.String(),
		"duplicate key":        `{"input":"a","input":"b"}`,
		"invalid UTF-8":        "{\"input\":\"\xff\"}",
		"lone surrogate":       `{"input":"\ud800"}`,
		"trailing bytes":       `{"input":"a"} x`,
		"instructions number":  `{"instructions":5,"input":"a"}`,
		"item type a number":   `{"input":[{"type":5}]}`,
		"content an object":    `{"input":[{"role":"user","content":{}}]}`,
		"tool call without id": `{"tools":[1],"input":[{"type":"function_call","name":"x","arguments":"{}"}]}`,
		"tool result id space": `{"input":[{"type":"function_call_output","call_id":"a b","output":"x"}]}`,
	}
	for name, body := range cases {
		h := newHarness(t)
		evs := h.request(body)
		if n := notes(evs, "unrecognized"); len(n) != 1 || n[0].Origin != wire.EventOriginRequest {
			t.Errorf("%s: %s", name, kinds(evs))
		}
	}
}

// The size bounds: a declared length over the limit, a body over it, an
// encoded body and a body that ended early are not decoded.
func TestRequestLimits(t *testing.T) {
	at := time.Unix(1_800_000_000, 0)
	run := func(name string, fn func(h *harness, c *Call)) {
		h := newHarness(t)
		c := h.d.Begin(-1, "", false, at)
		if name == "declared" {
			c = h.d.Begin(MaxRequestBytes+1, "", false, at)
		}
		if name == "encoded" {
			c = h.d.Begin(10, "", true, at)
		}
		fn(h, c)
		c.Close()
		h.check()
		if n := notes(h.evs, "unrecognized"); len(n) != 1 || len(h.evs) != 1 {
			t.Errorf("%s: %s", name, kinds(h.evs))
		}
	}
	body := []byte(`{"input":"secret prompt"}`)
	run("declared", func(h *harness, c *Call) { c.RequestData(body, at); c.RequestEnd(true, at) })
	run("encoded", func(h *harness, c *Call) { c.RequestData(body, at); c.RequestEnd(true, at) })
	run("ended early", func(h *harness, c *Call) { c.RequestData(body, at); c.RequestEnd(false, at) })
	run("over the limit", func(h *harness, c *Call) {
		big := make([]byte, MaxRequestBytes/4)
		for i := 0; i < 4; i++ {
			c.RequestData(big, at)
		}
		c.RequestData([]byte("x"), at)
		c.RequestEnd(true, at)
	})
	// A gap from the tee stops the call with one gap note.
	h := newHarness(t)
	c := h.d.Begin(-1, "", false, at)
	c.RequestData(body[:5], at)
	c.Gap(true, at)
	c.RequestData(body[5:], at)
	c.RequestEnd(true, at)
	c.Close()
	h.check()
	if kinds(h.evs) != "system:gap" {
		t.Errorf("gap: %s", kinds(h.evs))
	}
}

// An item type the decoder does not know gives one unrecognized note and is
// skipped; the items around it are decoded.
func TestUnknownItemType(t *testing.T) {
	h := newHarness(t)
	evs := h.request(`{"input":[{"type":"item_reference","id":"x"},{"type":"web_search_call","id":"y"},{"role":"critic","content":"z"},{"role":"user","content":"hello"}]}`)
	if kinds(evs) != "system:unrecognized user context" || evs[1].Text != "hello" {
		t.Fatalf("%s", kinds(evs))
	}
}

// More conversations than MaxThreads: the oldest are given up, the table
// stays bounded, and nothing breaks.
func TestTooManyThreads(t *testing.T) {
	h := newHarness(t)
	for i := 0; i < 3*MaxThreads; i++ {
		evs := h.request(fmt.Sprintf(`{"tools":[1],"input":[{"role":"user","content":"conversation %d"}]}`, i))
		if kinds(evs) != "user context" {
			t.Fatalf("request %d: %s", i, kinds(evs))
		}
	}
	if len(h.d.threads) > MaxThreads {
		t.Fatalf("%d threads", len(h.d.threads))
	}
}

// A guest that sends a flood of tool calls without results fills only its
// own share of the open table: the calls are shown but not followed.
func TestRequestOpenCallFlood(t *testing.T) {
	var b strings.Builder
	b.WriteString(`{"tools":[1],"input":[{"role":"user","content":"go"}`)
	for i := 0; i <= MaxOpenToolCalls; i++ {
		fmt.Fprintf(&b, `,{"type":"function_call","call_id":"c%d","name":"shell","arguments":"{}"}`, i)
	}
	b.WriteString("]}")
	h := newHarness(t)
	evs := h.request(b.String())
	if len(notes(evs, "unrecognized")) != 0 {
		t.Fatalf("%+v", notes(evs, "unrecognized"))
	}
	if h.d.openReq != MaxOpenToolCalls || len(h.d.open) != MaxOpenToolCalls {
		t.Fatalf("open %d, from requests %d", len(h.d.open), h.d.openReq)
	}
	// The answer still has its own room.
	evs = h.exchange([]byte(`{"tools":[1],"input":"next"}`), 200, "text/event-stream",
		[]byte(`data: {"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","call_id":"a1","name":"shell","arguments":"{}"}}`+"\n\n"+completed("m", 1, 0, 1)), 0)
	if !strings.Contains(kinds(evs), "tool:call") || len(notes(evs, "unrecognized")) != 0 {
		t.Fatalf("answer call: %s", kinds(evs))
	}
}

// Tool results of every kind join their call by call_id; a local shell
// output may name the call by id.
func TestToolResultKinds(t *testing.T) {
	h := newHarness(t)
	evs := h.request(`{"tools":[1],"input":[{"role":"user","content":"go"},` +
		`{"type":"custom_tool_call","call_id":"c1","name":"apply_patch","input":"*** Begin Patch"},` +
		`{"type":"local_shell_call","call_id":"c2","action":{"type":"exec","command":["ls"]}},` +
		`{"type":"function_call_output","call_id":"c0","output":[{"type":"input_text","text":"t"},{"type":"input_image","image_url":"data:x"}]}]}`)
	if kinds(evs) != "user tool:call tool:call tool:result context" {
		t.Fatalf("%s", kinds(evs))
	}
	if evs[1].Attrs.Strings["tool"] != "apply_patch" || evs[1].Text != "*** Begin Patch" || evs[2].Attrs.Strings["tool"] != localShellTool {
		t.Errorf("calls %+v", evs[1:3])
	}
	if evs[3].Text != "t\n[input_image]" || evs[3].Attrs.Strings["tool"] != "" {
		t.Errorf("result %+v", evs[3])
	}
	evs = h.request(`{"tools":[1],"input":[{"role":"user","content":"go"},` +
		`{"type":"custom_tool_call","call_id":"c1","name":"apply_patch","input":"*** Begin Patch"},` +
		`{"type":"local_shell_call","call_id":"c2","action":{"type":"exec","command":["ls"]}},` +
		`{"type":"function_call_output","call_id":"c0","output":[{"type":"input_text","text":"t"},{"type":"input_image","image_url":"data:x"}]},` +
		`{"type":"custom_tool_call_output","call_id":"c1","output":"done"},{"type":"local_shell_call_output","id":"c2","output":"x"}]}`)
	if kinds(evs) != "tool:result tool:result context" || evs[0].Attrs.Strings["tool"] != "apply_patch" || evs[1].Attrs.Strings["tool"] != localShellTool {
		t.Fatalf("%s %+v", kinds(evs), evs)
	}
	if len(h.d.open) != 0 {
		t.Errorf("open %v", h.d.open)
	}
}

// The decoder reads no header and keeps no field it does not use, so a key
// in an unknown field never reaches an event.
func TestNoSecretFromTheRequest(t *testing.T) {
	const secret = "sk-proj-SECRETVALUE123"
	h := newHarness(t)
	evs := h.request(`{"api_key":"` + secret + `","metadata":{"authorization":"Bearer ` + secret + `"},"input":"hi"}`)
	if s := allText(t, evs); strings.Contains(s, "SECRETVALUE") {
		t.Fatalf("a secret reached an event: %s", s)
	}
}
