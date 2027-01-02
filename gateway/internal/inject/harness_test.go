package inject

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"errors"
	"io"
	"log/slog"
	"math/big"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/netcheck"
	"github.com/iRavenIO/aviary/gateway/internal/proxy"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// Test values. The secret marker must never show in any output.
const (
	testRunID       = "run-1"
	secretMarker    = "SECRETMARKER-7f3a9c"
	basicMarker     = "BASICSECRET-51d2e8"
	apiHost         = "api.example.test"
	gitHost         = "git.example.test"
	apiPlaceholder  = "avx_ph_api_0123456789abcdef"
	gitPlaceholder  = "avx_ph_git_fedcba9876543210"
	apiSlot         = "api"
	gitSlot         = "git"
	ruleAPI         = "model-api"
	ruleGit         = "git-host"
	ruleOpen        = "plain"
	ruleWild        = "wild"
	wildSlotPrefix  = "Bearer "
	apiPrefix       = "Bearer "
	plainHost       = "plain.example.test"
	wildSlot        = "wild"
	wildPlaceholder = "avx_ph_wild_00112233445566"
)

// syncBuffer is a bytes.Buffer safe for concurrent use.
type syncBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuffer) Bytes() []byte {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]byte(nil), s.b.Bytes()...)
}

// pipeSource is a StreamSource fed by the test.
type pipeSource struct {
	ch     chan net.Conn
	once   sync.Once
	closed chan struct{}
}

func newPipeSource() *pipeSource {
	return &pipeSource{ch: make(chan net.Conn), closed: make(chan struct{})}
}

func (p *pipeSource) Accept() (net.Conn, error) {
	select {
	case c := <-p.ch:
		return c, nil
	case <-p.closed:
		return nil, io.EOF
	}
}

func (p *pipeSource) Close() error {
	p.once.Do(func() { close(p.closed) })
	return nil
}

// certs is a test PKI.
type certs struct {
	roots   *x509.CertPool
	good    tls.Certificate // api.example.test and git.example.test
	other   tls.Certificate // another name
	expired tls.Certificate
	unknown tls.Certificate // from a CA the roots do not hold
}

func newCA(t *testing.T, cn string) (*x509.Certificate, *ecdsa.PrivateKey) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: cn},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	c, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	return c, key
}

func leaf(t *testing.T, ca *x509.Certificate, caKey *ecdsa.PrivateKey, names []string, notAfter time.Time) tls.Certificate {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(time.Now().UnixNano()), Subject: pkix.Name{CommonName: names[0]},
		DNSNames: names, NotBefore: time.Now().Add(-2 * time.Hour), NotAfter: notAfter,
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, ca, &key.PublicKey, caKey)
	if err != nil {
		t.Fatal(err)
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}
}

func newCerts(t *testing.T) *certs {
	ca, caKey := newCA(t, "Test Root")
	other, otherKey := newCA(t, "Unknown Root")
	pool := x509.NewCertPool()
	pool.AddCert(ca)
	names := []string{apiHost, gitHost, plainHost, "a.wild.example.test"}
	return &certs{
		roots:   pool,
		good:    leaf(t, ca, caKey, names, time.Now().Add(time.Hour)),
		other:   leaf(t, ca, caKey, []string{"elsewhere.example.test"}, time.Now().Add(time.Hour)),
		expired: leaf(t, ca, caKey, names, time.Now().Add(-time.Hour)),
		unknown: leaf(t, other, otherKey, names, time.Now().Add(time.Hour)),
	}
}

// upstream is a fake server reached over in-memory pipes only.
type upstream struct {
	mu     sync.Mutex
	cert   *tls.Certificate // nil serves plain HTTP
	answer func(req *http.Request, body []byte) string
	// write, when set, writes the answer itself, so a test can stream it in
	// parts.
	write    func(w io.Writer, req *http.Request)
	received bytes.Buffer
	dials    []string
	wg       sync.WaitGroup
}

