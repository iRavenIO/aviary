package openai

import (
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

const fuzzMarker = "EncryptedReasoningMarker"

func fuzzCheck(t *testing.T, d *Decoder, evs []wire.Event) {
	t.Helper()
	if n := d.Invalid(); n != 0 {
		t.Fatalf("%d events failed their own check", n)
	}
	for _, e := range evs {
		if err := e.Validate(); err != nil {
			t.Fatalf("event %s: %v", e.Kind, err)
		}
		if strings.Contains(e.Text, fuzzMarker) || strings.Contains(e.Summary, fuzzMarker) {
			t.Fatalf("encrypted content in an event: %+v", e)
		}
	}
	if d.used != 0 {
		t.Fatalf("budget not given back: %d", d.used)
	}
	if d.openReq < 0 || d.openReq > MaxOpenToolCalls || len(d.threads) > MaxThreads {
		t.Fatalf("bounds: openReq %d, threads %d", d.openReq, len(d.threads))
	}
}

// FuzzRequest feeds any bytes as a request body, in two pieces, and the same
// bytes as a JSON answer.
func FuzzRequest(f *testing.F) {
	for _, n := range []string{"turn1_request.json", "turn2_request.json"} {
		f.Add(fixture(f, n), 7)
	}
	f.Add([]byte(`{"input":"hi"}`), 3)
	f.Add([]byte(`{"tools":[1],"input":[{"type":"local_shell_call_output","id":"x","output":[{"type":"input_text","text":"a"},{"type":"input_file"}]}]}`), 9)
	f.Add([]byte("{\"input\":[{\"role\":\"user\",\"content\":\"\xff\"}]}"), 1)
	f.Fuzz(func(t *testing.T, body []byte, split int) {
		var evs []wire.Event
		d := New(func(e wire.Event) { evs = append(evs, e) })
		at := time.Unix(1_800_000_000, 0)
		for i := 0; i < 2; i++ {
			c := d.Begin(-1, "", false, at)
			s := int(uint(split) % uint(len(body)+1))
			c.RequestData(body[:s], at)
			c.RequestData(body[s:], at)
			c.RequestEnd(true, at)
			c.ResponseHead(200, "application/json", false, at)
			c.ResponseData(body, at)
			c.ResponseEnd(true, at)
			c.Close()
		}
		fuzzCheck(t, d, evs)
	})
}

// FuzzStream feeds any bytes as a server-sent answer, in two pieces, after a
// fixed request.
func FuzzStream(f *testing.F) {
	for _, n := range []string{"turn1_response.sse", "turn2_response.sse"} {
		f.Add(fixture(f, n), 11)
	}
	f.Add([]byte("data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"content_index\":0,\"delta\":\"a\"}\r\n\r\ndata: {\"type\":\"error\",\"code\":\"a\",\"message\":\"b\"}\r\r"), 5)
	f.Add([]byte("data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"x\"}}}\n\n"), 0)
	f.Add([]byte("data: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"reasoning\",\"encrypted_content\":\""+fuzzMarker+"\"}}\n\n"), 2)
	req := fixture(f, "turn1_request.json")
	f.Fuzz(func(t *testing.T, stream []byte, split int) {
		var evs []wire.Event
		d := New(func(e wire.Event) { evs = append(evs, e) })
		at := time.Unix(1_800_000_000, 0)
		c := d.Begin(int64(len(req)), "", false, at)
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
