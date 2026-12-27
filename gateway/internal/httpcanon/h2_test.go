package httpcanon

import (
	"bytes"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/net/http2"
	"golang.org/x/net/http2/hpack"
)

// h2Result is what the handler saw for one stream.
type h2Result struct {
	req *Request
	err error
}

// h2Outcome is what the raw client saw for one stream.
type h2Outcome struct {
	status string // ":status" of the answer, or ""
	reset  bool   // RST_STREAM or GOAWAY
}

type h2Client struct {
	t        *testing.T
	conn     net.Conn
	fr       *http2.Framer
	mu       sync.Mutex
	settings chan map[http2.SettingID]uint32
	streams  chan struct {
		id uint32
		o  h2Outcome
	}
	results chan h2Result
}

// newH2 starts ServeHTTP2 on one end of a pipe and a raw frame client on
// the other. The handler maps each stream with FromHTTP2 and answers 400
// with the reason on refusal.
func newH2(t *testing.T) *h2Client {
	t.Helper()
	srv, cli := net.Pipe()
	c := &h2Client{
		t:        t,
		conn:     cli,
		fr:       http2.NewFramer(cli, cli),
		settings: make(chan map[http2.SettingID]uint32, 1),
		streams: make(chan struct {
			id uint32
			o  h2Outcome
		}, 16),
		results: make(chan h2Result, 16),
	}
	c.fr.ReadMetaHeaders = hpack.NewDecoder(4096, nil)
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		req, err := FromHTTP2(r, tlsConn)
		c.results <- h2Result{req, err}
		if err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		_, _ = io.Copy(io.Discard, r.Body)
		w.WriteHeader(http.StatusOK)
	})
	served := make(chan struct{})
	go func() {
		ServeHTTP2(srv, handler)
		close(served)
	}()
	go c.readLoop()
	if _, err := io.WriteString(cli, http2.ClientPreface); err != nil {
		t.Fatal(err)
	}
	c.write(func() error { return c.fr.WriteSettings() })
	t.Cleanup(func() {
		_ = cli.Close()
		_ = srv.Close()
		select {
		case <-served:
		case <-time.After(5 * time.Second):
			t.Error("server did not stop")
		}
	})
	return c
}

func (c *h2Client) write(f func() error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if err := f(); err != nil {
		c.t.Errorf("write frame: %v", err)
	}
}

func (c *h2Client) readLoop() {
	for {
		f, err := c.fr.ReadFrame()
		if err != nil {
			// The server closed the connection: every open stream ended.
			select {
			case c.streams <- struct {
				id uint32
				o  h2Outcome
			}{0, h2Outcome{reset: true}}:
			default:
			}
			return
		}
		switch f := f.(type) {
		case *http2.SettingsFrame:
			if f.IsAck() {
				continue
			}
			m := map[http2.SettingID]uint32{}
			_ = f.ForeachSetting(func(s http2.Setting) error {
				m[s.ID] = s.Val
				return nil
			})
			select {
			case c.settings <- m:
			default:
			}
			// The ack is written from its own goroutine. net.Pipe has no
			// buffer: if this loop blocked on the write while the server
			// was writing a frame of its own, neither side would read
			// again. The pipe may already be closed at the end of a test.
			go func() {
				c.mu.Lock()
				_ = c.fr.WriteSettingsAck()
				c.mu.Unlock()
			}()
		case *http2.MetaHeadersFrame:
			c.streams <- struct {
				id uint32
				o  h2Outcome
			}{f.StreamID, h2Outcome{status: f.PseudoValue("status")}}
		case *http2.RSTStreamFrame:
			c.streams <- struct {
				id uint32
				o  h2Outcome
			}{f.StreamID, h2Outcome{reset: true}}
		case *http2.GoAwayFrame:
			c.streams <- struct {
				id uint32
				o  h2Outcome
			}{0, h2Outcome{reset: true}}
		}
	}
}

