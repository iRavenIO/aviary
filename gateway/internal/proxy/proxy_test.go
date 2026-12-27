package proxy

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/ca"
	"github.com/iRavenIO/aviary/gateway/internal/httpcanon"
	"github.com/iRavenIO/aviary/gateway/internal/modelcheck"
	"github.com/iRavenIO/aviary/gateway/internal/netstack/handoff"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

const validMessages = `{"model":"claude-x","max_tokens":10,"messages":[{"role":"user","content":"hi"}]}`

func TestPlainHTTPAllowed(t *testing.T) {
	h := newHarness(t, allowlist(rule("docs", "docs.example.com")))
	c, id := h.dial("docs.example.com", 80)
	br := bufio.NewReader(c)
	resp := roundTrip(t, c, br, "GET /a?b=1 HTTP/1.1\r\nHost: docs.example.com\r\n\r\n")
	if resp.StatusCode != 200 || bodyOf(resp) != "ok" {
		t.Fatalf("status %d", resp.StatusCode)
	}
	// Keep-alive: a second request on the same stream.
	resp = roundTrip(t, c, br, "GET /c HTTP/1.1\r\nHost: docs.example.com\r\n\r\n")
	if resp.StatusCode != 200 {
		t.Fatalf("second status %d", resp.StatusCode)
	}
	_ = c.Close()
	rec := h.connectionRecord(id)
	if rec.Protocol != "http" || rec.Visibility != wire.VisibilityInspected || rec.Status != wire.StatusCompleted {
		t.Fatalf("record %+v", rec)
	}
	got := h.inj.requests()
	if len(got) != 2 || got[0].head.Host != "docs.example.com" || got[0].head.Scheme != "http" ||
		got[0].head.RuleID != "docs" || got[0].head.RunID != testRunID || got[0].req.URL.RequestURI() != "/a?b=1" {
		t.Fatalf("injector got %+v", got)
	}
	ex := h.exchanges()
	if len(ex) != 2 || ex[0].Status != 200 || ex[0].BytesDown != 2 || ex[0].Decision != wire.DecisionAllowed ||
		ex[0].RuleID != "docs" || ex[0].ConnectionID != id {
		t.Fatalf("exchanges %+v", ex)
	}
}

func TestTLSAllowedHTTP1(t *testing.T) {
	r := rule("api", "api.example.com")
	h := newHarness(t, allowlist(r))
	c, id := h.dial("api.example.com", 443)
	tc, err := h.tlsClient(c, "api.example.com")
	if err != nil {
		t.Fatalf("handshake: %v", err)
	}
	resp := roundTrip(t, tc, bufio.NewReader(tc), "POST /v1/x HTTP/1.1\r\nHost: api.example.com\r\nContent-Length: 5\r\n\r\nhello")
	if resp.StatusCode != 200 {
		t.Fatalf("status %d", resp.StatusCode)
	}
	_ = tc.Close()
	rec := h.connectionRecord(id)
	if rec.Protocol != "https" || rec.SNI != "api.example.com" || rec.ALPN != "http/1.1" {
		t.Fatalf("record %+v", rec)
	}
	got := h.inj.requests()
	if len(got) != 1 || got[0].head.Scheme != "https" || string(got[0].body) != "hello" {
		t.Fatalf("injector got %+v", got)
	}
}

// h2Client is an HTTP/2-only client whose one connection is a guest
// stream. Close ends the stream.
type h2Client struct {
	tr *http.Transport
	tc *tls.Conn
}

func (c *h2Client) Close() {
	c.tr.CloseIdleConnections()
	_ = c.tc.Close()
}

