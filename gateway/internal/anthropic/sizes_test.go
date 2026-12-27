package anthropic

import (
	"math"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

var sizeKeys = []string{
	keySystemPromptBytes, keyToolDefsBytes, keyMcpToolDefsBytes, keyUserTextBytes,
	keyAgentTextBytes, keyToolCallsBytes, keyToolResultsBytes, keyRemindersBytes, keyOtherBytes,
}

func contextEvent(t *testing.T, evs []wire.Event) wire.Event {
	t.Helper()
	for _, e := range evs {
		if e.Kind == wire.EventKindContext {
			return e
		}
	}
	t.Fatalf("no context event in %s", kinds(evs))
	return wire.Event{}
}

func noSizes(t *testing.T, e wire.Event) {
	t.Helper()
	for _, k := range sizeKeys {
		if _, ok := e.Attrs.Ints[k]; ok {
			t.Errorf("%s is set to %d; want no sizes", k, e.Attrs.Ints[k])
		}
	}
}

// An ordinary request with every kind of part gives the expected number for
// each part, and the event carries numbers only: no text and no name of the
// request reaches it.
func TestContextSplitSizes(t *testing.T) {
	h := newHarness(t)
	toolA := `{"name":"Bash","input_schema":{"type":"object"},"cache_control":{"type":"ephemeral"}}`
	toolB := `{"name":"mcp__srv__do"}`
	reminder := "<system-reminder>r</system-reminder>"
	image := `{"type":"image","source":{"type":"base64","media_type":"image/png","data":"QUJD"}}`
	inner := `{"type":"image","source":{"type":"base64","media_type":"image/png","data":"WFla"}}`
	doc := `{"type":"document","source":{"type":"text","data":"secretdoc"}}`
	redacted := `{"type":"redacted_thinking","data":"zzz"}`
	body := `{"model":"m","system":[{"type":"text","text":"SYS","cache_control":{"type":"ephemeral"}},` +
		`{"type":"text","text":"x-anthropic-billing-header: a"}],` +
		`"tools":[ ` + toolA + ` , ` + toolB + ` ],"messages":[` +
		`{"role":"user","content":[{"type":"text","text":"hello"},{"type":"text","text":` + jsonStr(reminder) + `},` + image + `]},` +
		`{"role":"assistant","content":[{"type":"thinking","thinking":"hm","signature":"sig"},` + redacted + `,` +
		`{"type":"text","text":"ok"},{"type":"tool_use","id":"t1","name":"Bash","input":{"a":1}}]},` +
		`{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":[` +
		`{"type":"text","text":"out1"},{"type":"text","text":"out2"},` + inner + `]},` + doc + `]},` +
		`{"role":"system","content":"note"}]}`
	evs := h.exchange(Info{}, []byte(body), 200, "application/json", emptyAnswer, 3)
	e := contextEvent(t, evs)
	want := map[string]int64{
		keySystemPromptBytes: 3,
		keyToolDefsBytes:     int64(len(toolA)),
		keyMcpToolDefsBytes:  int64(len(toolB)),
		keyUserTextBytes:     5,
		keyAgentTextBytes:    4,
		keyToolCallsBytes:    int64(len("Bash") + len(`{"a":1}`)),
		keyToolResultsBytes:  8,
		keyRemindersBytes:    int64(len(reminder) + len("note")),
		keyOtherBytes:        int64(len(image) + len(redacted) + len(inner) + len(doc)),
	}
	for k, v := range want {
		if got, ok := e.Attrs.Ints[k]; !ok || got != v {
			t.Errorf("%s = %d (set %v), want %d", k, got, ok, v)
		}
	}
	if err := e.Validate(); err != nil {
		t.Fatal(err)
	}
	// Sizes only: exactly these keys, and nothing of the request's text.
	ints := map[string]bool{"contextWindow": true, "durationMs": true, "inputTokens": true,
		"outputTokens": true, "contextTokens": true, "turn": true}
	for _, k := range sizeKeys {
		ints[k] = true
	}
	for k := range e.Attrs.Ints {
		if !ints[k] {
			t.Errorf("unexpected number %s", k)
		}
	}
	if len(e.Attrs.Ints) != len(ints) {
		t.Errorf("numbers %v", e.Attrs.Ints)
	}
	strs := map[string]bool{"model": true, "thread": true, "cacheState": true}
	for k, v := range e.Attrs.Strings {
		if !strs[k] {
			t.Errorf("unexpected string %s=%q", k, v)
		}
	}
	for _, secret := range []string{"Bash", "mcp__srv__do", "hello", "secretdoc", "SYS", "out1"} {
		for _, v := range append([]string{e.Summary, e.Text}, e.Attrs.Strings["model"], e.Attrs.Strings["thread"]) {
			if strings.Contains(v, secret) {
				t.Errorf("the context event holds %q", secret)
			}
		}
	}
}

// Ordinary shapes the counter must read the same way.
func TestContextSplitShapes(t *testing.T) {
	cases := map[string]struct {
		body string
		want map[string]int64
	}{
		"system as a string": {
			body: `{"system":"abc","messages":[{"role":"user","content":"hi"}]}`,
			want: map[string]int64{keySystemPromptBytes: 3, keyUserTextBytes: 2},
		},
		"mcp__ exactly": {
			body: `{"tools":[{"name":"mcp__"}],"messages":[{"role":"user","content":"hi"}]}`,
			want: map[string]int64{keyMcpToolDefsBytes: int64(len(`{"name":"mcp__"}`))},
		},
		"mcp_ is not mcp": {
			body: `{"tools":[{"name":"mcp_x"}],"messages":[{"role":"user","content":"hi"}]}`,
			want: map[string]int64{keyToolDefsBytes: int64(len(`{"name":"mcp_x"}`)), keyMcpToolDefsBytes: 0},
		},
		"upper case MCP is not mcp": {
			body: `{"tools":[{"name":"MCP__x"}],"messages":[{"role":"user","content":"hi"}]}`,
			want: map[string]int64{keyToolDefsBytes: int64(len(`{"name":"MCP__x"}`))},
		},
		"empty name": {
			body: `{"tools":[{"name":""}],"messages":[{"role":"user","content":"hi"}]}`,
			want: map[string]int64{keyToolDefsBytes: int64(len(`{"name":""}`))},
		},
		"name after a nested field": {
			body: `{"tools":[{"input_schema":{"a":[[["x"]]]},"name":"mcp__q"}],"messages":[{"role":"user","content":"hi"}]}`,
			want: map[string]int64{keyMcpToolDefsBytes: int64(len(`{"input_schema":{"a":[[["x"]]]},"name":"mcp__q"}`))},
		},
		"nested tool result": {
			body: `{"messages":[{"role":"user","content":[{"type":"tool_result","tool_use_id":"a","content":[` +
				`{"type":"tool_result","tool_use_id":"b","content":"x"}]}]}]}`,
			want: map[string]int64{keyToolResultsBytes: 0,
				keyOtherBytes: int64(len(`{"type":"tool_result","tool_use_id":"b","content":"x"}`))},
		},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t)
			e := contextEvent(t, h.exchange(Info{}, []byte(tc.body), 200, "application/json", emptyAnswer, 0))
			for k, v := range tc.want {
				if got, ok := e.Attrs.Ints[k]; !ok || got != v {
					t.Errorf("%s = %d (set %v), want %d", k, got, ok, v)
				}
			}
		})
	}
}