// send writes the fields in order, names as given, as one HEADERS frame and
// CONTINUATION frames of at most H2MaxFrameBytes. A write error is not a
// test failure: the server may close the connection while a refused block
// is still being sent, and outcome then reports a reset.
func (c *h2Client) send(id uint32, fields [][2]string) {
	var block bytes.Buffer
	enc := hpack.NewEncoder(&block)
	for _, f := range fields {
		_ = enc.WriteField(hpack.HeaderField{Name: f[0], Value: f[1]})
	}
	b := block.Bytes()
	c.mu.Lock()
	defer c.mu.Unlock()
	first := b[:min(len(b), H2MaxFrameBytes)]
	b = b[len(first):]
	if err := c.fr.WriteHeaders(http2.HeadersFrameParam{
		StreamID: id, BlockFragment: first, EndStream: true, EndHeaders: len(b) == 0,
	}); err != nil {
		return
	}
	for len(b) > 0 {
		part := b[:min(len(b), H2MaxFrameBytes)]
		b = b[len(part):]
		if err := c.fr.WriteContinuation(id, len(b) == 0, part); err != nil {
			return
		}
	}
}

func (c *h2Client) outcome(id uint32) h2Outcome {
	c.t.Helper()
	timeout := time.After(5 * time.Second)
	for {
		select {
		case s := <-c.streams:
			if s.id == id || s.id == 0 {
				return s.o
			}
		case <-timeout:
			c.t.Fatalf("no answer on stream %d", id)
		}
	}
}

func get(authority string, extra ...[2]string) [][2]string {
	f := [][2]string{{":method", "GET"}, {":scheme", "https"}, {":authority", authority}, {":path", "/v1/models?x=1"}}
	return append(f, extra...)
}

func TestH2Settings(t *testing.T) {
	c := newH2(t)
	select {
	case m := <-c.settings:
		if m[http2.SettingMaxConcurrentStreams] != H2MaxConcurrentStreams {
			t.Fatalf("streams %d", m[http2.SettingMaxConcurrentStreams])
		}
		if m[http2.SettingMaxFrameSize] != H2MaxFrameBytes {
			t.Fatalf("frame size %d", m[http2.SettingMaxFrameSize])
		}
		if v := m[http2.SettingMaxHeaderListSize]; v == 0 || v > 2*H2MaxHeaderListBytes {
			t.Fatalf("header list size %d", v)
		}
		if _, ok := m[http2.SettingEnableConnectProtocol]; ok {
			t.Fatal("extended CONNECT advertised")
		}
	case <-time.After(5 * time.Second):
		t.Fatal("no SETTINGS")
	}
}

func TestH2Canonical(t *testing.T) {
	c := newH2(t)
	c.send(1, get("API.example.com", [2]string{"cookie", "a=1"}, [2]string{"cookie", "b=2"}, [2]string{"x-api-key", secretMarker}))
	if o := c.outcome(1); o.status != "200" {
		t.Fatalf("outcome %+v", o)
	}
	res := <-c.results
	if res.err != nil {
		t.Fatal(res.err)
	}
	r := res.req
	if r.Proto != "HTTP/2.0" || r.Host != "api.example.com" || r.Target != "/v1/models?x=1" || r.Path != "/v1/models" || r.ContentLength != 0 {
		t.Fatalf("%+v", r)
	}
	want := Header{{Name: "cookie", Value: "a=1; b=2"}, {Name: "x-api-key", Value: secretMarker}}
	if len(r.Header) != 2 || r.Header[0] != want[0] || r.Header[1] != want[1] {
		t.Fatalf("header %v", r.Header)
	}
	var out bytes.Buffer
	if err := WriteRequest(&out, r); err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(out.String(), "GET /v1/models?x=1 HTTP/1.1\r\nhost: api.example.com\r\ncookie: a=1; b=2\r\n") {
		t.Fatalf("next hop %q", out.String())
	}
}