func newH2Client(t *testing.T, h *harness, name string) (*h2Client, uint64) {
	t.Helper()
	c, id := h.dial(name, 443)
	tc, err := h.tlsClient(c, name, "h2")
	if err != nil {
		t.Fatalf("handshake: %v", err)
	}
	_ = tc.SetDeadline(time.Time{})
	var used sync.Once
	var p http.Protocols
	p.SetHTTP2(true)
	tr := &http.Transport{Protocols: &p, DialTLSContext: func(context.Context, string, string) (net.Conn, error) {
		dialed := false
		used.Do(func() { dialed = true })
		if !dialed {
			return nil, errors.New("one stream only")
		}
		return tc, nil
	}}
	cc := &h2Client{tr: tr, tc: tc}
	t.Cleanup(cc.Close)
	return cc, id
}

func h2Do(t *testing.T, cc *h2Client, method, url, body string, hdr map[string]string) *http.Response {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	t.Cleanup(cancel)
	var rd io.Reader
	if body != "" {
		rd = strings.NewReader(body)
	}
	req, err := http.NewRequestWithContext(ctx, method, url, rd)
	if err != nil {
		t.Fatal(err)
	}
	for k, v := range hdr {
		req.Header.Set(k, v)
	}
	resp, err := cc.tr.RoundTrip(req)
	if err != nil {
		t.Fatalf("h2 round trip: %v", err)
	}
	b, _ := io.ReadAll(resp.Body)
	resp.Body = io.NopCloser(bytes.NewReader(b))
	return resp
}

func TestTLSAllowedHTTP2(t *testing.T) {
	h := newHarness(t, allowlist(rule("api", "api.example.com")))
	cc, id := newH2Client(t, h, "api.example.com")
	resp := h2Do(t, cc, "POST", "https://api.example.com/v1/x", "hello", nil)
	if resp.StatusCode != 200 || bodyOf(resp) != "ok" {
		t.Fatalf("status %d", resp.StatusCode)
	}
	cc.Close()
	if rec := h.connectionRecord(id); rec.ALPN != "h2" {
		t.Fatalf("record %+v", rec)
	}
	if got := h.inj.requests(); len(got) != 1 || string(got[0].body) != "hello" || got[0].req.Host != "api.example.com" {
		t.Fatalf("injector got %+v", got)
	}
}

// The Host field names a host other than the TLS name.
func TestSNIAndHostMismatch(t *testing.T) {
	h := newHarness(t, allowlist(rule("api", "api.example.com"), rule("other", "other.example.com")))
	c, id := h.dial("api.example.com", 443)
	tc, err := h.tlsClient(c, "api.example.com")
	if err != nil {
		t.Fatalf("handshake: %v", err)
	}
	resp := roundTrip(t, tc, bufio.NewReader(tc), "GET / HTTP/1.1\r\nHost: other.example.com\r\n\r\n")
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("status %d", resp.StatusCode)
	}
	mustContain(t, bodyOf(resp), "Aviary")
	_ = tc.Close()
	if rec := h.connectionRecord(id); rec.Status != wire.StatusRefused || rec.Reason == "" {
		t.Fatalf("record %+v", rec)
	}
	if n := len(h.inj.requests()); n != 0 {
		t.Fatalf("injector got %d requests", n)
	}
}

// The TLS name differs from the name av-netstack handed out.
func TestSNIDiffersFromHandoff(t *testing.T) {
	h := newHarness(t, allowlist(rule("api", "api.example.com"), rule("other", "other.example.com")))
	c, id := h.dial("api.example.com", 443)
	if _, err := h.tlsClient(c, "other.example.com"); err == nil {
		t.Fatal("handshake succeeded")
	}
	if rec := h.connectionRecord(id); rec.Status != wire.StatusReset || rec.Reason != ReasonTLSNameDiffers {
		t.Fatalf("record %+v", rec)
	}
}

func TestHTTP2AuthorityMismatch(t *testing.T) {
	h := newHarness(t, allowlist(rule("api", "api.example.com"), rule("other", "other.example.com")))
	cc, id := newH2Client(t, h, "api.example.com")
	resp := h2Do(t, cc, "GET", "https://other.example.com/", "", nil)
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("status %d", resp.StatusCode)
	}
	cc.Close()
	if rec := h.connectionRecord(id); rec.Status != wire.StatusRefused {
		t.Fatalf("record %+v", rec)
	}
	if n := len(h.inj.requests()); n != 0 {
		t.Fatalf("injector got %d requests", n)
	}
}