// A streamed answer carries the sizes too.
func TestContextSplitStreamedAnswer(t *testing.T) {
	h := newHarness(t)
	stream := "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"model\":\"m\",\"usage\":{\"input_tokens\":5,\"output_tokens\":1}}}\n\n" +
		"event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" +
		"event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"
	e := contextEvent(t, h.sse(reqJSON("s", true, userMsg("hey")), []byte(stream)))
	if num(e, keyUserTextBytes) != 3 || num(e, keySystemPromptBytes) != 1 {
		t.Errorf("attrs %v", e.Attrs.Ints)
	}
}

// Security: a request that parses but is refused while its events are written
// gives no context event.
func TestContextSplitRefusedInTheEventLoop(t *testing.T) {
	h := newHarness(t)
	body := `{"messages":[{"role":"user","content":[{"type":"tool_result","content":"x"}]}]}`
	evs := h.exchange(Info{}, []byte(body), 200, "application/json", emptyAnswer, 0)
	for _, e := range evs {
		if e.Kind == wire.EventKindContext {
			t.Fatalf("context event after a refused request: %v", e.Attrs.Ints)
		}
	}
}

func TestContextSplitWithoutTools(t *testing.T) {
	for name, tools := range map[string]string{"absent": "", "null": `,"tools":null`, "empty": `,"tools":[]`} {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t)
			body := `{"model":"m"` + tools + `,"messages":[{"role":"user","content":"hi"}]}`
			e := contextEvent(t, h.exchange(Info{}, []byte(body), 200, "application/json", emptyAnswer, 0))
			if num(e, keyUserTextBytes) != 2 || num(e, keyToolDefsBytes) != 0 {
				t.Errorf("attrs %v", e.Attrs.Ints)
			}
			if _, ok := e.Attrs.Ints[keyMcpToolDefsBytes]; !ok {
				t.Errorf("sizes must be all or none: %v", e.Attrs.Ints)
			}
		})
	}
}