// Over HTTP/2: the target keeps its bytes.
func TestH2EncodedSlash(t *testing.T) {
	c := newH2(t)
	c.send(1, [][2]string{{":method", "GET"}, {":scheme", "https"}, {":authority", "api.example.com"}, {":path", "/@jest%2fcore"}})
	if o := c.outcome(1); o.status != "200" {
		t.Fatalf("outcome %+v", o)
	}
	res := <-c.results
	if res.err != nil {
		t.Fatal(res.err)
	}
	if res.req.Target != "/@jest%2fcore" || res.req.Path != "/@jest%2Fcore" {
		t.Fatalf("%+v", res.req)
	}
}

// TestH2RefusedByHandler: the server passes these streams on and FromHTTP2
// refuses them.
func TestH2RefusedByHandler(t *testing.T) {
	cases := []struct {
		name   string
		fields [][2]string
		want   Reason
	}{
		{":authority differs from TLS name", get("evil.example.net"), ReasonHostMismatch},
		{":authority port differs", get("api.example.com:8443"), ReasonHostMismatch},
		{"Host differs from :authority", get("api.example.com", [2]string{"host", "evil.example.net"}), ReasonHostMismatch},
		{"two Host", get("api.example.com", [2]string{"host", "api.example.com"}, [2]string{"host", "api.example.com"}), ReasonMultipleHost},
		{"CONNECT", [][2]string{{":method", "CONNECT"}, {":authority", "api.example.com:443"}}, ReasonConnect},
		{"path rule", [][2]string{{":method", "GET"}, {":scheme", "https"}, {":authority", "api.example.com"}, {":path", "/a/%2e%2e/b"}}, ReasonBadPath},
		{"encoded slash and dot dot", [][2]string{{":method", "GET"}, {":scheme", "https"}, {":authority", "api.example.com"}, {":path", "/a%2f..%2fb"}}, ReasonBadPath},
		{"asterisk", [][2]string{{":method", "OPTIONS"}, {":scheme", "https"}, {":authority", "api.example.com"}, {":path", "*"}}, ReasonBadTarget},
		{"lower-case method", [][2]string{{":method", "get"}, {":scheme", "https"}, {":authority", "api.example.com"}, {":path", "/"}}, ReasonBadMethod},
		{"differing content-length", get("api.example.com", [2]string{"content-length", "0"}, [2]string{"content-length", "1"}), ReasonRepeatedCL},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := newH2(t)
			c.send(1, tc.fields)
			o := c.outcome(1)
			select {
			case res := <-c.results:
				wantReason(t, res.err, tc.want)
				if o.status != "400" {
					t.Fatalf("outcome %+v", o)
				}
			default:
				if !o.reset && o.status != "400" {
					t.Fatalf("neither refused by the server nor by FromHTTP2: %+v", o)
				}
			}
		})
	}
}

// TestH2RefusedByServer: the HTTP/2 server refuses these before any
// handler runs. FromHTTP2 checks the same where the request shows it.
func TestH2RefusedByServer(t *testing.T) {
	big := strings.Repeat("a", H2MaxHeaderListBytes)
	cases := []struct {
		name   string
		fields [][2]string
	}{
		{"upper-case name", get("api.example.com", [2]string{"X-Api-Key", secretMarker})},
		{"connection", get("api.example.com", [2]string{"connection", "keep-alive"})},
		{"transfer-encoding", get("api.example.com", [2]string{"transfer-encoding", "chunked"})},
		{"upgrade", get("api.example.com", [2]string{"upgrade", "websocket"})},
		{"te gzip", get("api.example.com", [2]string{"te", "gzip"})},
		{"extended CONNECT", [][2]string{{":method", "CONNECT"}, {":protocol", "websocket"}, {":scheme", "https"}, {":authority", "api.example.com"}, {":path", "/ws"}}},
		{"unknown pseudo", get("api.example.com", [2]string{":evil", "1"})},
		{"pseudo after regular", [][2]string{{":method", "GET"}, {"x-a", "1"}, {":scheme", "https"}, {":authority", "api.example.com"}, {":path", "/"}}},
		{"no scheme", [][2]string{{":method", "GET"}, {":authority", "api.example.com"}, {":path", "/"}}},
		{"control in value", get("api.example.com", [2]string{"x-a", "a\x01b"})},
		{"header list too large", get("api.example.com", [2]string{"x-big", big}, [2]string{"x-big2", big})},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := newH2(t)
			c.send(1, tc.fields)
			o := c.outcome(1)
			if !o.reset && o.status == "200" {
				t.Fatalf("accepted: %+v", o)
			}
			select {
			case res := <-c.results:
				if res.err == nil {
					t.Fatalf("handler accepted %+v", res.req)
				}
			default:
			}
		})
	}
}