// TLS to a direct address: the run CA excludes every address, so there is
// no leaf and the stream is reset.
func TestTLSNameCannotMint(t *testing.T) {
	h := newHarness(t, &wire.Start{Mode: wire.ModeOpen})
	c, id := h.dial("", 443)
	if _, err := h.tlsClient(c, "api.example.com"); err == nil {
		t.Fatal("handshake succeeded")
	}
	if rec := h.connectionRecord(id); rec.Status != wire.StatusReset || rec.Reason != ReasonTLSNoName {
		t.Fatalf("record %+v", rec)
	}
	// localhost is never minted for, even if a hand-off named it.
	c, id = h.dial("localhost", 443)
	if _, err := h.tlsClient(c, "localhost"); err == nil {
		t.Fatal("handshake succeeded")
	}
	if rec := h.connectionRecord(id); rec.Status != wire.StatusReset {
		t.Fatalf("record %+v", rec)
	}
	if n := len(h.inj.requests()); n != 0 {
		t.Fatalf("injector got %d requests", n)
	}
}

// A Content-Length and Transfer-Encoding pair, with a second request
// hidden in the body.
func TestRequestSmugglingPair(t *testing.T) {
	h := newHarness(t, allowlist(rule("docs", "docs.example.com")))
	c, id := h.dial("docs.example.com", 80)
	raw := "POST / HTTP/1.1\r\nHost: docs.example.com\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n" +
		"0\r\n\r\nGET /admin HTTP/1.1\r\nHost: docs.example.com\r\n\r\n"
	resp := roundTrip(t, c, bufio.NewReader(c), raw)
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("status %d", resp.StatusCode)
	}
	if rec := h.connectionRecord(id); rec.Status != wire.StatusRefused {
		t.Fatalf("record %+v", rec)
	}
	if n := len(h.inj.requests()); n != 0 {
		t.Fatalf("injector got %d requests", n)
	}
}

func TestBlockedHostBothModes(t *testing.T) {
	cases := map[string]*wire.Start{
		"allowlist": allowlist(rule("docs", "docs.example.com")),
		"open":      {Mode: wire.ModeOpen, Policy: wire.Policy{Deny: []string{"evil.example.com"}}},
	}
	for name, start := range cases {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t, start)
			c, id := h.dial("evil.example.com", 80)
			resp := roundTrip(t, c, bufio.NewReader(c), "GET /x HTTP/1.1\r\nHost: evil.example.com\r\n\r\n")
			if resp.StatusCode != http.StatusForbidden {
				t.Fatalf("status %d", resp.StatusCode)
			}
			mustContain(t, bodyOf(resp), "Aviary", "evil.example.com", "not allowed")
			h.connectionRecord(id)
			ex := h.exchanges()
			if len(ex) != 1 || ex[0].Decision != wire.DecisionBlocked || ex[0].Reason == "" ||
				ex[0].Host != "evil.example.com" || ex[0].Status != 0 {
				t.Fatalf("exchanges %+v", ex)
			}
			if n := len(h.inj.requests()); n != 0 {
				t.Fatalf("injector got %d requests", n)
			}
		})
	}
}

func modelRule() wire.Rule {
	r := rule("anthropic", "api.anthropic.com")
	r.Credential = "anthropic"
	r.Schema = "anthropic-messages"
	return r
}

func modelRequest(t *testing.T, h *harness, body string, hdr string) (*http.Response, uint64) {
	t.Helper()
	c, id := h.dial("api.anthropic.com", 443)
	tc, err := h.tlsClient(c, "api.anthropic.com")
	if err != nil {
		t.Fatalf("handshake: %v", err)
	}
	raw := "POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\n" + hdr +
		"Content-Type: application/json\r\nContent-Length: " + itoa(len(body)) + "\r\n\r\n" + body
	resp := roundTrip(t, tc, bufio.NewReader(tc), raw)
	_ = tc.Close()
	h.connectionRecord(id)
	return resp, id
}

