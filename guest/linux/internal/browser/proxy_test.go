package browser

import (
	"bufio"
	"context"
	"encoding/binary"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestFlagsOpenThePipeOnly(t *testing.T) {
	want := []string{"--headless=new", "--remote-debugging-pipe", "--user-data-dir=/var/lib/aviary-browser/profile",
		"--disable-quic", "--no-first-run", "--no-default-browser-check", "--password-store=basic",
		"--disable-background-networking", "--disable-sync", "--metrics-recording-only", "--hide-scrollbars",
		"--window-size=1280,800", "--force-device-scale-factor=2", "--disable-component-update",
		"--user-agent=" + UserAgent, "--disable-blink-features=AutomationControlled"}
	if strings.Contains(UserAgent, "Headless") || !strings.Contains(UserAgent, "Chrome/161.") {
		t.Fatalf("user agent %q", UserAgent)
	}
	if !slices.Equal(Flags, want) {
		t.Fatalf("flags %v", Flags)
	}
	// Negative: no TCP debugging port, address or sandbox switch, so no
	// process in the VM can reach Chromium but through the pipe.
	for _, a := range Args("") {
		for _, bad := range []string{"remote-debugging-port", "remote-debugging-address", "no-sandbox", "remote-allow-origins"} {
			if strings.Contains(a, bad) {
				t.Fatalf("argument %q", a)
			}
		}
	}
	if args := Args(""); args[len(args)-1] != StartURL || StartURL != "https://iraven.io" {
		t.Fatalf("args %v", args)
	}
	// The host's start page is the last argument, after the flags.
	if args := Args("https://example.com/a"); args[len(args)-1] != "https://example.com/a" ||
		len(args) != len(Flags)+1 {
		t.Fatalf("args %v", args)
	}
	if ChromePath != "/opt/aviary-browser/chromium/chrome" {
		t.Fatal(ChromePath)
	}
}

func TestSetupOncePerBrowser(t *testing.T) {
	_, f, _ := newTestBrowser(t)
	dl := f.waitMethod("Browser.setDownloadBehavior")
	if !contains(dl.Params, `"behavior":"allowAndName"`) || !contains(dl.Params, `"downloadPath":"/home/agent/Downloads"`) {
		t.Fatalf("download behavior %s", dl.Params)
	}
	f.waitMethod("Target.setDiscoverTargets")
	var denied []string
	for _, c := range f.commands() {
		if c.Method == "Browser.setPermission" {
			if !contains(c.Params, `"setting":"denied"`) || contains(c.Params, "origin") {
				t.Fatalf("permission %s", c.Params)
			}
			denied = append(denied, string(c.Params))
		}
	}
	if len(denied) != 7 {
		t.Fatalf("%d permissions denied", len(denied))
	}
}

func TestHandlerRefusesOutsiders(t *testing.T) {
	f := newFakeChrome(t)
	b := New(Config{Launch: f.launch, Clock: &fakeClock{}})
	b.profileDone()
	t.Cleanup(b.Stop)
	h := b.Handler(func() bool { return true })
	cases := []struct {
		name, remote, host, origin string
	}{
		// Negative: a peer that is not the loopback.
		{"remote peer", "10.0.2.15:40000", "127.0.0.1:9222", ""},
		{"remote v6 peer", "[fd00::2]:40000", "127.0.0.1:9222", ""},
		// Negative: a DNS name rebound to the loopback.
		{"foreign host", "127.0.0.1:40000", "evil.example:9222", ""},
		// Negative: a web page, Chromium's own among them.
		{"origin", "127.0.0.1:40000", "127.0.0.1:9222", "https://evil.example"},
	}
	for _, path := range []string{"/json/version", "/json/list", BrowserPath} {
		for _, c := range cases {
			r := httptest.NewRequest(http.MethodGet, "http://"+c.host+path, nil)
			r.RemoteAddr, r.Host = c.remote, c.host
			if c.origin != "" {
				r.Header.Set("Origin", c.origin)
			}
			w := httptest.NewRecorder()
			h.ServeHTTP(w, r)
			if w.Code != http.StatusForbidden {
				t.Fatalf("%s %s: status %d", c.name, path, w.Code)
			}
		}
	}
	if f.launches != 0 {
		t.Fatal("a refused request started chromium")
	}
	// Negative: before the run (allowed false) nothing is served.
	r := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:9222/json/version", nil)
	r.RemoteAddr = "127.0.0.1:40000"
	w := httptest.NewRecorder()
	b.Handler(func() bool { return false }).ServeHTTP(w, r)
	if w.Code != http.StatusServiceUnavailable || f.launches != 0 {
		t.Fatalf("status %d, launches %d", w.Code, f.launches)
	}
}

// wsClient is a minimal WebSocket client that sends no Origin, as a CDP
// client does.
type wsClient struct {
	t    *testing.T
	conn net.Conn
	r    *bufio.Reader
}

func dialWS(t *testing.T, addr string) *wsClient {
	t.Helper()
	conn, err := net.Dial("tcp", addr)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	_ = conn.SetDeadline(time.Now().Add(wait))
	_, _ = io.WriteString(conn, "GET "+BrowserPath+" HTTP/1.1\r\nHost: "+addr+"\r\nUpgrade: websocket\r\n"+
		"Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n")
	r := bufio.NewReader(conn)
	resp, err := http.ReadResponse(r, nil)
	if err != nil {
		t.Fatal(err)
	}
	if resp.StatusCode != http.StatusSwitchingProtocols {
		t.Fatalf("handshake status %d", resp.StatusCode)
	}
	return &wsClient{t: t, conn: conn, r: r}
}

func (c *wsClient) sendRaw(payload []byte) {
	hdr := []byte{0x81}
	switch n := len(payload); {
	case n < 126:
		hdr = append(hdr, 0x80|byte(n))
	default:
		hdr = append(hdr, 0x80|126, byte(n>>8), byte(n))
	}
	mask := []byte{1, 2, 3, 4}
	body := make([]byte, len(payload))
	for i := range payload {
		body[i] = payload[i] ^ mask[i%4]
	}
	if _, err := c.conn.Write(append(append(hdr, mask...), body...)); err != nil {
		c.t.Fatal(err)
	}
}

func (c *wsClient) send(v any) {
	raw, _ := json.Marshal(v)
	c.sendRaw(raw)
}

// read returns the next text message, or an error when the connection ends.
func (c *wsClient) read() (map[string]json.RawMessage, error) {
	var h [2]byte
	if _, err := io.ReadFull(c.r, h[:]); err != nil {
		return nil, err
	}
	if h[0]&0x0F == 0x8 {
		return nil, io.EOF
	}
	n := uint64(h[1] & 0x7F)
	switch n {
	case 126:
		var x [2]byte
		_, _ = io.ReadFull(c.r, x[:])
		n = uint64(binary.BigEndian.Uint16(x[:]))
	case 127:
		var x [8]byte
		_, _ = io.ReadFull(c.r, x[:])
		n = binary.BigEndian.Uint64(x[:])
	}
	buf := make([]byte, n)
	if _, err := io.ReadFull(c.r, buf); err != nil {
		return nil, err
	}
	var m map[string]json.RawMessage
	return m, json.Unmarshal(buf, &m)
}

func (c *wsClient) answer() map[string]json.RawMessage {
	c.t.Helper()
	for {
		m, err := c.read()
		if err != nil {
			c.t.Fatal(err)
		}
		if _, ok := m["id"]; ok {
			return m
		}
	}
}

func TestAgentEndpointEndToEnd(t *testing.T) {
	f := newFakeChrome(t)
	b := New(Config{Launch: f.launch, Clock: &fakeClock{}})
	b.profileDone()
	srv := httptest.NewServer(b.Handler(func() bool { return true }))
	t.Cleanup(func() { b.Stop(); srv.Close() })
	addr := strings.TrimPrefix(srv.URL, "http://")

	resp, err := http.Get(srv.URL + "/json/version")
	if err != nil {
		t.Fatal(err)
	}
	var v map[string]string
	_ = json.NewDecoder(resp.Body).Decode(&v)
	_ = resp.Body.Close()
	if v["webSocketDebuggerUrl"] != "ws://"+addr+BrowserPath || v["Browser"] != "Chrome/161.0.8219.4" {
		t.Fatalf("version %v", v)
	}
	if f.launches != 1 {
		t.Fatalf("%d launches", f.launches)
	}

	a, other := dialWS(t, addr), dialWS(t, addr)
	// Both clients use id 1: the proxy gives Chromium two ids and each
	// client its own answer.
	a.send(map[string]any{"id": 1, "method": "Target.getTargets"})
	other.send(map[string]any{"id": 1, "method": "Target.getBrowserContexts"})
	for _, c := range []*wsClient{a, other} {
		if m := c.answer(); string(m["id"]) != "1" || m["error"] != nil {
			t.Fatalf("answer %v", m)
		}
	}
	ids := map[int64]bool{}
	for _, c := range f.commands() {
		if ids[c.ID] {
			t.Fatalf("id %d sent twice to chromium", c.ID)
		}
		ids[c.ID] = true
	}

	// Negative: a malformed message closes only that agent's connection.
	a.sendRaw([]byte(`{"id":"x","method":`))
	if _, err := a.read(); err == nil {
		t.Fatal("the malformed client is still served")
	}
	other.send(map[string]any{"id": 2, "method": "Target.getTargets"})
	if m := other.answer(); string(m["id"]) != "2" {
		t.Fatalf("answer %v", m)
	}
	if f.stopped {
		t.Fatal("chromium stopped")
	}
}

func TestMalformedAgentMessages(t *testing.T) {
	for _, raw := range []string{
		`not json`, `[]`, `{"method":"Page.enable"}`, `{"id":-1,"method":"Page.enable"}`,
		`{"id":1.5,"method":"Page.enable"}`, `{"id":1}`, `{"id":1,"method":""}`,
		`{"id":1,"method":"Page.enable","params":[1]}`, `{"id":1,"method":"A"} {"id":2,"method":"B"}`,
	} {
		if _, err := parseAgent([]byte(raw)); err == nil {
			t.Fatalf("%s accepted", raw)
		}
	}
	m, err := parseAgent([]byte(`{"id":3,"method":"Page.enable","sessionId":"S1","extra":"dropped"}`))
	if err != nil || m.id != 3 || m.sessionID != "S1" || string(m.params) != "{}" {
		t.Fatalf("%+v %v", m, err)
	}
}

func TestDeniedMethods(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	tc := b.testClient(t)
	for i, method := range []string{"Browser.setDownloadBehavior", "Browser.grantPermissions", "Browser.close", "Tethering.bind"} {
		before := len(f.commands())
		tc.send(map[string]any{"id": i, "method": method})
		if m := tc.answer(); !contains(m["error"], "does not allow") {
			t.Fatalf("%s: %v", method, m)
		}
		b.sync(t)
		if cs := f.commands(); len(cs) != before+1 || cs[len(cs)-1].Method != "Browser.getVersion" {
			t.Fatalf("%s reached chromium: %v", method, methods(cs[before:]))
		}
	}
}

func TestAgentCannotUseAnotherSession(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://a.example/")}, "")
	b.sync(t)
	own, err := b.ownSession(context.Background(), "P1")
	if err != nil {
		t.Fatal(err)
	}
	agent := b.testClient(t)
	// Negative: the proxy's session, by sessionId and by detach.
	agent.send(map[string]any{"id": 1, "method": "Runtime.evaluate", "sessionId": own, "params": map[string]any{"expression": "1"}})
	agent.send(map[string]any{"id": 2, "method": "Target.detachFromTarget", "params": map[string]any{"sessionId": own}})
	agent.send(map[string]any{"id": 3, "method": "Target.detachFromTarget", "params": map[string]any{"targetId": "P1"}})
	for range 3 {
		if m := agent.answer(); !contains(m["error"], "-32001") {
			t.Fatalf("answer %v", m)
		}
	}
	b.sync(t)
	if f.has("Runtime.evaluate") || f.has("Target.detachFromTarget") {
		t.Fatalf("reached chromium: %v", methods(f.commands()))
	}
	// Events of the proxy's session never reach the agent.
	f.event("Page.frameNavigated", map[string]any{}, own)
	b.sync(t)
	if !agent.empty() {
		t.Fatalf("the agent got %v", agent.next())
	}
	// The agent's own session works.
	agent.send(map[string]any{"id": 4, "method": "Target.attachToTarget", "params": map[string]any{"targetId": "P1", "flatten": true}})
	m := agent.answer()
	var r struct {
		SessionID string `json:"sessionId"`
	}
	_ = json.Unmarshal(m["result"], &r)
	if r.SessionID == "" || r.SessionID == own {
		t.Fatalf("attach %v", m)
	}
	agent.send(map[string]any{"id": 5, "method": "Runtime.evaluate", "sessionId": r.SessionID, "params": map[string]any{"expression": "1"}})
	if m := agent.answer(); m["error"] != nil {
		t.Fatalf("answer %v", m)
	}
	// Another agent client cannot use it either.
	second := b.testClient(t)
	second.send(map[string]any{"id": 6, "method": "Runtime.evaluate", "sessionId": r.SessionID})
	if m := second.answer(); !contains(m["error"], "-32001") {
		t.Fatalf("answer %v", m)
	}
}