func (u *upstream) dial(_ context.Context, _ *netcheck.Guard, _, address string) (net.Conn, error) {
	client, server := net.Pipe()
	u.mu.Lock()
	u.dials = append(u.dials, address)
	cert := u.cert
	u.mu.Unlock()
	u.wg.Add(1)
	go func() {
		defer u.wg.Done()
		aw := newAsyncWriteConn(server)
		defer func() { _ = aw.Close() }()
		var c net.Conn = aw
		if cert != nil {
			tc := tls.Server(aw, &tls.Config{Certificates: []tls.Certificate{*cert}, MinVersion: tls.VersionTLS12})
			if err := tc.Handshake(); err != nil {
				return
			}
			c = tc
		}
		u.serve(c)
	}()
	return client, nil
}

// asyncWriteConn gives the server end of a net.Pipe a send buffer, as a TCP
// socket has, so a TLS peer that stops reading after an alert does not hold
// the handshake until its timeout.
type asyncWriteConn struct {
	net.Conn
	ch   chan []byte
	done chan struct{}
	once sync.Once
}

func newAsyncWriteConn(c net.Conn) *asyncWriteConn {
	a := &asyncWriteConn{Conn: c, ch: make(chan []byte, 1024), done: make(chan struct{})}
	go func() {
		defer close(a.done)
		for b := range a.ch {
			_, _ = c.Write(b)
		}
	}()
	return a
}

func (a *asyncWriteConn) Write(p []byte) (int, error) {
	a.ch <- append([]byte(nil), p...)
	return len(p), nil
}

func (a *asyncWriteConn) Close() error {
	a.once.Do(func() { close(a.ch) })
	<-a.done
	return a.Conn.Close()
}

type teeReader struct {
	r io.Reader
	u *upstream
}

func (t *teeReader) Read(p []byte) (int, error) {
	n, err := t.r.Read(p)
	t.u.mu.Lock()
	t.u.received.Write(p[:n])
	t.u.mu.Unlock()
	return n, err
}

func (u *upstream) serve(c net.Conn) {
	br := bufio.NewReader(&teeReader{r: c, u: u})
	req, err := http.ReadRequest(br)
	if err != nil {
		return
	}
	body, err := io.ReadAll(req.Body)
	if err != nil {
		return
	}
	if u.write != nil {
		u.write(c, req)
		return
	}
	answer := "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok"
	if u.answer != nil {
		answer = u.answer(req, body)
	}
	_, _ = io.WriteString(c, answer)
}

func (u *upstream) got() string {
	u.mu.Lock()
	defer u.mu.Unlock()
	return u.received.String()
}

func (u *upstream) dialCount() int {
	u.mu.Lock()
	defer u.mu.Unlock()
	return len(u.dials)
}

// env runs one Server.
type env struct {
	t       *testing.T
	srv     *Server
	src     *pipeSource
	ctrl    *io.PipeWriter
	cw      *wire.Writer
	records *syncBuffer
	logs    *syncBuffer
	runErr  chan error
	up      *upstream
	mu      sync.Mutex // guards answers and errs while requests run side by side
	answers [][]byte
	errs    []error
}

// testUpstreamAddr is the answer of the default test resolver.
const testUpstreamAddr = "198.51.100.10"

type envOptions struct {
	given      map[string][]byte
	line       func() (net.Conn, error)
	sealing    bool
	dial       DialFunc
	lookup     func(ctx context.Context, network, host string) ([]netip.Addr, error)
	localAddrs func() ([]netip.Addr, error)
	roots      *x509.CertPool
	now        func() time.Time
}