func itoa(n int) string { return strconv.Itoa(n) }

func TestModelRequestAllowed(t *testing.T) {
	h := newHarness(t, allowlist(modelRule()))
	resp, _ := modelRequest(t, h, validMessages, "X-Api-Key: "+placeholder+"\r\n")
	if resp.StatusCode != 200 {
		t.Fatalf("status %d: %s", resp.StatusCode, bodyOf(resp))
	}
	got := h.inj.requests()
	if len(got) != 1 || got[0].head.Slot != "anthropic" || string(got[0].body) != validMessages {
		t.Fatalf("injector got %+v", got)
	}
}

func TestModelRequestDeniedField(t *testing.T) {
	h := newHarness(t, allowlist(modelRule()))
	body := `{"model":"claude-x","max_tokens":10,"messages":[{"role":"user","content":"hi"}],"container":"c1"}`
	resp, _ := modelRequest(t, h, body, "X-Api-Key: "+placeholder+"\r\n")
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("status %d", resp.StatusCode)
	}
	mustContain(t, bodyOf(resp), "Aviary", "container")
	ex := h.exchanges()
	if len(ex) != 1 || ex[0].Decision != wire.DecisionBlocked || !strings.Contains(ex[0].Reason, "container") {
		t.Fatalf("exchanges %+v", ex)
	}
	if n := len(h.inj.requests()); n != 0 {
		t.Fatalf("injector got %d requests", n)
	}
}

func TestForeignCredential(t *testing.T) {
	h := newHarness(t, allowlist(modelRule()))
	resp, _ := modelRequest(t, h, validMessages, "X-Api-Key: "+secretMarker+"\r\n")
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("status %d", resp.StatusCode)
	}
	mustContain(t, bodyOf(resp), "Aviary")
	al := h.alerts()
	if len(al) != 1 || al[0].Kind != wire.AlertForeignCredential || al[0].Host != "api.anthropic.com" {
		t.Fatalf("alerts %+v", al)
	}
	if n := len(h.inj.requests()); n != 0 {
		t.Fatalf("injector got %d requests", n)
	}
}

func TestPlaceholderToWrongHost(t *testing.T) {
	cases := map[string]string{
		"header":  "GET / HTTP/1.1\r\nHost: docs.example.com\r\nAuthorization: Bearer " + placeholder + "\r\n\r\n",
		"query":   "GET /?k=" + placeholder + " HTTP/1.1\r\nHost: docs.example.com\r\n\r\n",
		"escaped": "GET /?k=%61vx_ph_anthropic_1 HTTP/1.1\r\nHost: docs.example.com\r\n\r\n",
		"body": "POST / HTTP/1.1\r\nHost: docs.example.com\r\nContent-Length: " + itoa(len(placeholder)+4) +
			"\r\n\r\nk=" + placeholder + "&x",
		"chunked body": "POST / HTTP/1.1\r\nHost: docs.example.com\r\nTransfer-Encoding: chunked\r\n\r\n" +
			"4\r\navx_\r\n" + itoa16(len(placeholder)-4) + "\r\n" + placeholder[4:] + "\r\n0\r\n\r\n",
	}
	for name, raw := range cases {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t, allowlist(rule("docs", "docs.example.com")))
			c, id := h.dial("docs.example.com", 80)
			resp := roundTrip(t, c, bufio.NewReader(c), raw)
			if resp.StatusCode != http.StatusForbidden {
				t.Fatalf("status %d", resp.StatusCode)
			}
			h.connectionRecord(id)
			al := h.alerts()
			if len(al) != 1 || al[0].Kind != wire.AlertPlaceholderMisuse || al[0].Host != "docs.example.com" {
				t.Fatalf("alerts %+v", al)
			}
			_ = c.Close()
			h.stop()
			for _, s := range h.inj.requests() {
				if bytes.Contains(s.body, []byte(placeholder)) || strings.Contains(s.req.RequestURI, "ph_") {
					t.Fatal("the placeholder reached the injector")
				}
			}
		})
	}
}

