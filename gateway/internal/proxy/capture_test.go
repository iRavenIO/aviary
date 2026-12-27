package proxy

import (
	"bufio"
	"bytes"
	"crypto/sha512"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/httpcanon"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// ---------------------------------------------------------------------
// helpers

func (h *harness) captures() []wire.Capture {
	var out []wire.Capture
	for _, m := range h.recordList() {
		if c, ok := m.(wire.Capture); ok {
			out = append(out, c)
		}
	}
	return out
}

func (h *harness) events() []wire.Event {
	var out []wire.Event
	for _, m := range h.recordList() {
		if e, ok := m.(wire.Event); ok {
			out = append(out, e)
		}
	}
	return out
}

// part is one captured part put back together.
type part struct {
	data []byte
	cut  bool
	last bool
	seqs uint64
	size uint64 // the size the last chunk states
	sha  string // the digest the last chunk states
}

// assemble joins the capture records by exchange key and part, and checks
// that the chunks are in order and that every part ends once.
func (h *harness) assemble() map[uint64]map[string]*part {
	h.t.Helper()
	out := map[uint64]map[string]*part{}
	for _, c := range h.captures() {
		if out[c.Exchange] == nil {
			out[c.Exchange] = map[string]*part{}
		}
		p := out[c.Exchange][c.Part]
		if p == nil {
			p = &part{}
			out[c.Exchange][c.Part] = p
		}
		if p.last {
			h.t.Errorf("chunk after the last one of %d %s", c.Exchange, c.Part)
		}
		if c.Seq != p.seqs {
			h.t.Errorf("chunk %d of %d %s is out of order, want %d", c.Seq, c.Exchange, c.Part, p.seqs)
		}
		p.seqs++
		p.data = append(p.data, c.Data...)
		p.last = c.Last
		p.cut = p.cut || c.Cut
		if c.Last {
			p.size, p.sha = c.Size, c.SHA384
		}
	}
	return out
}

// checkOrder asserts that every capture record of an exchange comes before
// its exchange record.
func (h *harness) checkOrder() {
	h.t.Helper()
	exchangeAt := map[uint64]int{}
	for i, m := range h.recordList() {
		if x, ok := m.(wire.Exchange); ok && x.CaptureKey != 0 {
			exchangeAt[x.CaptureKey] = i
		}
	}
	for i, m := range h.recordList() {
		if c, ok := m.(wire.Capture); ok {
			at, ok := exchangeAt[c.Exchange]
			if !ok {
				h.t.Errorf("capture %d %s has no exchange record", c.Exchange, c.Part)
			} else if i > at {
				h.t.Errorf("capture %d %s comes after its exchange record", c.Exchange, c.Part)
			}
		}
	}
}

func pairs(t *testing.T, b []byte) [][2]string {
	t.Helper()
	var out [][2]string
	if err := json.Unmarshal(b, &out); err != nil {
		t.Fatalf("headers are not a JSON array of pairs: %v: %q", err, b)
	}
	return out
}

func rawAnswer(status string, headers string, body []byte) func(c net.Conn, req *http.Request, b []byte) {
	return func(c net.Conn, _ *http.Request, _ []byte) {
		_, _ = io.WriteString(c, "HTTP/1.1 "+status+"\r\n"+headers+"Content-Length: "+itoa(len(body))+"\r\n\r\n")
		_, _ = c.Write(body)
	}
}

// chunkedAnswer sends a 200 answer with the parts as chunks, each written
// on its own so that they cross the proxy one by one.
func chunkedAnswer(headers string, parts ...[]byte) func(c net.Conn, req *http.Request, b []byte) {
	return func(c net.Conn, _ *http.Request, _ []byte) {
		_, _ = io.WriteString(c, "HTTP/1.1 200 OK\r\n"+headers+"Transfer-Encoding: chunked\r\n\r\n")
		for _, p := range parts {
			_, _ = fmt.Fprintf(c, "%x\r\n", len(p))
			_, _ = c.Write(p)
			_, _ = io.WriteString(c, "\r\n")
		}
		_, _ = io.WriteString(c, "0\r\n\r\n")
	}
}

func (h *harness) script(f func(c net.Conn, req *http.Request, b []byte)) {
	h.inj.mu.Lock()
	h.inj.script = f
	h.inj.mu.Unlock()
}

// splitEvents cuts a server-sent stream into its events.
func splitEvents(stream []byte) [][]byte {
	var out [][]byte
	for _, e := range bytes.SplitAfter(stream, []byte("\n\n")) {
		if len(e) > 0 {
			out = append(out, e)
		}
	}
	return out
}

func testdata(t testing.TB, name string) []byte {
	t.Helper()
	b, err := os.ReadFile("../anthropic/testdata/" + name)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// call sends one HTTP/1.1 request over a new TLS stream and returns the
// answer with its whole body, and the stream's id. The stream is closed and
// its record awaited, so every exchange record is in.
func (h *harness) call(host, rawReq string) (*http.Response, []byte, uint64) {
	h.t.Helper()
	c, id := h.dial(host, 443)
	tc, err := h.tlsClient(c, host)
	if err != nil {
		h.t.Fatalf("handshake: %v", err)
	}
	resp := roundTrip(h.t, tc, bufio.NewReader(tc), rawReq)
	body := []byte(bodyOf(resp))
	_ = tc.Close()
	h.connectionRecord(id)
	return resp, body, id
}

func post(host, path, extra string, body []byte) string {
	return "POST " + path + " HTTP/1.1\r\nHost: " + host + "\r\n" + extra +
		"Content-Type: application/json\r\nContent-Length: " + itoa(len(body)) + "\r\n\r\n" + string(body)
}

func exchangeByPath(h *harness, path string) []wire.Exchange {
	var out []wire.Exchange
	for _, x := range h.exchanges() {
		if x.Path == path {
			out = append(out, x)
		}
	}
	return out
}

// ---------------------------------------------------------------------
// capture

func TestRedactedHeaders(t *testing.T) {
	h := httpcanon.Header{
		{Name: "Authorization", Value: "Bearer a"}, {Name: "PROXY-AUTHORIZATION", Value: "b"},
		{Name: "X-Api-Key", Value: "c"}, {Name: "cookie", Value: "d"}, {Name: "Set-Cookie", Value: "e"},
		{Name: "x-custom", Value: "visible"}, {Name: "x-custom", Value: "again"},
	}
	got := pairs(t, headersJSON(h))
	if len(got) != 7 {
		t.Fatalf("pairs %v", got)
	}
	for i, p := range got {
		want := redactedValue
		if i >= 5 {
			want = h[i].Value
		}
		if p[0] != h[i].Name || p[1] != want {
			t.Errorf("pair %d = %v, want [%s %s]", i, p, h[i].Name, want)
		}
	}
	if string(headersJSON(nil)) != "[]" {
		t.Errorf("empty list: %s", headersJSON(nil))
	}
}

const (
	guestKey    = "guest-key-value-77"
	guestCookie = "sid=cookie-secret-1"
	answerCooky = "session=answer-secret-9"
)

func TestCaptureOfAnExchangeH1(t *testing.T) {
	h := newHarness(t, allowlist(rule("api", "api.example.com")))
	h.script(rawAnswer("200 OK", "Content-Type: text/plain\r\nSet-Cookie: "+answerCooky+"\r\nX-Reply: yes\r\nAuthorization: Bearer "+secretMarker+"\r\n", []byte("the answer")))
	_, body, _ := h.call("api.example.com", "POST /v1/x HTTP/1.1\r\nHost: api.example.com\r\nAuthorization: Bearer "+secretMarker+
		"\r\nCookie: "+guestCookie+"\r\nX-Api-Key: "+guestKey+"\r\nX-Custom: visible\r\nContent-Length: 5\r\n\r\nhello")
	if string(body) != "the answer" {
		t.Fatalf("body %q", body)
	}
	xs := h.exchanges()
	if len(xs) != 1 || xs[0].CaptureKey == 0 {
		t.Fatalf("exchanges %+v", xs)
	}
	h.checkOrder()
	parts := h.assemble()[xs[0].CaptureKey]
	for _, name := range partNames {
		if p := parts[name]; p == nil || !p.last || p.cut {
			t.Fatalf("part %s: %+v", name, p)
		}
	}
	if string(parts[wire.CapturePartRequestBody].data) != "hello" || string(parts[wire.CapturePartResponseBody].data) != "the answer" {
		t.Errorf("bodies %q %q", parts[wire.CapturePartRequestBody].data, parts[wire.CapturePartResponseBody].data)
	}
	req := pairs(t, parts[wire.CapturePartRequestHeaders].data)
	var names []string
	for _, p := range req {
		names = append(names, p[0])
	}
	if strings.Join(names, ",") != "authorization,cookie,x-api-key,x-custom,content-length" && strings.Join(names, ",") != "authorization,cookie,x-api-key,x-custom" {
		t.Errorf("request headers in the wrong order or set: %v", names)
	}
	for _, p := range req {
		switch p[0] {
		case "authorization", "cookie", "x-api-key":
			if p[1] != redactedValue {
				t.Errorf("request %s = %q", p[0], p[1])
			}
		case "x-custom":
			if p[1] != "visible" {
				t.Errorf("x-custom = %q", p[1])
			}
		}
	}
	for _, p := range pairs(t, parts[wire.CapturePartResponseHeaders].data) {
		switch p[0] {
		case "set-cookie", "authorization":
			if p[1] != redactedValue {
				t.Errorf("answer %s = %q", p[0], p[1])
			}
		case "x-reply":
			if p[1] != "yes" {
				t.Errorf("x-reply = %q", p[1])
			}
		}
	}
	// No capture and no event carries a redacted value.
	var all bytes.Buffer
	for _, ps := range h.assemble() {
		for _, p := range ps {
			all.Write(p.data)
		}
	}
	for _, e := range h.events() {
		b, _ := json.Marshal(e)
		all.Write(b)
	}
	for _, v := range []string{guestKey, "cookie-secret-1", "answer-secret-9", secretMarker, "Bearer"} {
		if bytes.Contains(all.Bytes(), []byte(v)) {
			t.Errorf("a capture or event carries %q", v)
		}
	}
}

func TestCaptureOfAnExchangeH2(t *testing.T) {
	h := newHarness(t, allowlist(rule("api", "api.example.com")))
	h.script(rawAnswer("200 OK", "Content-Type: text/plain\r\nSet-Cookie: "+answerCooky+"\r\n", []byte("the answer")))
	cc, id := newH2Client(t, h, "api.example.com")
	resp := h2Do(t, cc, "POST", "https://api.example.com/v1/x", "hello", map[string]string{"Authorization": "Bearer " + secretMarker, "X-Custom": "visible"})
	if bodyOf(resp) != "the answer" {
		t.Fatalf("status %d", resp.StatusCode)
	}
	cc.Close()
	h.connectionRecord(id)
	xs := h.exchanges()
	if len(xs) != 1 || xs[0].CaptureKey == 0 {
		t.Fatalf("exchanges %+v", xs)
	}
	h.checkOrder()
	parts := h.assemble()[xs[0].CaptureKey]
	if string(parts[wire.CapturePartRequestBody].data) != "hello" || string(parts[wire.CapturePartResponseBody].data) != "the answer" {
		t.Errorf("bodies %q %q", parts[wire.CapturePartRequestBody].data, parts[wire.CapturePartResponseBody].data)
	}
	for _, name := range []string{wire.CapturePartRequestHeaders, wire.CapturePartResponseHeaders} {
		if bytes.Contains(parts[name].data, []byte(secretMarker)) || bytes.Contains(parts[name].data, []byte("answer-secret-9")) {
			t.Errorf("%s carries a secret", name)
		}
	}
}

func TestCaptureKeysAreDistinct(t *testing.T) {
	h := newHarness(t, allowlist(rule("api", "api.example.com")))
	for i := 0; i < 3; i++ {
		h.call("api.example.com", "GET /v1/x HTTP/1.1\r\nHost: api.example.com\r\n\r\n")
	}
	seen := map[uint64]bool{}
	for _, x := range h.exchanges() {
		if x.CaptureKey == 0 || seen[x.CaptureKey] {
			t.Errorf("key %d", x.CaptureKey)
		}
		seen[x.CaptureKey] = true
	}
	if len(seen) != 3 {
		t.Errorf("%d keys", len(seen))
	}
	h.checkOrder()
}

func TestCaptureKeepsAPartOverOneMiB(t *testing.T) {
	h := newHarness(t, allowlist(rule("api", "api.example.com")))
	big := bytes.Repeat([]byte("0123456789abcdef"), (1<<20+4096)/16)
	h.script(rawAnswer("200 OK", "Content-Type: application/octet-stream\r\n", big))
	_, body, _ := h.call("api.example.com", "GET /v1/big HTTP/1.1\r\nHost: api.example.com\r\n\r\n")
	if !bytes.Equal(body, big) {
		t.Fatalf("the guest got %d bytes, want %d", len(body), len(big))
	}
	xs := h.exchanges()
	if xs[0].BytesDown != uint64(len(big)) {
		t.Errorf("BytesDown %d", xs[0].BytesDown)
	}
	p := h.assemble()[xs[0].CaptureKey][wire.CapturePartResponseBody]
	if p == nil || p.cut || !p.last || !bytes.Equal(p.data, big) {
		t.Fatalf("part cut %v last %v, %d bytes", p != nil && p.cut, p != nil && p.last, len(p.data))
	}
	sum := sha512.Sum384(big)
	if p.size != uint64(len(big)) || p.sha != hex.EncodeToString(sum[:]) {
		t.Errorf("last chunk says size %d digest %s", p.size, p.sha)
	}
	h.checkOrder()
}

// Capture no longer stops at a run limit: many exchanges are all
// captured, each part with its size and digest.
func TestCaptureHasNoRunLimit(t *testing.T) {
	h := newHarness(t, allowlist(rule("api", "api.example.com")))
	h.script(rawAnswer("200 OK", "Content-Type: application/octet-stream\r\n", bytes.Repeat([]byte("x"), 2000)))
	for i := 0; i < 3; i++ {
		h.call("api.example.com", "GET /v1/big HTTP/1.1\r\nHost: api.example.com\r\n\r\n")
	}
	if stops := notesOf(h.events(), "capture-stopped"); len(stops) != 0 {
		t.Fatalf("%d capture-stopped events", len(stops))
	}
	all := h.assemble()
	for _, x := range h.exchanges() {
		if x.CaptureKey == 0 {
			t.Fatal("an exchange was not captured")
		}
		for name, p := range all[x.CaptureKey] {
			sum := sha512.Sum384(p.data)
			if !p.last || p.cut || p.size != uint64(len(p.data)) || p.sha != hex.EncodeToString(sum[:]) {
				t.Errorf("part %s: last %v cut %v size %d of %d", name, p.last, p.cut, p.size, len(p.data))
			}
		}
	}
	h.checkOrder()
}

func notesOf(evs []wire.Event, note string) []wire.Event {
	var out []wire.Event
	for _, e := range evs {
		if e.Attrs.Strings["note"] == note {
			out = append(out, e)
		}
	}
	return out
}

func TestWebSocketIsCapturedByHeadersOnly(t *testing.T) {
	h := newHarness(t, allowlist(rule("api", "api.example.com")))
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(time.Millisecond) {
		h.srv.tap.mu.Lock()
		running := h.srv.tap.running
		h.srv.tap.mu.Unlock()
		if running {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the tee did not start")
		}
	}
	tp := &tap{t: h.srv.tap, key: 9, now: time.Now}
	tp.response(&httpcanon.Response{StatusCode: 101, Header: httpcanon.Header{{Name: "x-a", Value: "b"}}, WebSocket: &httpcanon.WebSocketAnswer{}})
	tp.finish()()
	var got []string
	for _, c := range h.captures() {
		got = append(got, c.Part)
	}
	if strings.Join(got, ",") != wire.CapturePartResponseHeaders {
		t.Errorf("captured %v", got)
	}
}

func TestNothingCapturedForABlockedRequest(t *testing.T) {
	h := newHarness(t, allowlist(rule("api", "api.example.com")))
	c, id := h.dial("other.example.com", 443)
	tc, err := h.tlsClient(c, "other.example.com")
	if err != nil {
		t.Fatal(err)
	}
	resp := roundTrip(t, tc, bufio.NewReader(tc), "GET / HTTP/1.1\r\nHost: other.example.com\r\n\r\n")
	if resp.StatusCode != 403 {
		t.Fatalf("status %d", resp.StatusCode)
	}
	_ = tc.Close()
	h.connectionRecord(id)
	if n := len(h.captures()); n != 0 {
		t.Errorf("%d capture records for a blocked request", n)
	}
	for _, x := range h.exchanges() {
		if x.CaptureKey != 0 {
			t.Errorf("blocked exchange has a capture key")
		}
	}
}

// ---------------------------------------------------------------------
// the decoder through the proxy

func anthropicHarness(t *testing.T, opts ...func(*Config)) *harness {
	return newHarness(t, allowlist(rule("anthropic", "api.anthropic.com")), opts...)
}

func kindList(evs []wire.Event) string {
	var out []string
	for _, e := range evs {
		k := e.Kind
		if n := e.Attrs.Strings["note"]; n != "" {
			k += ":" + n
		}
		if p := e.Attrs.Strings["phase"]; p != "" {
			k += ":" + p
		}
		out = append(out, k)
	}
	return strings.Join(out, " ")
}

func TestDecoderThroughTheProxy(t *testing.T) {
	h := anthropicHarness(t)
	sse1 := testdata(t, "turn1_response.sse")
	h.script(chunkedAnswer("Content-Type: text/event-stream\r\n", splitEvents(sse1)...))
	_, body, _ := h.call("api.anthropic.com", post("api.anthropic.com", "/v1/messages?beta=true", "Anthropic-Beta: context-1m-2025-08-07\r\n", testdata(t, "turn1_request.json")))
	if !bytes.Equal(body, sse1) {
		t.Fatalf("the guest got other bytes than the answer")
	}
	evs := h.events()
	if got, want := kindList(evs), "system:system-prompt system:reminder user assistant tool:call context"; got != want {
		t.Fatalf("events\n got %s\nwant %s", got, want)
	}
	last := evs[len(evs)-1]
	if last.Attrs.Ints["contextWindow"] != 1000000 || last.Attrs.Ints["contextTokens"] != 1592 {
		t.Errorf("context %+v", last.Attrs)
	}
	for _, e := range evs {
		if e.Ts <= 0 {
			t.Errorf("no time")
		}
	}
	// the second request of the thread, on a new stream
	sse2 := testdata(t, "turn2_response.sse")
	h.script(chunkedAnswer("Content-Type: text/event-stream\r\n", splitEvents(sse2)...))
	h.call("api.anthropic.com", post("api.anthropic.com", "/v1/messages", "", testdata(t, "turn2_request.json")))
	evs = h.events()[len(evs):]
	if got, want := kindList(evs), "tool:result assistant context"; got != want {
		t.Fatalf("events of turn 2\n got %s\nwant %s", got, want)
	}
	h.checkOrder()
	if xs := exchangeByPath(h, "/v1/messages"); len(xs) != 2 || xs[0].CaptureKey == 0 {
		t.Errorf("exchanges %+v", xs)
	}
}

func TestDecoderThroughTheProxyH2(t *testing.T) {
	h := anthropicHarness(t)
	sse := testdata(t, "turn1_response.sse")
	h.script(chunkedAnswer("Content-Type: text/event-stream\r\n", splitEvents(sse)...))
	cc, id := newH2Client(t, h, "api.anthropic.com")
	resp := h2Do(t, cc, "POST", "https://api.anthropic.com/v1/messages", string(testdata(t, "turn1_request.json")), map[string]string{"Content-Type": "application/json"})
	if bodyOf(resp) != string(sse) {
		t.Fatal("the guest got other bytes than the answer")
	}
	cc.Close()
	h.connectionRecord(id)
	if got, want := kindList(h.events()), "system:system-prompt system:reminder user assistant tool:call context"; got != want {
		t.Fatalf("events\n got %s\nwant %s", got, want)
	}
}

func TestOnlyMessagesAreDecoded(t *testing.T) {
	h := anthropicHarness(t)
	sse := testdata(t, "turn1_response.sse")
	h.script(chunkedAnswer("Content-Type: text/event-stream\r\n", splitEvents(sse)...))
	h.call("api.anthropic.com", post("api.anthropic.com", "/v1/messages/count_tokens", "", testdata(t, "turn1_request.json")))
	h.call("api.anthropic.com", "GET /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n")
	if n := len(h.events()); n != 0 {
		t.Errorf("%d events for other endpoints", n)
	}
	// another host is a plain exchange, captured and not decoded
	h2 := newHarness(t, allowlist(rule("api", "api.example.com")))
	h2.script(chunkedAnswer("Content-Type: text/event-stream\r\n", splitEvents(sse)...))
	h2.call("api.example.com", post("api.example.com", "/v1/messages", "", testdata(t, "turn1_request.json")))
	if n := len(h2.events()); n != 0 {
		t.Errorf("%d events for another host", n)
	}
	if n := len(h2.captures()); n == 0 {
		t.Error("another host is not captured")
	}
}

func TestModelErrorThroughTheProxy(t *testing.T) {
	h := anthropicHarness(t)
	h.script(rawAnswer("529 Overloaded", "Content-Type: application/json\r\n", []byte(`{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}`)))
	resp, _, _ := h.call("api.anthropic.com", post("api.anthropic.com", "/v1/messages", "", testdata(t, "side_request.json")))
	if resp.StatusCode != 529 {
		t.Fatalf("status %d", resp.StatusCode)
	}
	errs := notesOf(h.events(), "model-error")
	if len(errs) != 1 || errs[0].Status != "error" || !strings.Contains(errs[0].Text, "overloaded_error: Overloaded") {
		t.Fatalf("events %s", kindList(h.events()))
	}
}

func TestCompressedAnswerIsNotGuessed(t *testing.T) {
	h := anthropicHarness(t)
	gz := []byte("\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03\x4b\x4c\x4a\x06\x00\xc2\x41\x24\x35\x03\x00\x00\x00")
	h.script(rawAnswer("200 OK", "Content-Type: application/json\r\nContent-Encoding: gzip\r\n", gz))
	_, body, _ := h.call("api.anthropic.com", post("api.anthropic.com", "/v1/messages", "", testdata(t, "side_request.json")))
	if !bytes.Equal(body, gz) {
		t.Error("the guest got other bytes")
	}
	if got := kindList(h.events()); got != "system:system-prompt user system:unrecognized" {
		t.Errorf("events %s", got)
	}
}

func TestCompressedRequestIsNotDecoded(t *testing.T) {
	h := anthropicHarness(t)
	h.script(rawAnswer("200 OK", "Content-Type: application/json\r\n", []byte(`{}`)))
	h.call("api.anthropic.com", post("api.anthropic.com", "/v1/messages", "Content-Encoding: gzip\r\n", []byte("\x1f\x8b\x08\x00garbage")))
	if got := kindList(h.events()); got != "system:unrecognized" {
		t.Errorf("events %s", got)
	}
}

func TestHostileStreamsThroughTheProxy(t *testing.T) {
	long := strings.Repeat("x", 1<<20+1)
	start := "data: {\"type\":\"message_start\",\"message\":{\"model\":\"m\"}}\n\n"
	cases := map[string][][]byte{
		"line over the limit": {[]byte(start), []byte("data: " + long + "\n\n")},
		"not JSON":            {[]byte(start), []byte("data: nonsense\n\n")},
		"no message_stop":     {[]byte(start)},
		"ends mid event":      {[]byte(start), []byte("data: {\"type\":")},
	}
	for name, parts := range cases {
		t.Run(name, func(t *testing.T) {
			h := anthropicHarness(t)
			h.script(chunkedAnswer("Content-Type: text/event-stream\r\n", parts...))
			var want []byte
			for _, p := range parts {
				want = append(want, p...)
			}
			_, body, _ := h.call("api.anthropic.com", post("api.anthropic.com", "/v1/messages", "", testdata(t, "side_request.json")))
			if !bytes.Equal(body, want) {
				t.Fatalf("the guest got %d bytes, want %d", len(body), len(want))
			}
			if n := notesOf(h.events(), "unrecognized"); len(n) != 1 {
				t.Errorf("events %s", kindList(h.events()))
			}
			xs := exchangeByPath(h, "/v1/messages")
			if len(xs) != 1 || xs[0].BytesDown != uint64(len(want)) {
				t.Errorf("exchange %+v", xs)
			}
		})
	}
}

// ---------------------------------------------------------------------
// the tee never slows or fails the traffic

// A full queue makes the body copy wait. The answer waits for the
// stuck reader and, once it reads, arrives whole, with no gap and no cut.
func TestFullQueueMakesTheBodyWait(t *testing.T) {
	h := anthropicHarness(t)
	waitRunning(t, h)
	h.srv.tap.maxItems = 2
	sse := testdata(t, "turn1_response.sse")
	h.script(chunkedAnswer("Content-Type: text/event-stream\r\n", splitEvents(sse)...))
	// The drain goroutine cannot write a record, so the queue fills.
	release := h.records.block()
	defer release()
	c, id := h.dial("api.anthropic.com", 443)
	tc, err := h.tlsClient(c, "api.anthropic.com")
	if err != nil {
		t.Fatal(err)
	}
	_ = tc.SetDeadline(time.Time{})
	answered := make(chan []byte, 1)
	go func() {
		_, _ = io.WriteString(tc, post("api.anthropic.com", "/v1/messages", "", testdata(t, "turn1_request.json")))
		resp, err := http.ReadResponse(bufio.NewReader(tc), nil)
		if err != nil {
			answered <- nil
			return
		}
		b, _ := io.ReadAll(resp.Body)
		answered <- b
	}()
	select {
	case <-answered:
		t.Fatal("the answer passed while the tee could not take its copy")
	case <-time.After(500 * time.Millisecond):
	}
	release()
	var body []byte
	select {
	case body = <-answered:
	case <-time.After(20 * time.Second):
		t.Fatal("the answer did not go on after the reader read")
	}
	if !bytes.Equal(body, sse) {
		t.Fatalf("the guest got other bytes")
	}
	_ = tc.Close()
	h.connectionRecord(id)
	if n := notesOf(h.events(), "gap"); len(n) != 0 {
		t.Errorf("events %s", kindList(h.events()))
	}
	xs := exchangeByPath(h, "/v1/messages")
	if len(xs) != 1 || xs[0].BytesDown != uint64(len(sse)) {
		t.Fatalf("exchange %+v", xs)
	}
	p := h.assemble()[xs[0].CaptureKey][wire.CapturePartResponseBody]
	if p == nil || p.cut || !p.last || !bytes.Equal(p.data, sse) {
		t.Errorf("response part %+v", p)
	}
}

func TestPanicInTheTeeIsRecovered(t *testing.T) {
	for _, stage := range []string{"feed", "handle"} {
		t.Run(stage, func(t *testing.T) {
			h := newHarness(t, allowlist(rule("api", "api.example.com")))
			var n atomic.Int32
			h.srv.tap.fault = func(s string) {
				if s == stage && n.Add(1) == 2 {
					panic("test fault")
				}
			}
			answer := bytes.Repeat([]byte("a"), 100000)
			h.script(rawAnswer("200 OK", "Content-Type: text/plain\r\n", answer))
			_, body, _ := h.call("api.example.com", post("api.example.com", "/v1/x", "", []byte("hello")))
			if !bytes.Equal(body, answer) {
				t.Fatalf("the guest got %d bytes", len(body))
			}
			if x := h.exchanges(); len(x) != 1 || x[0].BytesDown != uint64(len(answer)) || x[0].Status != 200 {
				t.Fatalf("exchange %+v", x)
			}
			if !strings.Contains(string(h.logs.bytes()), "tap fault recovered") {
				t.Error("the fault was not logged")
			}
			// the next exchange is captured whole
			_, body, _ = h.call("api.example.com", post("api.example.com", "/v1/x", "", []byte("again")))
			if !bytes.Equal(body, answer) {
				t.Fatal("the second answer differs")
			}
			xs := h.exchanges()
			p := h.assemble()[xs[1].CaptureKey][wire.CapturePartRequestBody]
			if p == nil || string(p.data) != "again" {
				t.Errorf("second capture %+v", p)
			}
		})
	}
}

// With the decoder and the capture on or off, the guest gets the same bytes
// and the exchange record counts the same.
func TestTeeDoesNotChangeTheTraffic(t *testing.T) {
	sse := testdata(t, "turn1_response.sse")
	req := testdata(t, "turn1_request.json")
	type result struct {
		status         int
		header         string
		body           []byte
		up, down       uint64
		captured, evts int
	}
	run := func(t *testing.T, h2 bool, opts ...func(*Config)) result {
		h := anthropicHarness(t, opts...)
		h.script(chunkedAnswer("Content-Type: text/event-stream\r\nX-Request-Id: req_1\r\n", splitEvents(sse)...))
		var r result
		if h2 {
			cc, id := newH2Client(t, h, "api.anthropic.com")
			resp := h2Do(t, cc, "POST", "https://api.anthropic.com/v1/messages", string(req), map[string]string{"Content-Type": "application/json"})
			r.status, r.body = resp.StatusCode, []byte(bodyOf(resp))
			r.header = resp.Header.Get("Content-Type") + "|" + resp.Header.Get("X-Request-Id")
			cc.Close()
			h.connectionRecord(id)
		} else {
			resp, body, _ := h.call("api.anthropic.com", post("api.anthropic.com", "/v1/messages", "", req))
			r.status, r.body = resp.StatusCode, body
			r.header = resp.Header.Get("Content-Type") + "|" + resp.Header.Get("X-Request-Id")
		}
		x := h.exchanges()[0]
		r.up, r.down = x.BytesUp, x.BytesDown
		r.captured, r.evts = len(h.captures()), len(h.events())
		return r
	}
	for _, h2 := range []bool{false, true} {
		t.Run(fmt.Sprintf("h2=%v", h2), func(t *testing.T) {
			off := run(t, h2, func(c *Config) { c.DisableCapture, c.DisableDecoder = true, true })
			if off.captured != 0 || off.evts != 0 || off.status != 200 || !bytes.Equal(off.body, sse) {
				t.Fatalf("baseline %+v", off)
			}
			for name, opt := range map[string]func(*Config){
				"both on":      func(*Config) {},
				"capture only": func(c *Config) { c.DisableDecoder = true },
				"decoder only": func(c *Config) { c.DisableCapture = true },
			} {
				got := run(t, h2, opt)
				if got.status != off.status || got.header != off.header || !bytes.Equal(got.body, off.body) || got.up != off.up || got.down != off.down {
					t.Errorf("%s: traffic differs from the baseline: %+v vs %+v", name, got.header, off.header)
				}
				if name != "decoder only" && got.captured == 0 || name != "capture only" && got.evts == 0 {
					t.Errorf("%s: captured %d, events %d", name, got.captured, got.evts)
				}
			}
		})
	}
}

// The wait of an exchange for its capture records delays the exchange record
// and the connection record only. The guest's answer, its next request on the
// same stream, and the closing of its connection do not wait for it.
func TestCaptureWaitNeverDelaysTheGuest(t *testing.T) {
	const bound = 2 * time.Second // the capture wait has no limit
	t.Run("h1 keep-alive", func(t *testing.T) {
		h := newHarness(t, allowlist(rule("api", "api.example.com")))
		h.script(rawAnswer("200 OK", "Content-Type: text/plain\r\n", []byte("ok")))
		release := h.records.block() // the drain goroutine cannot write
		defer release()
		c, id := h.dial("api.example.com", 443)
		tc, err := h.tlsClient(c, "api.example.com")
		if err != nil {
			t.Fatal(err)
		}
		br := bufio.NewReader(tc)
		start := time.Now()
		for i := 0; i < 3; i++ {
			if resp := roundTrip(t, tc, br, "GET /v1/x HTTP/1.1\r\nHost: api.example.com\r\n\r\n"); resp.StatusCode != 200 {
				t.Fatalf("status %d", resp.StatusCode)
			}
		}
		if d := time.Since(start); d > bound {
			t.Errorf("two requests took %v while capture records were stuck", d)
		}
		_ = tc.Close()
		release()
		h.connectionRecord(id)
		h.checkOrder()
	})
	t.Run("h2 answer ends", func(t *testing.T) {
		h := newHarness(t, allowlist(rule("api", "api.example.com")))
		h.script(rawAnswer("200 OK", "Content-Type: text/plain\r\n", []byte("ok")))
		release := h.records.block()
		defer release()
		cc, id := newH2Client(t, h, "api.example.com")
		start := time.Now()
		for i := 0; i < 2; i++ {
			if resp := h2Do(t, cc, "GET", "https://api.example.com/v1/x", "", nil); bodyOf(resp) != "ok" {
				t.Fatalf("status %d", resp.StatusCode)
			}
		}
		if d := time.Since(start); d > bound {
			t.Errorf("two requests took %v while capture records were stuck", d)
		}
		release()
		cc.Close()
		h.connectionRecord(id)
		h.checkOrder()
	})
}

// ---------------------------------------------------------------------
// fixes

// A closed connection gives its stream slot back at once, while its
// capture records are still waiting.
func TestStreamSlotIsFreeWhileCaptureDrains(t *testing.T) {
	h := newHarness(t, allowlist(rule("api", "api.example.com")))
	h.srv.sem = make(chan struct{}, 1)
	h.script(rawAnswer("200 OK", "Content-Type: text/plain\r\n", []byte("ok")))
	release := h.records.block()
	defer release()
	c, id := h.dial("api.example.com", 443)
	tc, err := h.tlsClient(c, "api.example.com")
	if err != nil {
		t.Fatal(err)
	}
	if resp := roundTrip(t, tc, bufio.NewReader(tc), "GET /v1/x HTTP/1.1\r\nHost: api.example.com\r\n\r\n"); resp.StatusCode != 200 {
		t.Fatalf("status %d", resp.StatusCode)
	}
	_ = tc.Close()
	start := time.Now()
	// the next connection must be served although records are stuck
	for len(h.srv.sem) != 0 {
		if time.Since(start) > 2*time.Second {
			t.Fatal("the slot was still held while capture waited")
		}
		time.Sleep(5 * time.Millisecond)
	}
	c2, _ := h.dial("api.example.com", 443)
	tc2, err := h.tlsClient(c2, "api.example.com")
	if err != nil {
		t.Fatal(err)
	}
	if resp := roundTrip(t, tc2, bufio.NewReader(tc2), "GET /v1/x HTTP/1.1\r\nHost: api.example.com\r\n\r\n"); resp.StatusCode != 200 {
		t.Fatalf("status %d", resp.StatusCode)
	}
	if d := time.Since(start); d > 2*time.Second {
		t.Errorf("took %v", d)
	}
	_ = tc2.Close()
	release()
	h.connectionRecord(id)
	h.checkOrder()
	// the exchange record comes before its connection record
	seen := map[uint64]bool{}
	for _, m := range h.recordList() {
		switch r := m.(type) {
		case wire.Exchange:
			seen[r.ConnectionID] = true
		case wire.Connection:
			if !seen[r.ID] && r.Visibility == wire.VisibilityInspected {
				t.Errorf("connection %d recorded before its exchange", r.ID)
			}
		}
	}
}

// Once a stream is closed no exchange is added to it, so a late handler
// never touches a counter that is being waited on.
func TestLateExchangeIsNotAddedToAClosedStream(t *testing.T) {
	h := newHarness(t, allowlist(rule("api", "api.example.com")))
	st := &stream{s: h.srv}
	st.raw = &countConn{}
	if !st.addPending() {
		t.Fatal("an open stream refused an exchange")
	}
	st.pmu.Lock()
	st.closed = true
	st.pmu.Unlock()
	if st.addPending() {
		t.Fatal("a closed stream took an exchange")
	}
	h.srv.wg.Done() // the one taken above
}

// Items with bytes of any kind count against the queue bound.
func TestQueueBoundCoversHeaderItems(t *testing.T) {
	h := newHarness(t, allowlist(rule("api", "api.example.com")))
	waitRunning(t, h)
	release := h.records.block()
	defer release()
	tp := &tap{t: h.srv.tap, key: 1, now: time.Now}
	big := bytes.Repeat([]byte("h"), 1<<20)
	var queuedItems atomic.Int32
	go func() {
		for i := 0; i < 40; i++ {
			if h.srv.tap.put(tapItem{kind: itemPart, tap: tp, part: partReqHeaders, data: big}) {
				queuedItems.Add(1)
			}
		}
	}()
	time.Sleep(300 * time.Millisecond)
	h.srv.tap.mu.Lock()
	queued := h.srv.tap.qbytes
	h.srv.tap.mu.Unlock()
	if queued > TapQueueBytes {
		t.Errorf("%d bytes queued over a bound of %d", queued, TapQueueBytes)
	}
	if n := queuedItems.Load(); n == 40 {
		t.Error("every item got in past the bound; the feeder did not wait")
	}
}

func waitRunning(t *testing.T, h *harness) {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(time.Millisecond) {
		h.srv.tap.mu.Lock()
		running := h.srv.tap.running
		h.srv.tap.mu.Unlock()
		if running {
			return
		}
		if time.Now().After(deadline) {
			t.Fatal("the tee did not start")
		}
	}
}

// The end of an exchange waits for its capture records without a time
// limit, past the 5 s it once gave up after, and nothing of it is dropped.
func TestFinishWaitsForEveryCaptureRecord(t *testing.T) {
	if testing.Short() {
		t.Skip("waits past 5 s")
	}
	h := newHarness(t, allowlist(rule("api", "api.example.com")))
	waitRunning(t, h)
	release := h.records.block()
	defer release()
	tp := &tap{t: h.srv.tap, key: 5, now: time.Now}
	tp.headers(partReqHeaders, httpcanon.Header{{Name: "a", Value: "1"}}) // in flight, blocked
	time.Sleep(50 * time.Millisecond)
	tp.headers(partRespHeaders, httpcanon.Header{{Name: "b", Value: "2"}}) // queued behind it
	waited := make(chan struct{})
	go func() { tp.finish()(); close(waited) }()
	select {
	case <-waited:
		t.Fatal("the exchange stopped waiting while its capture records were stuck")
	case <-time.After(5500 * time.Millisecond):
	}
	release()
	select {
	case <-waited:
	case <-time.After(5 * time.Second):
		t.Fatal("the wait did not end once the records were written")
	}
	p := h.assemble()[5]
	for _, name := range []string{wire.CapturePartRequestHeaders, wire.CapturePartResponseHeaders} {
		if q := p[name]; q == nil || !q.last || q.cut {
			t.Errorf("part %s: %+v", name, q)
		}
	}
}

// The stop does not wait for ever on a drain that cannot write.
func TestStopIsBounded(t *testing.T) {
	h := newHarness(t, allowlist(rule("api", "api.example.com")))
	waitRunning(t, h)
	h.srv.tap.stopWait = 100 * time.Millisecond
	release := h.records.block()
	defer release()
	tp := &tap{t: h.srv.tap, key: 6, now: time.Now}
	tp.headers(partReqHeaders, httpcanon.Header{{Name: "a", Value: "1"}})
	time.Sleep(50 * time.Millisecond)
	done := make(chan struct{})
	go func() { h.srv.tap.stop(); close(done) }()
	select {
	case <-done:
	case <-time.After(3 * time.Second):
		t.Fatal("stop waited on a stuck drain")
	}
}

func TestWiderRedactionByName(t *testing.T) {
	for _, n := range []string{"X-Goog-Api-Key", "x-custom-token", "X-App-Secret", "x-service-auth", "X-Auth-Token", "X-Amz-Security-Token"} {
		if !redactedHeader(n) {
			t.Errorf("%s is not redacted", n)
		}
	}
	for _, n := range []string{"x-custom", "content-type", "x-token-count", "authority", "x-request-id"} {
		if redactedHeader(n) {
			t.Errorf("%s is redacted", n)
		}
	}
	got := pairs(t, headersJSON(httpcanon.Header{{Name: "X-Goog-Api-Key", Value: "g"}, {Name: "x-keep", Value: "k"}}))
	if got[0][1] != redactedValue || got[1][1] != "k" {
		t.Errorf("%v", got)
	}
}