func newEnv(t *testing.T, up *upstream, o envOptions) *env {
	t.Helper()
	pr, pw := io.Pipe()
	e := &env{
		t: t, src: newPipeSource(), ctrl: pw, cw: wire.NewWriter(pw),
		records: &syncBuffer{}, logs: &syncBuffer{}, runErr: make(chan error, 1), up: up,
	}
	dial := o.dial
	if dial == nil && up != nil {
		dial = up.dial
	}
	if dial == nil {
		dial = GuardDial
	}
	roots := o.roots
	if roots == nil {
		roots = x509.NewCertPool()
	}
	lookup := o.lookup
	if lookup == nil {
		// Every dial resolves first: a test without its own resolver
		// gets one public answer, so no test reaches the real DNS.
		lookup = lookupOf(testUpstreamAddr)
	}
	local := o.localAddrs
	if local == nil {
		local = func() ([]netip.Addr, error) { return nil, nil }
	}
	srv, err := New(Config{
		RunID: testRunID, Records: e.records, Given: o.given, Line: o.line, Sealing: o.sealing,
		Logger: slog.New(slog.NewTextHandler(e.logs, &slog.HandlerOptions{Level: slog.LevelDebug})),
		Dial:   dial, Roots: roots, LookupNetIP: lookup, LocalAddrs: local, Now: o.now,
	})
	if err != nil {
		t.Fatal(err)
	}
	// No part of an answer is sent early because the machine is slow; the tests
	// of the pause set it themselves.
	srv.maskPause = time.Hour
	e.srv = srv
	go func() { e.runErr <- srv.Run(pr, e.src) }()
	return e
}

func (e *env) send(m wire.Message) {
	e.t.Helper()
	if err := wire.WriteMessage(e.cw, m); err != nil {
		e.t.Fatal(err)
	}
}

// testConfig is the injector-config of the tests.
func testConfig(allow ...string) wire.InjectorConfig {
	return wire.InjectorConfig{
		Credentials: []wire.Credential{
			{Slot: apiSlot, Kind: wire.CredentialHeader, Header: "authorization", Prefix: apiPrefix,
				Placeholder: apiPlaceholder, Secret: wire.NewSecret([]byte(secretMarker))},
			{Slot: gitSlot, Kind: wire.CredentialBasic, Placeholder: gitPlaceholder,
				Secret: wire.NewSecret([]byte(basicMarker))},
			{Slot: wildSlot, Kind: wire.CredentialHeader, Header: "x-api-key",
				Placeholder: wildPlaceholder, Secret: wire.NewSecret([]byte(secretMarker + "-w"))},
		},
		AllowPrivate: allow,
	}
}

// testStart is the start frame of the tests.
func testStart(mode string, allow ...string) wire.Start {
	return wire.Start{
		Mode:  mode,
		Names: []string{},
		Policy: wire.Policy{
			Rules: []wire.Rule{
				{ID: ruleAPI, Protocol: "http", Host: apiHost, Methods: []string{"GET", "POST"},
					Paths: []string{"/v1/**"}, Credential: apiSlot, MaxRequestBytes: 1 << 20},
				{ID: ruleGit, Protocol: "http", Host: gitHost, Methods: []string{"GET", "POST"},
					Credential: gitSlot, MaxRequestBytes: 1 << 20},
				{ID: ruleOpen, Protocol: "http", Host: plainHost, Methods: []string{"GET", "POST"},
					MaxRequestBytes: 1 << 20},
				{ID: ruleWild, Protocol: "http", Host: "*.wild.example.test", Methods: []string{"GET"},
					Credential: wildSlot, MaxRequestBytes: 1 << 20},
			},
			Deny:         []string{},
			AllowPrivate: allow,
		},
	}
}

// start sends the usual two frames and waits until the state is set.
func (e *env) start(mode string, allow ...string) {
	e.t.Helper()
	e.send(testConfig(allow...))
	e.begin(mode, allow...)
}

// begin is start without the configuration, for a test that sends its own.
func (e *env) begin(mode string, allow ...string) {
	e.t.Helper()
	e.send(testStart(mode, allow...))
	deadline := time.Now().Add(5 * time.Second)
	for e.srv.st.Load() == nil {
		if time.Now().After(deadline) {
			e.t.Fatal("injector did not start")
		}
		time.Sleep(time.Millisecond)
	}
}

// do sends one stream with head (an injector header) and raw (the request
// bytes) and returns everything the injector wrote back.
func (e *env) do(head proxy.InjectorHeader, raw string) string {
	e.t.Helper()
	b, err := head.Marshal()
	if err != nil {
		e.t.Fatal(err)
	}
	return e.doRaw(append(b, raw...))
}

func (e *env) doRaw(b []byte) string {
	e.t.Helper()
	return e.doRawFor(b, 10*time.Second)
}