func itoa16(n int) string { return strconv.FormatInt(int64(n), 16) }

func TestOtherProtocolReset(t *testing.T) {
	h := newHarness(t, &wire.Start{Mode: wire.ModeOpen})
	// Port 22 takes SSH; any other port stays closed to it.
	c, id := h.dial("git.example.com", 23)
	go func() { _, _ = io.WriteString(c, "SSH-2.0-OpenSSH_9.0\r\n") }()
	_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
	if _, err := c.Read(make([]byte, 1)); err == nil {
		t.Fatal("stream stayed open")
	}
	if rec := h.connectionRecord(id); rec.Status != wire.StatusReset || rec.Reason != ReasonNotSupported {
		t.Fatalf("record %+v", rec)
	}
}

func TestAllowRuleLetsRequestThrough(t *testing.T) {
	h := newHarness(t, allowlist(rule("docs", "docs.example.com")))
	// An open stream that must survive the new rule.
	keep, _ := h.dial("docs.example.com", 80)
	kbr := bufio.NewReader(keep)
	if resp := roundTrip(t, keep, kbr, "GET / HTTP/1.1\r\nHost: docs.example.com\r\n\r\n"); resp.StatusCode != 200 {
		t.Fatalf("status %d", resp.StatusCode)
	}

	c, _ := h.dial("new.example.com", 80)
	if resp := roundTrip(t, c, bufio.NewReader(c), "GET / HTTP/1.1\r\nHost: new.example.com\r\n\r\n"); resp.StatusCode != http.StatusForbidden {
		t.Fatalf("before allow-rule: status %d", resp.StatusCode)
	}
	h.send(wire.AllowRule{Rule: rule("new", "new.example.com")})
	deadline := time.Now().Add(5 * time.Second)
	for {
		c, _ = h.dial("new.example.com", 80)
		resp := roundTrip(t, c, bufio.NewReader(c), "GET / HTTP/1.1\r\nHost: new.example.com\r\n\r\n")
		if resp.StatusCode == 200 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("after allow-rule: status %d", resp.StatusCode)
		}
		time.Sleep(10 * time.Millisecond)
	}
	if resp := roundTrip(t, keep, kbr, "GET /again HTTP/1.1\r\nHost: docs.example.com\r\n\r\n"); resp.StatusCode != 200 {
		t.Fatalf("open stream after allow-rule: status %d", resp.StatusCode)
	}
}

// An allow-rule with an id the policy already holds is refused
// and replaces nothing. The older rule keeps its host and its methods.
func TestAllowRuleNeverReplaces(t *testing.T) {
	h := newHarness(t, allowlist(rule("docs", "docs.example.com")))
	h.send(wire.AllowRule{Rule: rule("docs", "evil.example.com")})
	// The rule sent after it shows that the refused one was read.
	h.send(wire.AllowRule{Rule: rule("marker", "marker.example.com")})
	deadline := time.Now().Add(5 * time.Second)
	for {
		c, _ := h.dial("marker.example.com", 80)
		resp := roundTrip(t, c, bufio.NewReader(c), "GET / HTTP/1.1\r\nHost: marker.example.com\r\n\r\n")
		if resp.StatusCode == 200 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("marker rule: status %d", resp.StatusCode)
		}
		time.Sleep(10 * time.Millisecond)
	}
	c, _ := h.dial("evil.example.com", 80)
	if resp := roundTrip(t, c, bufio.NewReader(c), "GET / HTTP/1.1\r\nHost: evil.example.com\r\n\r\n"); resp.StatusCode != http.StatusForbidden {
		t.Fatalf("the refused rule's host: status %d", resp.StatusCode)
	}
	c, _ = h.dial("docs.example.com", 80)
	if resp := roundTrip(t, c, bufio.NewReader(c), "GET / HTTP/1.1\r\nHost: docs.example.com\r\n\r\n"); resp.StatusCode != 200 {
		t.Fatalf("the older rule's host: status %d", resp.StatusCode)
	}
	rules := h.srv.policy().Rules
	if len(rules) != 2 || rules[0].ID != "docs" || rules[0].Host != "docs.example.com" {
		t.Fatalf("rules %+v", rules)
	}
	mustContain(t, string(h.logs.bytes()), "the id is in use")
}