// TestFromHTTP2Direct covers the checks FromHTTP2 makes on its own, with
// requests the server would never pass, so the function holds if a later
// server lets one through.
func TestFromHTTP2Direct(t *testing.T) {
	base := func() *http.Request {
		r, _ := http.NewRequest("GET", "https://api.example.com/", nil)
		r.ProtoMajor, r.ProtoMinor = 2, 0
		r.RequestURI = "/"
		r.Header = http.Header{}
		return r
	}
	cases := []struct {
		name string
		edit func(*http.Request)
		want Reason
	}{
		{"HTTP/1.1", func(r *http.Request) { r.ProtoMajor = 1 }, ReasonBadVersion},
		{"connection", func(r *http.Request) { r.Header.Set("Connection", "close") }, ReasonH2ConnectionHeader},
		{"keep-alive", func(r *http.Request) { r.Header.Set("Keep-Alive", "1") }, ReasonH2ConnectionHeader},
		{"proxy-connection", func(r *http.Request) { r.Header.Set("Proxy-Connection", "1") }, ReasonH2ConnectionHeader},
		{"transfer-encoding", func(r *http.Request) { r.Header.Set("Transfer-Encoding", "chunked") }, ReasonH2ConnectionHeader},
		{"upgrade", func(r *http.Request) { r.Header.Set("Upgrade", "websocket") }, ReasonH2ConnectionHeader},
		{"te gzip", func(r *http.Request) { r.Header.Set("Te", "gzip") }, ReasonH2ConnectionHeader},
		{"pseudo", func(r *http.Request) { r.Header[":protocol"] = []string{"websocket"} }, ReasonH2Pseudo},
		{"bad name", func(r *http.Request) { r.Header["X A"] = []string{"1"} }, ReasonBadHeaderName},
		{"control", func(r *http.Request) { r.Header.Set("X-A", secretMarker+"\n") }, ReasonControlInValue},
		{"no authority", func(r *http.Request) { r.Host = "" }, ReasonNoHost},
		{"CONNECT", func(r *http.Request) { r.Method = "CONNECT" }, ReasonConnect},
		{"absolute path", func(r *http.Request) { r.RequestURI = "https://api.example.com/" }, ReasonBadTarget},
		{"too many", func(r *http.Request) {
			for i := 0; i <= MaxHeaderCount; i++ {
				r.Header.Add("X-N", "1")
			}
		}, ReasonTooManyHeaders},
		{"expect", func(r *http.Request) { r.Header.Set("Expect", "x") }, ReasonBadExpect},
		{"two content-length", func(r *http.Request) { r.Header["Content-Length"] = []string{"0", "0"} }, ReasonRepeatedCL},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			r := base()
			tc.edit(r)
			_, err := FromHTTP2(r, tlsConn)
			wantReason(t, err, tc.want)
		})
	}
	r := base()
	r.Header.Set("Te", "trailers")
	if _, err := FromHTTP2(r, tlsConn); err != nil {
		t.Fatalf("te: trailers refused: %v", err)
	}
}