// doNoDeadline is do without a read deadline, for an answer whose size makes
// its time depend on the load (a 64 MiB answer under -race). A hang ends at
// the test binary's own timeout, not at a wall-clock guess.
func (e *env) doNoDeadline(head proxy.InjectorHeader, raw string) string {
	e.t.Helper()
	b, err := head.Marshal()
	if err != nil {
		e.t.Fatal(err)
	}
	return e.doRawFor(append(b, raw...), 0)
}

// doRawFor reads the answer until the end; a zero limit means no deadline.
func (e *env) doRawFor(b []byte, limit time.Duration) string {
	e.t.Helper()
	client, server := net.Pipe()
	e.src.ch <- server
	go func() { _, _ = client.Write(b) }()
	if limit > 0 {
		_ = client.SetReadDeadline(time.Now().Add(limit))
	}
	out, err := io.ReadAll(client)
	_ = client.Close()
	e.mu.Lock()
	defer e.mu.Unlock()
	if err != nil && !errors.Is(err, io.ErrClosedPipe) {
		e.errs = append(e.errs, err)
	}
	e.answers = append(e.answers, out)
	return string(out)
}

// stop ends Run with a stop frame and returns its error.
func (e *env) stop() error {
	e.t.Helper()
	e.send(wire.Stop{})
	return e.wait()
}

func (e *env) wait() error {
	e.t.Helper()
	select {
	case err := <-e.runErr:
		_ = e.ctrl.Close()
		if e.up != nil {
			e.up.wg.Wait()
		}
		e.checkNoSecret(err)
		return err
	case <-time.After(15 * time.Second):
		e.t.Fatal("Run did not end")
		return nil
	}
}

// records decodes every record written.
func (e *env) recordList() []wire.Message {
	e.t.Helper()
	r := wire.NewReader(bytes.NewReader(e.records.Bytes()))
	var out []wire.Message
	for {
		m, err := wire.ReadMessage(r, wire.RecordChannel)
		if errors.Is(err, io.EOF) {
			return out
		}
		if err != nil {
			e.t.Fatalf("record refused: %v", err)
		}
		out = append(out, m)
	}
}

func (e *env) alerts() []wire.Alert {
	var out []wire.Alert
	for _, m := range e.recordList() {
		if a, ok := m.(wire.Alert); ok {
			out = append(out, a)
		}
	}
	return out
}

func (e *env) connections() []wire.Connection {
	var out []wire.Connection
	for _, m := range e.recordList() {
		if c, ok := m.(wire.Connection); ok {
			out = append(out, c)
		}
	}
	return out
}

// checkNoSecret asserts that no secret is in a log line, a record, an
// error, or any byte written back to av-proxy.
func (e *env) checkNoSecret(runErr error) {
	e.t.Helper()
	e.mu.Lock()
	defer e.mu.Unlock()
	for _, sec := range []string{secretMarker, basicMarker} {
		if bytes.Contains(e.logs.Bytes(), []byte(sec)) {
			e.t.Errorf("a secret is in the log")
		}
		if bytes.Contains(e.records.Bytes(), []byte(sec)) {
			e.t.Errorf("a secret is in a record")
		}
		if runErr != nil && strings.Contains(runErr.Error(), sec) {
			e.t.Errorf("a secret is in the error of Run")
		}
		for _, err := range e.errs {
			if strings.Contains(err.Error(), sec) {
				e.t.Errorf("a secret is in an error")
			}
		}
		for _, a := range e.answers {
			if bytes.Contains(a, []byte(sec)) {
				e.t.Errorf("a secret is in an answer to av-proxy")
			}
		}
	}
}

func header(scheme, host string, port int, rule, slot string) proxy.InjectorHeader {
	return proxy.InjectorHeader{RunID: testRunID, Scheme: scheme, Host: host, Port: port, RuleID: rule, Slot: slot}
}

func status(t *testing.T, answer string) int {
	t.Helper()
	resp, err := http.ReadResponse(bufio.NewReader(strings.NewReader(answer)), nil)
	if err != nil {
		t.Fatalf("answer is not HTTP: %q", answer)
	}
	_ = resp.Body.Close()
	return resp.StatusCode
}
