package proxy

import (
	"bufio"
	"bytes"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/pem"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/ca"
	"github.com/iRavenIO/aviary/gateway/internal/modelcheck"
	"github.com/iRavenIO/aviary/gateway/internal/netstack/handoff"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

const (
	testRunID = "run-test-1"
	// secretMarker stands for a real credential. It must never show in a
	// log line, an error or a record.
	secretMarker = "sk-ant-MARKER-5e2d71c9a0"
	placeholder  = "avx_ph_anthropic_0123456789abcdef"
	rulesDir     = "../../../apps/Aviary/Resources/rules"
)

// syncBuffer is a buffer that the race detector accepts.
type syncBuffer struct {
	mu   sync.Mutex
	buf  bytes.Buffer
	err  error
	gate chan struct{} // when set, a write waits until it is closed
}

// block makes every later write wait; the returned function lets them go.
func (b *syncBuffer) block() (release func()) {
	g := make(chan struct{})
	b.mu.Lock()
	b.gate = g
	b.mu.Unlock()
	var once sync.Once
	return func() { once.Do(func() { close(g) }) }
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	g := b.gate
	b.mu.Unlock()
	if g != nil {
		<-g
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.err != nil {
		return 0, b.err
	}
	return b.buf.Write(p)
}

func (b *syncBuffer) bytes() []byte {
	b.mu.Lock()
	defer b.mu.Unlock()
	return append([]byte(nil), b.buf.Bytes()...)
}

func (b *syncBuffer) fail(err error) {
	b.mu.Lock()
	b.err = err
	b.mu.Unlock()
}

// fakeSource hands streams to the server from the test.
type fakeSource struct {
	ch   chan accepted
	once sync.Once
	done chan struct{}
}

type accepted struct {
	h handoff.Header
	c net.Conn
}

func newFakeSource() *fakeSource {
	return &fakeSource{ch: make(chan accepted), done: make(chan struct{})}
}

func (s *fakeSource) Accept() (handoff.Header, net.Conn, error) {
	select {
	case a := <-s.ch:
		return a.h, a.c, nil
	case <-s.done:
		return handoff.Header{}, nil, net.ErrClosed
	}
}

func (s *fakeSource) Close() error {
	s.once.Do(func() { close(s.done) })
	return nil
}

// seen is one request the fake injector got.
type seen struct {
	head InjectorHeader
	req  *http.Request
	body []byte
}

// fakeInjector parses each request with net/http and answers 200 "ok".
type fakeInjector struct {
	mu   sync.Mutex
	got  []seen
	fail bool
	// openErr, when set, is what Open returns.
	openErr error
	wg      sync.WaitGroup
	// script, when set, writes the answer instead of the fixed "ok". It gets
	// the stream to the proxy, the request and its body.
	script func(c net.Conn, req *http.Request, body []byte)
	// bypass, when set, serves a bypass stream after its header; br holds
	// what follows the header. Without it a bypass stream is closed.
	bypass func(c net.Conn, br *bufio.Reader, h InjectorHeader)
}

func (f *fakeInjector) Open() (net.Conn, error) {
	f.mu.Lock()
	fail, openErr := f.fail, f.openErr
	f.mu.Unlock()
	if fail {
		return nil, ErrInjectorChannel
	}
	if openErr != nil {
		return nil, openErr
	}
	a, b := net.Pipe()
	f.wg.Add(1)
	go func() {
		defer f.wg.Done()
		defer func() { _ = b.Close() }()
		br := bufio.NewReader(b)
		h, err := ReadInjectorHeader(br)
		if err != nil {
			return
		}
		if h.Scheme == SchemeBypass || h.Scheme == SchemeSSH {
			f.mu.Lock()
			f.got = append(f.got, seen{head: h})
			bypass := f.bypass
			f.mu.Unlock()
			if bypass != nil {
				bypass(b, br, h)
			}
			return
		}
		req, err := http.ReadRequest(br)
		if err != nil {
			return
		}
		body, err := io.ReadAll(req.Body)
		if err != nil {
			return
		}
		f.mu.Lock()
		f.got = append(f.got, seen{head: h, req: req, body: body})
		script := f.script
		f.mu.Unlock()
		if script != nil {
			script(b, req, body)
			return
		}
		_, _ = io.WriteString(b, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Type: text/plain\r\n\r\nok")
	}()
	return a, nil
}

func (f *fakeInjector) requests() []seen {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]seen(nil), f.got...)
}

// harness is one Server with its channels.
type harness struct {
	t   *testing.T
	srv *Server
	// caCert is the run CA certificate read from the first record.
	caCert *x509.Certificate
	// keyDER is the run CA key the server made, learned through onCA so
	// checkSecrets can look for it.
	keyDER   []byte
	control  *io.PipeWriter
	cw       *wire.Writer
	records  *syncBuffer
	logs     *syncBuffer
	src      *fakeSource
	inj      *fakeInjector
	done     chan error
	nextID   uint64
	runErr   error
	finished bool
}

// keyOf returns the PKCS#8 DER form of the CA key.
func keyOf(t *testing.T, c *ca.CA) []byte {
	t.Helper()
	enc, err := c.EncodeKey()
	if err != nil {
		t.Fatal(err)
	}
	der, err := base64.StdEncoding.DecodeString(string(enc))
	if err != nil {
		t.Fatal(err)
	}
	return der
}

// newHarness starts a server and waits for its first record, the run CA
// certificate. It then sends start unless start is nil.
func newHarness(t *testing.T, start *wire.Start, opts ...func(*Config)) *harness {
	t.Helper()
	schemas, err := modelcheck.LoadDir(rulesDir)
	if err != nil {
		t.Fatal(err)
	}
	pr, pw := io.Pipe()
	h := &harness{
		t: t, control: pw, cw: wire.NewWriter(pw),
		records: &syncBuffer{}, logs: &syncBuffer{}, src: newFakeSource(), inj: &fakeInjector{},
		done: make(chan error, 1), nextID: 1,
	}
	cfg := Config{
		RunID: testRunID, Schemas: schemas, Injector: h.inj, Records: h.records,
		Logger: slog.New(slog.NewJSONHandler(h.logs, &slog.HandlerOptions{Level: slog.LevelDebug})),
	}
	for _, o := range opts {
		o(&cfg)
	}
	h.srv, err = New(cfg)
	if err != nil {
		t.Fatal(err)
	}
	// onCA runs in Run before the record write; the harness reads keyDER
	// only after it has seen that record, so the two do not race.
	h.srv.onCA = func(c *ca.CA) { h.keyDER = keyOf(t, c) }
	go func() { h.done <- h.srv.Run(pr, h.src) }()
	t.Cleanup(func() {
		h.stop()
		h.checkSecrets()
	})
	h.caCert = h.firstRecord()
	if start != nil {
		h.send(*start)
	}
	return h
}

// firstRecord waits for the first record, checks that it is the run CA
// certificate and returns the certificate.
func (h *harness) firstRecord() *x509.Certificate {
	h.t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		r := wire.NewReader(bytes.NewReader(h.records.bytes()))
		m, err := wire.ReadMessage(r, wire.RecordChannel)
		if errors.Is(err, io.EOF) || errors.Is(err, wire.ErrTruncated) {
			time.Sleep(2 * time.Millisecond)
			continue
		}
		if err != nil {
			h.t.Fatalf("first record: %v", err)
		}
		cc, ok := m.(wire.CACertificate)
		if !ok {
			h.t.Fatalf("first record is %s, not ca-certificate", m.Type())
		}
		block, _ := pem.Decode([]byte(cc.Certificate))
		cert, err := x509.ParseCertificate(block.Bytes)
		if err != nil {
			h.t.Fatal(err)
		}
		return cert
	}
	h.t.Fatal("no first record")
	return nil
}