// Security: tools of the wrong shape give no sizes, never wrong ones, and the
// rest of the request is still decoded as before.
func TestContextSplitRefusesBadTools(t *testing.T) {
	cases := map[string]string{
		"tools is an object":     `{"name":"x"}`,
		"tools is a string":      `"mcp__x"`,
		"tools is a number":      `12`,
		"tool is a number":       `[1]`,
		"tool is an array":       `[["mcp__x"]]`,
		"tool name is a number":  `[{"name":5}]`,
		"tool name is an object": `[{"name":{"mcp__":1}}]`,
		"tool name is null":      `[{"name":null}]`,
		"tool without a name":    `[{"description":"d"}]`,
		"one good, one bad":      `[{"name":"mcp__a"},{"name":true}]`,
	}
	for name, tools := range cases {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t)
			body := `{"model":"m","tools":` + tools + `,"messages":[{"role":"user","content":"hi"}]}`
			evs := h.exchange(Info{}, []byte(body), 200, "application/json", emptyAnswer, 0)
			noSizes(t, contextEvent(t, evs))
		})
	}
}

// Security: requests the decoder refuses give no context event and so no
// sizes: messages of the wrong type, truncated bodies, too deep nesting.
func TestContextSplitRefusedRequests(t *testing.T) {
	deep := strings.Repeat("[", MaxDepth) + strings.Repeat("]", MaxDepth)
	cases := map[string]string{
		"messages is an object": `{"tools":[{"name":"a"}],"messages":{"role":"user","content":"hi"}}`,
		"messages is a string":  `{"messages":"hi"}`,
		"message is a number":   `{"messages":[1]}`,
		"duplicate name key":    `{"tools":[{"name":"a","name":"mcp__b"}],"messages":[{"role":"user","content":"hi"}]}`,
		"tools too deep":        `{"tools":[{"name":"a","x":` + deep + `}],"messages":[{"role":"user","content":"hi"}]}`,
		"content too deep":      `{"messages":[{"role":"user","content":[{"type":"tool_result","tool_use_id":"a","content":` + deep + `}]}]}`,
		"cut in the middle":     `{"tools":[{"name":"mcp__a"}],"messages":[{"role":"user","content":"hi`,
		"cut after the tools":   `{"tools":[{"name":"mcp__a"}`,
	}
	for name, body := range cases {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t)
			evs := h.exchange(Info{}, []byte(body), 200, "application/json", emptyAnswer, 0)
			for _, e := range evs {
				if e.Kind == wire.EventKindContext {
					t.Fatalf("a refused request gave a context event: %v", e.Attrs.Ints)
				}
			}
			unrecognized(t, evs)
		})
	}
	t.Run("body ended early", func(t *testing.T) {
		h := newHarness(t)
		c := h.d.Begin(Info{ContentLength: -1}, h.clk.tick())
		c.RequestData([]byte(`{"messages":[{"role":"user","content":"hi"}]}`), h.clk.tick())
		c.RequestEnd(false, h.clk.tick())
		c.ResponseHead(200, "application/json", false, h.clk.tick())
		c.ResponseData(emptyAnswer, h.clk.tick())
		c.ResponseEnd(true, h.clk.tick())
		c.Close()
		for _, e := range h.evs {
			if e.Kind == wire.EventKindContext {
				t.Fatalf("context event after a cut request: %v", e.Attrs.Ints)
			}
		}
	})
}