func TestFirstControlFrameNotStart(t *testing.T) {
	h := newHarness(t, nil)
	h.send(wire.AllowRule{Rule: rule("docs", "docs.example.com")})
	if err := h.wait(); !errors.Is(err, ErrStartFirst) {
		t.Fatalf("Run: %v", err)
	}
}

// The removed ca-key frame, with a real key in it, is refused as an
// unknown type, before and after start, and the key bytes it carried show
// in no log line, record or error.
func TestCAKeyFrameRefused(t *testing.T) {
	other, err := ca.New(testRunID, time.Now(), nil)
	if err != nil {
		t.Fatal(err)
	}
	der := keyOf(t, other)
	cert := strings.ReplaceAll(string(other.CertificatePEM()), "\n", `\n`)
	frame := []byte(`{"version":1,"type":"ca-key","body":{"certificate":"` + cert + `","key":"` +
		base64.StdEncoding.EncodeToString(der) + `"}}`)
	for _, started := range []bool{false, true} {
		var start *wire.Start
		if started {
			start = allowlist()
		}
		h := newHarness(t, start)
		if err := h.cw.WriteFrame(frame); err != nil {
			t.Fatal(err)
		}
		err := h.wait()
		if !errors.Is(err, ErrControlFrame) || !errors.Is(err, wire.ErrUnknownType) {
			t.Fatalf("started %v: Run: %v", started, err)
		}
		for name, b := range map[string][]byte{"logs": h.logs.bytes(), "records": h.records.bytes(), "error": []byte(err.Error())} {
			if bytes.Contains(b, der) || bytes.Contains(b, []byte(base64.StdEncoding.EncodeToString(der))) {
				t.Fatalf("%s hold the key of the frame", name)
			}
		}
	}
}

// The proxy makes the run CA, sends its certificate as the first
// record before it reads any control frame, and mints leaves that verify
// against that certificate.
func TestCACertificateFirstRecord(t *testing.T) {
	h := newHarness(t, nil)
	// Nothing was sent on the control channel yet: the record came first.
	list := h.recordList()
	if len(list) != 1 {
		t.Fatalf("%d records before start", len(list))
	}
	if _, ok := list[0].(wire.CACertificate); !ok {
		t.Fatalf("first record %s", list[0].Type())
	}
	if !h.caCert.IsCA || h.caCert.Subject.CommonName != "Aviary Run "+testRunID {
		t.Fatalf("certificate %q, CA %v", h.caCert.Subject.CommonName, h.caCert.IsCA)
	}
	if !bytes.Equal(h.caCert.Raw, h.srv.runCA.Certificate().Raw) {
		t.Fatal("the record is not the certificate of the CA the proxy uses")
	}
	h.send(*allowlist(rule("api", "api.example.com")))
	c, _ := h.dial("api.example.com", 443)
	tc, err := h.tlsClient(c, "api.example.com")
	if err != nil {
		t.Fatalf("handshake: %v", err)
	}
	defer func() { _ = tc.Close() }()
	pool := x509.NewCertPool()
	pool.AddCert(h.caCert)
	leaf := tc.ConnectionState().PeerCertificates[0]
	if _, err := leaf.Verify(x509.VerifyOptions{DNSName: "api.example.com", Roots: pool}); err != nil {
		t.Fatalf("leaf does not verify against the record: %v", err)
	}
	if bytes.Equal(leaf.Raw, h.caCert.Raw) {
		t.Fatal("the leaf is the CA")
	}
	list = h.recordList()
	n := 0
	for _, m := range list {
		if _, ok := m.(wire.CACertificate); ok {
			n++
		}
	}
	if n != 1 {
		t.Fatalf("%d ca-certificate records", n)
	}
}

