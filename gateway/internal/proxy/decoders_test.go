package proxy

import (
	"bufio"
	"bytes"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/anthropic"
	"github.com/iRavenIO/aviary/gateway/internal/httpcanon"
	"github.com/iRavenIO/aviary/gateway/internal/openai"
	"github.com/iRavenIO/aviary/gateway/internal/policy"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// fakeDecoder records what it is fed. It matches what its match function
// says, and its calls panic in the method named by panicIn.
type fakeDecoder struct {
	match   func(host, method, path string) bool
	panicIn string

	mu    sync.Mutex
	begun int
	fed   []string
}

func (f *fakeDecoder) Matches(host, method, path string) bool { return f.match(host, method, path) }
func (f *fakeDecoder) MaxRequestBytes() int                   { return anthropic.MaxRequestBytes }
func (f *fakeDecoder) MaxResponseBytes() int                  { return anthropic.MaxResponseBytes }
func (f *fakeDecoder) Begin(decodeInfo, time.Time) decodeCall {
	f.mu.Lock()
	f.begun++
	f.mu.Unlock()
	return &fakeCall{f: f}
}

func (f *fakeDecoder) counts() (int, []string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.begun, append([]string(nil), f.fed...)
}

type fakeCall struct{ f *fakeDecoder }

func (c *fakeCall) note(m string) {
	c.f.mu.Lock()
	c.f.fed = append(c.f.fed, m)
	c.f.mu.Unlock()
	if c.f.panicIn == m {
		panic("test decoder fault in " + m)
	}
}
func (c *fakeCall) RequestData([]byte, time.Time)             { c.note("RequestData") }
func (c *fakeCall) RequestEnd(bool, time.Time)                { c.note("RequestEnd") }
func (c *fakeCall) Gap(bool, time.Time)                       { c.note("Gap") }
func (c *fakeCall) ResponseHead(int, string, bool, time.Time) { c.note("ResponseHead") }
func (c *fakeCall) ResponseData([]byte, time.Time)            { c.note("ResponseData") }
func (c *fakeCall) ResponseEnd(bool, time.Time)               { c.note("ResponseEnd") }
func (c *fakeCall) Close()                                    { c.note("Close") }
func openAIMatches(host, method, path string) bool {
	return host == "api.openai.com" && method == "POST" && path == "/v1/responses"
}
func anyExchange(string, string, string) bool                      { return true }
func newFake(match func(string, string, string) bool) *fakeDecoder { return &fakeDecoder{match: match} }

// The registry names a decoder for the Anthropic, the OpenAI and the ChatGPT
// schema.
func TestDecoderRegistry(t *testing.T) {
	set := newDecoderSet(func(wire.Event) {})
	if len(set) != 3 {
		t.Fatalf("registry %v", set)
	}
	if _, ok := set[anthropic.Schema].(anthropicDecoder); !ok {
		t.Fatalf("%s has no Anthropic decoder", anthropic.Schema)
	}
	if _, ok := set[openai.Schema].(openaiDecoder); !ok || openai.Schema != "openai-responses" {
		t.Fatalf("%s has no Responses decoder", openai.Schema)
	}
	if set.pick(anthropic.Schema, anthropic.Host, "POST", "/v1/messages?beta=true") == nil {
		t.Fatal("a Messages call under its schema is not decoded")
	}
	if set.pick("", anthropic.Host, "POST", "/v1%2Fmessages") == nil {
		t.Fatal("a Messages call with an encoded slash is not decoded")
	}
	if _, ok := set.pick(openai.Schema, openai.Host, "POST", "/v1/responses").(openaiDecoder); !ok {
		t.Fatal("a Responses call under its schema is not decoded")
	}
	if _, ok := set.pick("", openai.Host, "POST", "/v1/responses?x=1").(openaiDecoder); !ok {
		t.Fatal("a Responses call of a rule without a schema is not decoded")
	}
}

// The ChatGPT sign-in of Codex is decoded by the Responses
// decoder on chatgpt.com/backend-api/codex/responses only, and only under its
// own schema or a rule without one.
func TestChatGPTDecoderOnlyOnItsEndpoint(t *testing.T) {
	set := newDecoderSet(func(wire.Event) {})
	if openai.ChatGPTSchema != "openai-chatgpt" {
		t.Fatalf("schema id %s", openai.ChatGPTSchema)
	}
	if _, ok := set.pick(openai.ChatGPTSchema, "chatgpt.com", "POST", "/backend-api/codex/responses").(chatgptDecoder); !ok {
		t.Fatal("a ChatGPT Responses call under its schema is not decoded")
	}
	if _, ok := set.pick("", "chatgpt.com", "POST", "/backend-api/codex/responses?x=1").(chatgptDecoder); !ok {
		t.Fatal("a ChatGPT Responses call of a rule without a schema is not decoded")
	}
	for name, c := range map[string][4]string{
		"ChatGPT schema on the OpenAI API":     {openai.ChatGPTSchema, "api.openai.com", "POST", "/v1/responses"},
		"ChatGPT schema, OpenAI path":          {openai.ChatGPTSchema, "chatgpt.com", "POST", "/v1/responses"},
		"ChatGPT schema, other backend path":   {openai.ChatGPTSchema, "chatgpt.com", "POST", "/backend-api/conversation"},
		"ChatGPT schema, compact endpoint":     {openai.ChatGPTSchema, "chatgpt.com", "POST", "/backend-api/codex/responses/compact"},
		"ChatGPT schema, GET":                  {openai.ChatGPTSchema, "chatgpt.com", "GET", "/backend-api/codex/responses"},
		"ChatGPT schema, look-alike host":      {openai.ChatGPTSchema, "chatgpt.com.example.net", "POST", "/backend-api/codex/responses"},
		"ChatGPT schema, sub domain":           {openai.ChatGPTSchema, "x.chatgpt.com", "POST", "/backend-api/codex/responses"},
		"ChatGPT schema on the sign-in host":   {openai.ChatGPTSchema, "auth.openai.com", "POST", "/backend-api/codex/responses"},
		"OpenAI schema on the ChatGPT host":    {openai.Schema, "chatgpt.com", "POST", "/backend-api/codex/responses"},
		"Anthropic schema on the ChatGPT host": {anthropic.Schema, "chatgpt.com", "POST", "/backend-api/codex/responses"},
	} {
		if d := set.pick(c[0], c[1], c[2], c[3]); d != nil {
			t.Errorf("%s: decoded by %T", name, d)
		}
	}
}

// The registered Responses decoder is never fed traffic of another host or
// endpoint, whatever the rule's schema says.
func TestOpenAIDecoderOnlyOnItsEndpoint(t *testing.T) {
	set := newDecoderSet(func(wire.Event) {})
	for name, c := range map[string][4]string{
		"OpenAI schema on the Anthropic host":  {openai.Schema, "api.anthropic.com", "POST", "/v1/responses"},
		"OpenAI schema on a look-alike host":   {openai.Schema, "api.openai.com.example.net", "POST", "/v1/responses"},
		"OpenAI schema on another host":        {openai.Schema, "api.example.com", "POST", "/v1/responses"},
		"OpenAI schema, Messages path":         {openai.Schema, "api.anthropic.com", "POST", "/v1/messages"},
		"OpenAI schema, compact endpoint":      {openai.Schema, "api.openai.com", "POST", "/v1/responses/compact"},
		"OpenAI schema, GET of a response":     {openai.Schema, "api.openai.com", "GET", "/v1/responses/resp_1"},
		"OpenAI schema, files":                 {openai.Schema, "api.openai.com", "POST", "/v1/files"},
		"no schema, Responses on another host": {"", "api.anthropic.com", "POST", "/v1/responses"},
		"Anthropic schema on the OpenAI host":  {anthropic.Schema, "api.openai.com", "POST", "/v1/responses"},
	} {
		if d := set.pick(c[0], c[1], c[2], c[3]); d != nil {
			t.Errorf("%s: decoded by %T", name, d)
		}
	}
}

// The Responses decoder gets no request header: an Authorization value in
// the head of a call never reaches an event.
func TestOpenAIDecoderGetsNoHeader(t *testing.T) {
	const secret = "sk-proj-HEADERSECRET42"
	var evs []wire.Event
	set := newDecoderSet(func(e wire.Event) { evs = append(evs, e) })
	d := set.pick(openai.Schema, openai.Host, "POST", "/v1/responses")
	body := []byte(`{"tools":[1],"input":"hello"}`)
	at := time.Unix(1_800_000_000, 0)
	c := d.Begin(decodeInfo{ContentLength: int64(len(body)), Header: httpcanon.Header{
		{Name: "authorization", Value: "Bearer " + secret}, {Name: "openai-organization", Value: secret},
	}}, at)
	c.RequestData(body, at)
	c.RequestEnd(true, at)
	c.ResponseHead(200, "text/event-stream", false, at)
	c.ResponseData([]byte("data: {\"type\":\"response.completed\",\"response\":{\"model\":\"gpt-5\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n"), at)
	c.ResponseEnd(true, at)
	c.Close()
	if len(evs) != 2 || evs[0].Kind != wire.EventKindUser || evs[1].Kind != wire.EventKindContext {
		t.Fatalf("events %+v", evs)
	}
	for _, e := range evs {
		if strings.Contains(fmt.Sprintf("%+v", e), "HEADERSECRET") {
			t.Fatalf("a header value reached an event: %+v", e)
		}
	}
}

// Dispatch by the schema id of the rule and the decoder's own match. A rule
// with a schema id never feeds another API's decoder; a rule without one
// falls back to the decoder that matches.
func TestDecoderDispatchRefusesTheWrongDecoder(t *testing.T) {
	set := newDecoderSet(func(wire.Event) {})
	openai := newFake(openAIMatches)
	set["openai-responses"] = openai
	cases := map[string][4]string{
		"Anthropic body under the OpenAI schema":   {"openai-responses", "api.anthropic.com", "POST", "/v1/messages"},
		"OpenAI path on the Anthropic host":        {"openai-responses", "api.anthropic.com", "POST", "/v1/responses"},
		"Anthropic schema on the OpenAI host":      {anthropic.Schema, "api.openai.com", "POST", "/v1/responses"},
		"unknown schema id":                        {"no-such-schema", "api.anthropic.com", "POST", "/v1/messages"},
		"schema without a decoder":                 {"anthropic-count-tokens", "api.anthropic.com", "POST", "/v1/messages"},
		"no schema on another host":                {"", "api.example.com", "POST", "/v1/messages"},
		"no schema, Anthropic path on OpenAI host": {"", "api.openai.com", "POST", "/v1/messages"},
		"no schema, another Anthropic endpoint":    {"", "api.anthropic.com", "POST", "/v1/messages/count_tokens"},
		"no schema, another method":                {"", "api.anthropic.com", "GET", "/v1/messages"},
		"another endpoint under the right schema":  {anthropic.Schema, "api.anthropic.com", "POST", "/v1/messages/count_tokens"},
		"another method under the right schema":    {anthropic.Schema, "api.anthropic.com", "GET", "/v1/messages"},
		"schema id differs only in case":           {"Anthropic-Messages", "api.anthropic.com", "POST", "/v1/messages"},
		"OpenAI schema with a trailing space":      {"openai-responses ", "api.openai.com", "POST", "/v1/responses"},
	}
	for name, c := range cases {
		if d := set.pick(c[0], c[1], c[2], c[3]); d != nil {
			t.Errorf("%s: decoded by %T", name, d)
		}
	}
	if set.pick("openai-responses", "api.openai.com", "POST", "/v1/responses") != openai {
		t.Error("the OpenAI fake is not picked for its own traffic")
	}
	if _, ok := set.pick("", "api.anthropic.com", "POST", "/v1/messages").(anthropicDecoder); !ok {
		t.Error("no schema on api.anthropic.com POST /v1/messages is not decoded")
	}
	if set.pick("", "api.openai.com", "POST", "/v1/responses") != openai {
		t.Error("no schema on the OpenAI fake's own traffic is not decoded")
	}
}

// The same refusal where the tee decides: begin takes the schema from the
// exchange's decision and never starts a decoder call for the wrong one.
func TestTapBeginUsesTheRuleSchema(t *testing.T) {
	h := newHarness(t, nil, func(c *Config) { c.DisableCapture = true })
	openai := newFake(openAIMatches)
	h.srv.tap.decoders["openai-responses"] = openai
	mk := func(schema, host, method, path string, ws bool) *exchange {
		req := &httpcanon.Request{Method: method, Path: path, ContentLength: 2}
		if ws {
			req.WebSocket = &httpcanon.WebSocketOffer{}
		}
		return &exchange{req: req, d: policy.Decision{Allowed: true, Schema: schema}, rec: wire.Exchange{Host: host}}
	}
	for name, ex := range map[string]*exchange{
		"Anthropic body under the OpenAI schema": mk("openai-responses", "api.anthropic.com", "POST", "/v1/messages", false),
		"unknown schema id":                      mk("no-such-schema", "api.anthropic.com", "POST", "/v1/messages", false),
		"no schema on another host":              mk("", "api.example.com", "POST", "/v1/messages", false),
		"WebSocket without a schema":             mk("", "api.anthropic.com", "POST", "/v1/messages", true),
		"WebSocket under the OpenAI schema":      mk("openai-responses", "api.openai.com", "POST", "/v1/responses", true),
	} {
		if tp := h.srv.tap.begin(ex); tp != nil {
			t.Errorf("%s: a tap with decode %v", name, tp.decode)
			tp.release()
		}
	}
	tp := h.srv.tap.begin(mk("openai-responses", "api.openai.com", "POST", "/v1/responses", false))
	if tp == nil || tp.dec != openai {
		t.Fatalf("the OpenAI exchange is not given its decoder: %+v", tp)
	}
	if tp.limit(partReqBody) != anthropic.MaxRequestBytes+1 {
		t.Errorf("limit %d", tp.limit(partReqBody))
	}
	tp.release()
}

func schemaRule(id, host, schema, method, path string) wire.Rule {
	r := rule(id, host)
	r.Methods, r.Paths, r.Schema = []string{method}, []string{path}, schema
	return r
}

// A decoder that panics while it reads the answer costs the trace of that
// exchange only. The guest gets every byte, the record counts them, and the
// next exchange is decoded again.
func TestDecoderPanicLeavesTheTrafficWhole(t *testing.T) {
	h := newHarness(t, allowlist(schemaRule("anthropic", "api.anthropic.com", anthropic.Schema, "POST", "/v1/messages")))
	fake := newFake(anthropic.Matches)
	fake.panicIn = "ResponseData"
	h.srv.tap.decoders[anthropic.Schema] = fake
	sse := testdata(t, "turn1_response.sse")
	h.script(chunkedAnswer("Content-Type: text/event-stream\r\n", splitEvents(sse)...))
	for i := 1; i <= 2; i++ {
		resp, body, _ := h.call("api.anthropic.com", post("api.anthropic.com", "/v1/messages", "", testdata(t, "turn1_request.json")))
		if resp.StatusCode != 200 || !bytes.Equal(body, sse) {
			t.Fatalf("exchange %d: status %d, the guest got %d bytes, want %d", i, resp.StatusCode, len(body), len(sse))
		}
		xs := exchangeByPath(h, "/v1/messages")
		if len(xs) != i || xs[i-1].BytesDown != uint64(len(sse)) || xs[i-1].Decision != wire.DecisionAllowed {
			t.Fatalf("exchanges %+v", xs)
		}
	}
	begun, fed := fake.counts()
	if begun != 2 {
		t.Errorf("begun %d times, want 2", begun)
	}
	if n := strings.Count(strings.Join(fed, " "), "ResponseData"); n != 2 {
		t.Errorf("ResponseData reached %d times, want once per exchange: %v", n, fed)
	}
	if !strings.Contains(string(h.logs.bytes()), "tap fault recovered") {
		t.Error("the fault was not logged")
	}
	// The capture of the second exchange is whole: the fault of the first
	// did not stop the tee.
	xs := exchangeByPath(h, "/v1/messages")
	if p := h.assemble()[xs[1].CaptureKey][wire.CapturePartRequestBody]; p == nil || !p.last {
		t.Errorf("second capture %+v", p)
	}
}

// A WebSocket upgrade to the Responses endpoint is refused by a rule that
// allows POST only, and by a rule without websocket: true. Nothing reaches
// the server, and nothing is captured or decoded.
func TestWebSocketToResponsesIsRefused(t *testing.T) {
	both := schemaRule("openai", "api.openai.com", "openai-responses", "POST", "/v1/responses")
	both.Methods = []string{"GET", "POST"}
	for name, r := range map[string]wire.Rule{
		"POST only":         schemaRule("openai", "api.openai.com", "openai-responses", "POST", "/v1/responses"),
		"websocket not set": both,
	} {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t, allowlist(r))
			fake := newFake(anyExchange)
			h.srv.tap.decoders["openai-responses"] = fake
			c, id := h.dial("api.openai.com", 443)
			tc, err := h.tlsClient(c, "api.openai.com")
			if err != nil {
				t.Fatal(err)
			}
			br := bufio.NewReader(tc)
			_, _ = io.WriteString(tc, "GET /v1/responses HTTP/1.1\r\nHost: api.openai.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"+
				"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n")
			resp, err := http.ReadResponse(br, nil)
			if err != nil {
				t.Fatal(err)
			}
			_ = resp.Body.Close()
			if resp.StatusCode != http.StatusForbidden {
				t.Fatalf("status %d, want 403", resp.StatusCode)
			}
			_ = tc.Close()
			h.connectionRecord(id)
			if n := len(h.inj.requests()); n != 0 {
				t.Errorf("%d requests reached the server", n)
			}
			xs := exchangeByPath(h, "/v1/responses")
			if len(xs) != 1 || xs[0].Decision != wire.DecisionBlocked || xs[0].CaptureKey != 0 {
				t.Errorf("exchanges %+v", xs)
			}
			if begun, _ := fake.counts(); begun != 0 || len(h.captures()) != 0 || len(h.events()) != 0 {
				t.Errorf("begun %d, %d captures, %d events", begun, len(h.captures()), len(h.events()))
			}
		})
	}
}
