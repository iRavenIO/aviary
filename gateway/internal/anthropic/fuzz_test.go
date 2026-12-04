package anthropic

import (
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

func fuzzCheck(t *testing.T, d *Decoder, evs []wire.Event) {
	t.Helper()
	if n := d.Invalid(); n != 0 {
		t.Fatalf("%d events failed their own check", n)
	}
	for _, e := range evs {
		if err := e.Validate(); err != nil {
			t.Fatalf("event %s: %v", e.Kind, err)
		}
	}
	if d.used != 0 {
		t.Fatalf("budget not given back: %d", d.used)
	}
}

// FuzzRequest feeds any bytes as a request body, in two pieces.
func FuzzRequest(f *testing.F) {
	for _, n := range []string{"turn1_request.json", "turn2_request.json", "side_request.json"} {
		f.Add(fixture(f, n), 7)
	}
	f.Add([]byte(`{"messages":[{"role":"user","content":[{"type":"tool_result","tool_use_id":"x","content":[{"type":"text","text":"a"},{"type":"image"}]}]}]}`), 3)
	f.Add([]byte("{\"messages\":[{\"role\":\"user\",\"content\":\"\xff\"}]}"), 1)
	f.Fuzz(func(t *testing.T, body []byte, split int) {
		var evs []wire.Event
		d := New(func(e wire.Event) { evs = append(evs, e) })
		at := time.Unix(1_800_000_000, 0)
		c := d.Begin(Info{ContentLength: -1, Beta: "context-1m"}, at)
		split = int(uint(split) % uint(len(body)+1))
		c.RequestData(body[:split], at)
		c.RequestData(body[split:], at)
		c.RequestEnd(true, at)
		c.ResponseHead(200, "application/json", false, at)
		c.ResponseData(body, at)
		c.ResponseEnd(true, at)
		c.Close()
		fuzzCheck(t, d, evs)
	})
}

// FuzzRequestSizes feeds any bytes as a request body and answers with a
// valid answer, so the context event comes out. Its sizes are all there or
// all absent, and they add up to at most the length of the body.
func FuzzRequestSizes(f *testing.F) {
	for _, n := range []string{"turn1_request.json", "turn2_request.json", "side_request.json"} {
		f.Add(fixture(f, n))
	}
	f.Add([]byte(`{"tools":[{"name":"mcp__a"},{"name":"b"}],"system":"s","messages":[{"role":"user","content":[{"type":"tool_result","tool_use_id":"x","content":[{"type":"text","text":"a"},{"type":"image"}]},{"type":"document"}]}]}`))
	f.Add([]byte(`{"tools":[{"name":5}],"messages":[{"role":"user","content":"a"}]}`))
	f.Fuzz(func(t *testing.T, body []byte) {
		var evs []wire.Event
		d := New(func(e wire.Event) { evs = append(evs, e) })
		at := time.Unix(1_800_000_000, 0)
		c := d.Begin(Info{ContentLength: -1}, at)
		c.RequestData(body, at)
		c.RequestEnd(true, at)
		c.ResponseHead(200, "application/json", false, at)
		c.ResponseData([]byte(`{"type":"message","model":"m","content":[],"usage":{"input_tokens":1,"output_tokens":1}}`), at)
		c.ResponseEnd(true, at)
		c.Close()
		fuzzCheck(t, d, evs)
		keys := []string{keySystemPromptBytes, keyToolDefsBytes, keyMcpToolDefsBytes, keyUserTextBytes,
			keyAgentTextBytes, keyToolCallsBytes, keyToolResultsBytes, keyRemindersBytes, keyOtherBytes}
		for _, e := range evs {
			if e.Kind != wire.EventKindContext {
				continue
			}
			var n, total int64
			for _, k := range keys {
				if v, ok := e.Attrs.Ints[k]; ok {
					n++
					total += v
				}
			}
			if n != 0 && n != int64(len(keys)) {
				t.Fatalf("%d of %d sizes: %v", n, len(keys), e.Attrs.Ints)
			}
			if total > int64(len(body)) {
				t.Fatalf("sizes add up to %d for a body of %d", total, len(body))
			}
		}
	})
}

// FuzzStream feeds any bytes as a server-sent answer, in two pieces, after a
// fixed request.
func FuzzStream(f *testing.F) {
	for _, n := range []string{"turn1_response.sse", "turn2_response.sse"} {
		f.Add(fixture(f, n), 11)
	}
	f.Add([]byte("data: {\"type\":\"message_start\",\"message\":{\"model\":\"m\"}}\r\n\r\ndata: {\"type\":\"error\",\"error\":{\"type\":\"a\",\"message\":\"b\"}}\r\r"), 5)
	f.Add([]byte("data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{}}\n\n"), 0)
	req := fixture(f, "turn1_request.json")
	f.Fuzz(func(t *testing.T, stream []byte, split int) {
		var evs []wire.Event
		d := New(func(e wire.Event) { evs = append(evs, e) })
		at := time.Unix(1_800_000_000, 0)
		c := d.Begin(Info{ContentLength: int64(len(req))}, at)
		c.RequestData(req, at)
		c.RequestEnd(true, at)
		c.ResponseHead(200, "text/event-stream", false, at)
		split = int(uint(split) % uint(len(stream)+1))
		c.ResponseData(stream[:split], at.Add(time.Second))
		c.ResponseData(stream[split:], at.Add(time.Second))
		c.ResponseEnd(true, at.Add(2*time.Second))
		c.Close()
		fuzzCheck(t, d, evs)
	})
}