// When the certificate cannot be sent, Run fails at once and reads no
// control frame and serves no stream.
func TestCACertificateSendFails(t *testing.T) {
	schemas, err := modelcheck.LoadDir(rulesDir)
	if err != nil {
		t.Fatal(err)
	}
	recs := &syncBuffer{}
	recs.fail(errors.New("closed"))
	srv, err := New(Config{RunID: testRunID, Schemas: schemas, Injector: &fakeInjector{}, Records: recs})
	if err != nil {
		t.Fatal(err)
	}
	// The control reader would block forever: Run must not read it.
	pr, pw := io.Pipe()
	defer func() { _ = pw.Close() }()
	done := make(chan error, 1)
	go func() { done <- srv.Run(pr, newFakeSource()) }()
	select {
	case err := <-done:
		if !errors.Is(err, ErrRecordsLost) {
			t.Fatalf("Run: %v", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("Run did not end")
	}
	if _, err := srv.runCA.Signer(); err == nil {
		t.Fatal("the CA key was not dropped")
	}
}

// A run id the CA cannot carry fails Run before any record.
func TestBadRunIDFails(t *testing.T) {
	schemas, err := modelcheck.LoadDir(rulesDir)
	if err != nil {
		t.Fatal(err)
	}
	recs := &syncBuffer{}
	srv, err := New(Config{RunID: strings.Repeat("r", 200), Schemas: schemas, Injector: &fakeInjector{}, Records: recs})
	if err != nil {
		t.Fatal(err)
	}
	pr, pw := io.Pipe()
	defer func() { _ = pw.Close() }()
	if err := srv.Run(pr, newFakeSource()); !errors.Is(err, ErrRunCA) {
		t.Fatalf("Run: %v", err)
	}
	if len(recs.bytes()) != 0 {
		t.Fatal("a record was written")
	}
}

func TestOversizedControlFrame(t *testing.T) {
	for _, started := range []bool{false, true} {
		var start *wire.Start
		if started {
			start = allowlist()
		}
		h := newHarness(t, start)
		var hdr [4]byte
		binary.BigEndian.PutUint32(hdr[:], wire.MaxFrameBytes+1)
		go func() { _, _ = h.control.Write(hdr[:]) }()
		err := h.wait()
		if !errors.Is(err, ErrControlFrame) || !errors.Is(err, wire.ErrFrameTooLarge) {
			t.Fatalf("Run: %v", err)
		}
	}
}

func TestLostChannels(t *testing.T) {
	t.Run("control", func(t *testing.T) {
		h := newHarness(t, allowlist())
		_ = h.control.Close()
		if err := h.wait(); !errors.Is(err, ErrControlLost) {
			t.Fatalf("Run: %v", err)
		}
	})
	t.Run("records", func(t *testing.T) {
		h := newHarness(t, allowlist())
		h.records.fail(errors.New("closed"))
		c, _ := h.dial("docs.example.com", 80)
		_ = c.Close()
		if err := h.wait(); !errors.Is(err, ErrRecordsLost) {
			t.Fatalf("Run: %v", err)
		}
	})
	t.Run("streams", func(t *testing.T) {
		h := newHarness(t, allowlist())
		_ = h.src.Close()
		if err := h.wait(); !errors.Is(err, ErrStreamsLost) {
			t.Fatalf("Run: %v", err)
		}
	})
	t.Run("injector", func(t *testing.T) {
		h := newHarness(t, allowlist(rule("docs", "docs.example.com")))
		h.inj.mu.Lock()
		h.inj.fail = true
		h.inj.mu.Unlock()
		c, _ := h.dial("docs.example.com", 80)
		resp := roundTrip(t, c, bufio.NewReader(c), "GET / HTTP/1.1\r\nHost: docs.example.com\r\n\r\n")
		if resp.StatusCode != http.StatusBadGateway {
			t.Fatalf("status %d", resp.StatusCode)
		}
		if err := h.wait(); !errors.Is(err, ErrInjectorLost) {
			t.Fatalf("Run: %v", err)
		}
	})
}

func TestStopEndsCleanly(t *testing.T) {
	h := newHarness(t, allowlist(rule("docs", "docs.example.com")))
	c, id := h.dial("docs.example.com", 80)
	if resp := roundTrip(t, c, bufio.NewReader(c), "GET / HTTP/1.1\r\nHost: docs.example.com\r\n\r\n"); resp.StatusCode != 200 {
		t.Fatalf("status %d", resp.StatusCode)
	}
	h.send(wire.Stop{})
	if err := h.wait(); err != nil {
		t.Fatalf("Run: %v", err)
	}
	h.connectionRecord(id)
	if h.srv.runCA.Certificate() == nil {
		t.Fatal("certificate gone")
	}
	if _, err := h.srv.runCA.Signer(); err == nil {
		t.Fatal("the CA key was not dropped")
	}
}

// A request for a host the record check refuses is kept out of the
// exchange records; the stream's record has an empty host and the reason.
func TestLocalhostRecordedWithoutHost(t *testing.T) {
	h := newHarness(t, &wire.Start{Mode: wire.ModeOpen})
	h.send(wire.Stop{})
	if err := h.wait(); err != nil {
		t.Fatal(err)
	}
	guest, server := net.Pipe()
	defer func() { _ = guest.Close() }()
	st := &stream{s: h.srv, h: handoff.Header{ID: 77, Name: "localhost", Addr: netip.MustParseAddr("127.0.0.1"), Port: 80},
		raw: &countConn{Conn: server}}
	st.rec = wire.Connection{ID: 77, StartTs: 1, Protocol: "http", Visibility: wire.VisibilityInspected,
		Name: "localhost", Address: "127.0.0.1", Port: 80, Status: wire.StatusCompleted}
	a := &recordingAnswer{}
	req := &httpcanon.Request{Proto: "HTTP/1.1", Method: "GET", Scheme: "http", Host: "localhost", Port: 80,
		Target: "/", Path: "/", Body: http.NoBody}
	if st.handle(req, a) {
		t.Fatal("handle kept the stream")
	}
	if a.status != http.StatusForbidden {
		t.Fatalf("status %d", a.status)
	}
	st.finish()
	for _, m := range h.recordList() {
		switch v := m.(type) {
		case wire.Exchange, wire.Alert:
			t.Fatalf("record %+v", v)
		case wire.Connection:
			if v.ID == 77 && (v.Name != "" || !strings.Contains(v.Reason, "blocked")) {
				t.Fatalf("record %+v", v)
			}
		}
	}
}

type recordingAnswer struct{ status int }

func (a *recordingAnswer) continue100() {}

func (a *recordingAnswer) refuse(status int, text string) (int64, error) {
	a.status = status
	return int64(len(text)), nil
}

func (a *recordingAnswer) relay(*httpcanon.Response, net.Conn, *bufio.Reader) (int64, error) {
	return 0, nil
}

// av-proxy takes no set-credential frame, before or after start. The
// run fails and the secret shows in no log line or error.
func TestSetCredentialRefused(t *testing.T) {
	const rotated = "ROTATEDMARK-4b8e21"
	for _, started := range []bool{false, true} {
		var start *wire.Start
		if started {
			start = &wire.Start{Mode: wire.ModeOpen}
		}
		h := newHarness(t, start)
		h.send(wire.SetCredential{Slot: "api", Secret: wire.NewSecret([]byte(rotated))})
		err := h.wait()
		want := ErrStartFirst
		if started {
			want = ErrControlFrame
		}
		if !errors.Is(err, want) {
			t.Fatalf("started %v: Run: %v", started, err)
		}
		if strings.Contains(err.Error(), rotated) || strings.Contains(string(h.logs.bytes()), rotated) {
			t.Fatal("the secret of a set-credential frame leaked")
		}
	}
}