// Security: a tool nested one level under the depth limit is read the same
// by the request lexer and by the counter, so it gets its size.
func TestContextSplitDeepTool(t *testing.T) {
	for _, n := range []int{MaxDepth - 4, MaxDepth - 3} {
		h := newHarness(t)
		tool := `{"name":"mcp__a","x":` + strings.Repeat("[", n) + strings.Repeat("]", n) + `}`
		body := `{"tools":[` + tool + `],"messages":[{"role":"user","content":"hi"}]}`
		e := contextEvent(t, h.exchange(Info{}, []byte(body), 200, "application/json", emptyAnswer, 0))
		if num(e, keyMcpToolDefsBytes) != int64(len(tool)) {
			t.Errorf("depth %d: attrs %v", n, e.Attrs.Ints)
		}
	}
}

// Security: a request at the size limit, all in one huge part, gives sizes
// that stay within the limit and match the part.
func TestContextSplitHugeRequest(t *testing.T) {
	h := newHarness(t)
	head := `{"tools":[{"name":"mcp__a"}],"messages":[{"role":"user","content":[{"type":"tool_result","tool_use_id":"a","content":"`
	tail := `"}]}]}`
	n := MaxRequestBytes - len(head) - len(tail)
	body := []byte(head + strings.Repeat("\\n", n/2) + strings.Repeat("a", n%2) + tail)
	if len(body) != MaxRequestBytes {
		t.Fatal(len(body))
	}
	e := contextEvent(t, h.exchange(Info{ContentLength: -1}, body, 200, "application/json", emptyAnswer, 1<<20))
	if got, want := num(e, keyToolResultsBytes), int64(n/2+n%2); got != want {
		t.Errorf("tool results %d, want %d", got, want)
	}
	if num(e, keyMcpToolDefsBytes) != int64(len(`{"name":"mcp__a"}`)) {
		t.Errorf("attrs %v", e.Attrs.Ints)
	}
}

// Security: counts near the integer limit and over the request limit mark the
// sizes bad; nothing wraps and nothing is written.
func TestReqSizesBounds(t *testing.T) {
	var s reqSizes
	s.add(&s.userText, MaxRequestBytes)
	if s.bad || s.userText != MaxRequestBytes {
		t.Fatalf("at the limit: %+v", s)
	}
	s.add(&s.reminders, 1)
	if !s.bad || s.reminders != 0 {
		t.Fatalf("one over the limit: %+v", s)
	}
	for _, n := range []int{math.MaxInt, math.MaxInt - 1, -1, math.MinInt} {
		var s reqSizes
		s.add(&s.system, 1)
		s.add(&s.toolResults, n)
		if !s.bad {
			t.Errorf("n=%d was taken: %+v", n, s)
		}
		ints := map[string]int64{}
		s.put(ints)
		if len(ints) != 0 {
			t.Errorf("n=%d wrote %v", n, ints)
		}
	}
	var none *reqSizes
	ints := map[string]int64{}
	none.put(ints)
	if len(ints) != 0 {
		t.Errorf("nil sizes wrote %v", ints)
	}
}

// Security: usage counts at the parser's limit keep the event valid with the
// sizes in it.
func TestContextSplitWithHugeUsage(t *testing.T) {
	h := newHarness(t)
	answer := []byte(`{"type":"message","model":"m","content":[],"usage":{"input_tokens":9999999999999999,` +
		`"output_tokens":9999999999999999,"cache_read_input_tokens":9999999999999999,"cache_creation_input_tokens":9999999999999999}}`)
	e := contextEvent(t, h.exchange(Info{}, reqJSON("s", true, userMsg("hi")), 200, "application/json", answer, 0))
	if num(e, "contextTokens") != 4*9999999999999999 || num(e, keyUserTextBytes) != 2 || num(e, keyToolDefsBytes) != int64(len(`{"name":"T"}`)) {
		t.Errorf("attrs %v", e.Attrs.Ints)
	}
}