func (h *harness) send(m wire.Message) {
	h.t.Helper()
	if err := wire.WriteMessage(h.cw, m); err != nil {
		h.t.Fatalf("control write: %v", err)
	}
}

// wait returns Run's result.
func (h *harness) wait() error {
	h.t.Helper()
	if h.finished {
		return h.runErr
	}
	select {
	case err := <-h.done:
		h.runErr, h.finished = err, true
		h.inj.wg.Wait()
		return err
	case <-time.After(10 * time.Second):
		h.t.Fatal("Run did not end")
		return nil
	}
}

func (h *harness) stop() {
	if !h.finished {
		go func() { _ = wire.WriteMessage(h.cw, wire.Stop{}) }()
		_ = h.wait()
	}
	_ = h.control.Close()
}

// checkSecrets asserts that the CA key and the secret marker are absent
// from every log line, record and Run error.
func (h *harness) checkSecrets() {
	h.t.Helper()
	if len(h.keyDER) == 0 {
		h.t.Fatal("the harness never learned the CA key")
	}
	pemKey := base64.StdEncoding.EncodeToString(h.keyDER)
	var errText string
	if h.runErr != nil {
		errText = h.runErr.Error()
	}
	for name, b := range map[string][]byte{"logs": h.logs.bytes(), "records": h.records.bytes(), "error": []byte(errText)} {
		for _, bad := range [][]byte{[]byte(secretMarker), []byte(pemKey), []byte(pemKey[:24]), h.keyDER, []byte("PRIVATE KEY")} {
			if bytes.Contains(b, bad) {
				h.t.Errorf("%s hold a secret", name)
			}
		}
		if bytes.Contains(b, []byte("\u2014")) {
			h.t.Errorf("%s hold an em dash", name)
		}
	}
}

