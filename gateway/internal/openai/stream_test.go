package openai

import (
	"bytes"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

const toolsReq = `{"tools":[{"type":"function","name":"shell"}],"input":[{"role":"user","content":"go"}]}`

func data(s string) string { return "data: " + s + "\n\n" }

// stream runs one exchange with the fixed request and the given answer.
func (h *harness) stream(answer string) []wire.Event {
	h.t.Helper()
	evs := h.exchange([]byte(toolsReq), 200, "text/event-stream", []byte(answer), 0)
	// The request's own user event is not part of what the answer gave.
	if len(evs) > 0 && evs[0].Kind == wire.EventKindUser {
		evs = evs[1:]
	}
	return evs
}

// A full stream gives the thinking, the text, the tool call and the context
// event with the numbers of the call.
func TestFullStream(t *testing.T) {
	h := newHarness(t)
	evs := h.exchange(fixture(t, "turn1_request.json"), 200, "text/event-stream; charset=utf-8", fixture(t, "turn1_response.sse"), 3)
	ctx := evs[len(evs)-1]
	if ctx.Kind != wire.EventKindContext {
		t.Fatalf("%s", kinds(evs))
	}
	want := map[string]int64{"inputTokens": 400, "cacheReadTokens": 600, "outputTokens": 50, "contextTokens": 1050, "contextWindow": 400000}
	for k, v := range want {
		if ctx.Attrs.Ints[k] != v {
			t.Errorf("%s = %d, want %d (%v)", k, ctx.Attrs.Ints[k], v, ctx.Attrs.Ints)
		}
	}
	if ctx.Attrs.Strings["model"] != "gpt-5-codex" || ctx.Attrs.Strings["stopReason"] != "completed" || ctx.Attrs.Ints["durationMs"] <= 0 {
		t.Errorf("context %+v", ctx)
	}
	if !strings.HasPrefix(ctx.Summary, "gpt-5-codex: 1050 tokens") {
		t.Errorf("summary %q", ctx.Summary)
	}
}

// A stream whose done events carry no text is written from its deltas; a
// refusal is text of the answer.
func TestDeltasAndRefusal(t *testing.T) {
	h := newHarness(t)
	evs := h.stream(data(`{"type":"response.output_text.delta","output_index":0,"content_index":0,"delta":"ab"}`) +
		data(`{"type":"response.output_text.delta","output_index":0,"content_index":0,"delta":"cd"}`) +
		data(`{"type":"response.output_text.done","output_index":0,"content_index":0}`) +
		data(`{"type":"response.refusal.done","output_index":1,"content_index":0,"refusal":"no"}`) +
		completed("gpt-5", 3, 0, 2))
	if kinds(evs) != "assistant:text assistant:text context" || evs[0].Text != "abcd" || evs[1].Text != "no" {
		t.Fatalf("%s %+v", kinds(evs), evs)
	}
}

// An unknown event type gives one unrecognized note; the stream goes on and
// its known events are still written.
func TestUnknownEventIsSkipped(t *testing.T) {
	h := newHarness(t)
	evs := h.stream(data(`{"type":"response.future_thing","x":1}`) + data(`{"type":"response.another_thing"}`) +
		data(`{"type":"response.output_item.done","output_index":0,"item":{"type":"web_search_call","id":"w"}}`) +
		data(`{"type":"response.output_text.done","output_index":0,"content_index":0,"text":"hi"}`) +
		": a comment\n\nevent: ignored\ndata: {\"type\":\"response.in_progress\"}\n\n" + completed("m", 1, 0, 1))
	if kinds(evs) != "system:unrecognized assistant:text context" {
		t.Fatalf("%s", kinds(evs))
	}
}

// Malformed server-sent data ends the decoding with one unrecognized note.
func TestMalformedStream(t *testing.T) {
	deep := strings.Repeat("[", MaxDepth+1) + strings.Repeat("]", MaxDepth+1)
	var keys strings.Builder
	keys.WriteString(`{"type":"x"`)
	for i := 0; i <= MaxObjectKeys; i++ {
		fmt.Fprintf(&keys, `,"k%d":0`, i)
	}
	keys.WriteString("}")
	cases := map[string]string{
		"not JSON":              data(`{"type":`),
		"not an object":         data(`[1]`),
		"type not text":         data(`{"type":5}`),
		"over-deep":             data(`{"type":"response.in_progress","response":` + deep + `}`),
		"too many keys":         data(keys.String()),
		"invalid UTF-8":         data("{\"type\":\"response.output_text.delta\",\"delta\":\"\xff\"}"),
		"delta without index":   data(`{"type":"response.output_text.delta","delta":"a"}`),
		"done without index":    data(`{"type":"response.output_text.done","text":"a"}`),
		"item done, no item":    data(`{"type":"response.output_item.done","output_index":0}`),
		"item done, bad item":   data(`{"type":"response.output_item.done","item":{"type":"function_call","content":5}}`),
		"call without call_id":  data(`{"type":"response.output_item.done","item":{"type":"function_call","name":"x"}}`),
		"call id twice":         data(`{"type":"response.output_item.done","item":{"type":"function_call","call_id":"a","name":"x"}}`) + data(`{"type":"response.output_item.done","item":{"type":"function_call","call_id":"a","name":"x"}}`),
		"completed, no body":    data(`{"type":"response.completed"}`),
		"completed, bad usage":  data(`{"type":"response.completed","response":{"usage":5}}`),
		"line over the limit":   "data: " + strings.Repeat("a", MaxLineBytes) + "\n\n",
		"event over the limit":  strings.Repeat("data: "+strings.Repeat("a", MaxLineBytes/2)+"\n", 3) + "\n",
		"created, bad response": data(`{"type":"response.created","response":[]}`),
	}
	for name, s := range cases {
		h := newHarness(t)
		evs := h.stream(s)
		if n := notes(evs, "unrecognized"); len(n) != 1 || n[0].Origin != wire.EventOriginResponse {
			t.Errorf("%s: %s", name, kinds(evs))
		}
		if strings.Contains(kinds(evs), "context") {
			t.Errorf("%s: decoding went on: %s", name, kinds(evs))
		}
	}
}

// A cut stream gives one gap note: cut by an error, cut inside an event, and
// ended before response.completed.
func TestCutStreamGivesGap(t *testing.T) {
	full := string(fixture(t, "turn1_response.sse"))
	at := time.Unix(1_800_000_000, 0)
	for name, tc := range map[string]struct {
		body     string
		complete bool
	}{
		"error":           {full[:len(full)/2], false},
		"inside an event": {full[:len(full)-30], true},
		"before the end":  {full[:strings.Index(full, "event: response.completed")], true},
	} {
		h := newHarness(t)
		c := h.d.Begin(-1, "", false, at)
		c.RequestData(fixture(t, "turn1_request.json"), at)
		c.RequestEnd(true, at)
		c.ResponseHead(200, "text/event-stream", false, at)
		c.ResponseData([]byte(tc.body), at)
		c.ResponseEnd(tc.complete, at)
		c.Close()
		h.check()
		if g := notes(h.evs, "gap"); len(g) != 1 || h.evs[len(h.evs)-1].Attrs.Strings["note"] != "gap" {
			t.Errorf("%s: %s", name, kinds(h.evs))
		}
		if strings.Contains(kinds(h.evs), "context") {
			t.Errorf("%s: context from a cut stream", name)
		}
	}
	// A gap from the tee does the same.
	h := newHarness(t)
	c := h.d.Begin(-1, "", false, at)
	c.RequestData([]byte(toolsReq), at)
	c.RequestEnd(true, at)
	c.ResponseHead(200, "text/event-stream", false, at)
	c.ResponseData([]byte(full[:100]), at)
	c.Gap(false, at)
	c.ResponseData([]byte(full[100:]), at)
	c.ResponseEnd(true, at)
	c.Close()
	h.check()
	if kinds(h.evs) != "user system:gap" {
		t.Errorf("tee gap: %s", kinds(h.evs))
	}
}

// A flood of events is cut at the limit: server-sent events read, events
// written, open parts and tool calls without a result.
func TestFloods(t *testing.T) {
	var b strings.Builder
	for i := 0; i <= MaxStreamEvents; i++ {
		b.WriteString("data: {\"type\":\"response.in_progress\"}\n\n")
	}
	b.WriteString(completed("m", 1, 0, 1))
	h := newHarness(t)
	evs := h.stream(b.String())
	if kinds(evs) != "system:unrecognized" || !strings.Contains(evs[0].Text, "too many server-sent events") {
		t.Errorf("sse flood: %s %+v", kinds(evs), evs)
	}

	b.Reset()
	for i := 0; i <= MaxEventsPerExchange; i++ {
		b.WriteString(data(fmt.Sprintf(`{"type":"response.output_text.done","output_index":%d,"content_index":0,"text":"t"}`, i)))
	}
	b.WriteString(completed("m", 1, 0, 1))
	h = newHarness(t)
	evs = h.stream(b.String())
	if n := notes(evs, "unrecognized"); len(n) != 1 || !strings.Contains(n[0].Text, "too many events") || len(evs) > MaxEventsPerExchange+1 {
		t.Errorf("event flood: %d events", len(evs))
	}

	b.Reset()
	for i := 0; i <= MaxOpenParts; i++ {
		b.WriteString(data(fmt.Sprintf(`{"type":"response.output_text.delta","output_index":0,"content_index":%d,"delta":"t"}`, i)))
	}
	h = newHarness(t)
	evs = h.stream(b.String())
	if n := notes(evs, "unrecognized"); len(n) != 1 || !strings.Contains(n[0].Text, "open parts") {
		t.Errorf("open parts: %s", kinds(evs))
	}

	b.Reset()
	for i := 0; i <= MaxOpenToolCalls; i++ {
		b.WriteString(data(fmt.Sprintf(`{"type":"response.output_item.done","output_index":%d,"item":{"type":"function_call","call_id":"c%d","name":"s","arguments":"{}"}}`, i, i)))
	}
	h = newHarness(t)
	evs = h.stream(b.String())
	if n := notes(evs, "unrecognized"); len(n) != 1 || !strings.Contains(n[0].Text, "too many tool calls") || len(h.d.open) != MaxOpenToolCalls {
		t.Errorf("open calls: %d open", len(h.d.open))
	}
}

// An answer over MaxResponseBytes is not read further.
func TestStreamOverTheLimit(t *testing.T) {
	line := ": " + strings.Repeat("x", 1<<10) + "\n"
	chunk := []byte(strings.Repeat(line, (1<<20)/len(line)))
	h := newHarness(t)
	at := time.Unix(1_800_000_000, 0)
	c := h.d.Begin(-1, "", false, at)
	c.RequestData([]byte(toolsReq), at)
	c.RequestEnd(true, at)
	c.ResponseHead(200, "text/event-stream", false, at)
	for n := 0; n <= MaxResponseBytes; n += len(chunk) {
		c.ResponseData(chunk, at)
	}
	c.ResponseData([]byte(completed("m", 1, 0, 1)), at)
	c.ResponseEnd(true, at)
	c.Close()
	h.check()
	if kinds(h.evs) != "user system:unrecognized" {
		t.Errorf("%s", kinds(h.evs))
	}
}

// Model errors: an HTTP error body, a failed response, an error event. A key
// the provider quotes in its message is never written.
func TestModelErrors(t *testing.T) {
	const secret = "sk-proj-abcdSECRETwxyz"
	h := newHarness(t)
	evs := h.exchange([]byte(toolsReq), 401, "application/json",
		[]byte(`{"error":{"message":"Incorrect API key provided: `+secret+`. You can find your API key at https://platform.openai.com.","type":"invalid_request_error","param":null,"code":"invalid_api_key"}}`), 0)
	me := notes(evs, "model-error")
	if len(me) != 1 || me[0].Status != wire.EventStatusError || me[0].Attrs.Ints["httpStatus"] != 401 || !strings.HasPrefix(me[0].Text, "invalid_api_key: Incorrect API key") {
		t.Fatalf("%+v", evs)
	}
	evs = append(evs, h.stream(data(`{"type":"response.failed","response":{"status":"failed","error":{"code":"server_error","message":"Bearer `+secret+` went wrong"}}}`))...)
	evs = append(evs, h.stream(data(`{"type":"error","code":"rate_limit_exceeded","message":"slow down avx_ph_0123456789"}`))...)
	evs = append(evs, h.exchange([]byte(toolsReq), 500, "text/html", []byte("<html>"+secret+"</html>"), 0)...)
	if s := allText(t, evs); strings.Contains(s, "SECRET") || strings.Contains(s, "avx_ph_") {
		t.Fatalf("a key reached an event: %s", s)
	}
	if n := len(notes(evs, "model-error")); n != 4 {
		t.Fatalf("%d model errors: %s", n, kinds(evs))
	}
	// An encoded error answer is not read.
	at := time.Unix(1_800_000_000, 0)
	c := h.d.Begin(-1, "", false, at)
	c.RequestData([]byte(toolsReq), at)
	c.RequestEnd(true, at)
	c.ResponseHead(429, "application/json", true, at)
	c.ResponseData([]byte(`{"error":{"message":"`+secret+`"}}`), at)
	c.ResponseEnd(true, at)
	c.Close()
	h.check()
	if last := h.evs[len(h.evs)-1]; note(last) != "model-error" || last.Text != "" {
		t.Errorf("encoded error %+v", last)
	}
}

// An answer that is not streamed is one response object.
func TestJSONAnswer(t *testing.T) {
	h := newHarness(t)
	evs := h.exchange([]byte(toolsReq), 200, "application/json", []byte(`{"id":"r","object":"response","model":"gpt-5.1-codex","status":"incomplete",`+
		`"incomplete_details":{"reason":"max_output_tokens"},"output":[{"type":"reasoning","summary":[{"type":"summary_text","text":"think"}],"encrypted_content":"E"},`+
		`{"type":"message","role":"assistant","content":[{"type":"output_text","text":"answer","annotations":[]}]},`+
		`{"type":"function_call","call_id":"c","name":"shell","arguments":"{}"}],"usage":{"input_tokens":10,"output_tokens":5}}`), 0)
	if kinds(evs) != "user assistant:thinking assistant:text tool:call context" {
		t.Fatalf("%s", kinds(evs))
	}
	ctx := evs[4]
	if ctx.Attrs.Strings["stopReason"] != "max_output_tokens" || ctx.Attrs.Ints["contextWindow"] != 400000 || ctx.Attrs.Ints["inputTokens"] != 10 {
		t.Errorf("%+v", ctx)
	}
	if _, ok := ctx.Attrs.Ints["cacheReadTokens"]; ok {
		t.Errorf("cache without a count %+v", ctx.Attrs.Ints)
	}
	for name, body := range map[string]string{
		"not a response": `[1]`,
		"no output":      `{"model":"m"}`,
		"bad output":     `{"output":[{"type":5}]}`,
	} {
		h := newHarness(t)
		evs := h.exchange([]byte(toolsReq), 200, "application/json", []byte(body), 0)
		if len(notes(evs, "unrecognized")) != 1 {
			t.Errorf("%s: %s", name, kinds(evs))
		}
	}
}

// Usage: cached tokens are part of input_tokens, so inputTokens is the rest.
// A cached count over the input is not believed.
func TestUsage(t *testing.T) {
	h := newHarness(t)
	evs := h.stream(completed("o3", 100, 500, 1))
	ctx := evs[0].Attrs.Ints
	if ctx["inputTokens"] != 100 || ctx["contextTokens"] != 101 {
		t.Errorf("%v", ctx)
	}
	if _, ok := ctx["cacheReadTokens"]; ok {
		t.Errorf("%v", ctx)
	}
	if _, ok := ctx["contextWindow"]; ok {
		t.Errorf("an unknown model has a window: %v", ctx)
	}
}

func TestContextWindowTable(t *testing.T) {
	for model, want := range map[string]int64{
		"gpt-5": 400000, "gpt-5-codex": 400000, "gpt-5.1-codex-max": 400000,
		"gpt-50": 0, "gpt-4.1": 0, "o3": 0, "": 0, "xgpt-5": 0,
	} {
		if got := contextWindow(model); got != want {
			t.Errorf("%q: %d, want %d", model, got, want)
		}
	}
}

func TestScrubKeys(t *testing.T) {
	for in, want := range map[string]string{
		"plain words":                  "plain words",
		"key sk-abc. here":             "key [redacted] here",
		"Authorization: Bearer xyz ok": "Authorization: [redacted] [redacted] ok",
		"placeholder avx_ph_1":         "placeholder [redacted]",
	} {
		if got := string(scrubKeys([]byte(in))); got != want {
			t.Errorf("%q: %q, want %q", in, got, want)
		}
	}
	if !bytes.Equal(scrubKeys(nil), nil) {
		t.Error("nil")
	}
}