// records decodes every record written so far.
func (h *harness) recordList() []wire.Message {
	h.t.Helper()
	r := wire.NewReader(bytes.NewReader(h.records.bytes()))
	var out []wire.Message
	for {
		m, err := wire.ReadMessage(r, wire.RecordChannel)
		if errors.Is(err, io.EOF) {
			return out
		}
		if err != nil {
			h.t.Fatalf("record: %v", err)
		}
		out = append(out, m)
	}
}

func (h *harness) connections() []wire.Connection {
	var out []wire.Connection
	for _, m := range h.recordList() {
		if c, ok := m.(wire.Connection); ok {
			out = append(out, c)
		}
	}
	return out
}

func (h *harness) exchanges() []wire.Exchange {
	var out []wire.Exchange
	for _, m := range h.recordList() {
		if c, ok := m.(wire.Exchange); ok {
			out = append(out, c)
		}
	}
	return out
}

func (h *harness) alerts() []wire.Alert {
	var out []wire.Alert
	for _, m := range h.recordList() {
		if c, ok := m.(wire.Alert); ok {
			out = append(out, c)
		}
	}
	return out
}

// connectionRecord waits for the record of stream id.
func (h *harness) connectionRecord(id uint64) wire.Connection {
	h.t.Helper()
	deadline := time.Now().Add(2 * time.Minute)
	for time.Now().Before(deadline) {
		for _, c := range h.connections() {
			if c.ID == id {
				return c
			}
		}
		time.Sleep(5 * time.Millisecond)
	}
	h.t.Fatalf("no connection record for stream %d", id)
	return wire.Connection{}
}

// dial hands a new stream to the server and returns the guest's end.
func (h *harness) dial(name string, port uint16) (net.Conn, uint64) {
	h.t.Helper()
	guest, server := net.Pipe()
	id := h.nextID
	h.nextID++
	hd := handoff.Header{ID: id, Name: name, Addr: netip.MustParseAddr("93.184.216.34"), Port: port}
	select {
	case h.src.ch <- accepted{h: hd, c: server}:
	case <-time.After(5 * time.Second):
		h.t.Fatal("server did not accept")
	}
	h.t.Cleanup(func() { _ = guest.Close() })
	return guest, id
}

// tlsClient runs a TLS handshake as the guest, trusting the run CA.
func (h *harness) tlsClient(c net.Conn, sni string, alpn ...string) (*tls.Conn, error) {
	pool := x509.NewCertPool()
	pool.AddCert(h.caCert)
	if len(alpn) == 0 {
		alpn = []string{"http/1.1"}
	}
	tc := tls.Client(c, &tls.Config{ServerName: sni, RootCAs: pool, NextProtos: alpn, MinVersion: tls.VersionTLS12})
	_ = tc.SetDeadline(time.Now().Add(10 * time.Second))
	err := tc.Handshake()
	return tc, err
}

// roundTrip writes raw and reads one response.
func roundTrip(t *testing.T, c net.Conn, br *bufio.Reader, raw string) *http.Response {
	t.Helper()
	_ = c.SetDeadline(time.Now().Add(10 * time.Second))
	errc := make(chan error, 1)
	go func() {
		_, err := io.WriteString(c, raw)
		errc <- err
	}()
	resp, err := http.ReadResponse(br, nil)
	if err != nil {
		t.Fatalf("read response: %v", err)
	}
	if resp.Body != nil {
		b, _ := io.ReadAll(resp.Body)
		resp.Body = io.NopCloser(bytes.NewReader(b))
	}
	return resp
}

func bodyOf(r *http.Response) string {
	b, _ := io.ReadAll(r.Body)
	return string(b)
}

func allowlist(rules ...wire.Rule) *wire.Start {
	return &wire.Start{Mode: wire.ModeAllowlist, Policy: wire.Policy{Rules: rules}}
}

func rule(id, host string) wire.Rule {
	return wire.Rule{ID: id, Name: id, Protocol: "http", Host: host, Methods: []string{"GET", "POST"}, MaxRequestBytes: 1 << 20}
}

func mustContain(t *testing.T, s string, parts ...string) {
	t.Helper()
	for _, p := range parts {
		if !strings.Contains(s, p) {
			t.Errorf("%q does not contain %q", s, p)
		}
	}
}
