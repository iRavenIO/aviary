package inject

import (
	"bufio"
	"bytes"
	"compress/gzip"
	"crypto/sha1" //nolint:gosec // the WebSocket accept value of RFC 6455.
	"encoding/base64"
	"io"
	"net/http"
	"strconv"
	"strings"
	"testing"
	"testing/iotest"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// oddSecret has the bytes that percent and JSON escapes change.
const oddSecret = `SECRETMARKER/7f+3a<9c"&x\y`

func maskOf(secret string, sw *swap) *mask {
	s := &Server{slots: map[string]*slot{"a": {name: "a", secret: []byte(secret), placeholder: apiPlaceholder}}}
	return s.maskFor(sw)
}

// splitReader returns b in two reads, split at k.
type splitReader struct {
	parts [][]byte
}

func (s *splitReader) Read(p []byte) (int, error) {
	for len(s.parts) > 0 && len(s.parts[0]) == 0 {
		s.parts = s.parts[1:]
	}
	if len(s.parts) == 0 {
		return 0, io.EOF
	}
	n := copy(p, s.parts[0])
	s.parts[0] = s.parts[0][n:]
	return n, nil
}

func readMasked(t *testing.T, r io.Reader, m *mask) []byte {
	t.Helper()
	out, err := io.ReadAll(newMaskReader(r, m))
	if err != nil {
		t.Fatal(err)
	}
	return out
}

// unmaskedRun is the longest run of bytes of out, inside the window
// [from, from+n), that is not '*'.
func unmaskedRun(out []byte, from, n int) int {
	best, run := 0, 0
	for _, c := range out[from : from+n] {
		if c == '*' {
			run = 0
			continue
		}
		run++
		best = max(best, run)
	}
	return best
}

// TestMaskSplitAtEveryOffset: a secret split across two reads, at every
// offset, at the end of the body and in the middle, is masked whole.
func TestMaskSplitAtEveryOffset(t *testing.T) {
	m := maskOf(secretMarker, nil)
	for _, tail := range []string{" after", ""} {
		body := []byte("before " + secretMarker + tail)
		for k := 0; k <= len(body); k++ {
			r := &splitReader{parts: [][]byte{append([]byte(nil), body[:k]...), append([]byte(nil), body[k:]...)}}
			out := readMasked(t, r, m)
			want := "before " + strings.Repeat("*", len(secretMarker)) + tail
			if string(out) != want {
				t.Fatalf("split at %d, tail %q: %q", k, tail, out)
			}
		}
	}
	// One byte per read.
	out := readMasked(t, iotest.OneByteReader(strings.NewReader("x"+secretMarker)), m)
	if bytes.Contains(out, []byte(secretMarker)) || len(out) != len(secretMarker)+1 {
		t.Fatalf("one byte reads: %q", out)
	}
}

// TestMaskCutOffSecret: an answer that quotes the secret cut off (all but
// its last byte), at the end of the body or before other text, is masked.
func TestMaskCutOffSecret(t *testing.T) {
	m := maskOf(secretMarker, nil)
	cut := secretMarker[:len(secretMarker)-1]
	for _, body := range []string{"k=" + cut, "k=" + cut + "...", "k=" + secretMarker[:minPartial]} {
		for k := 0; k <= len(body); k++ {
			r := &splitReader{parts: [][]byte{[]byte(body[:k]), []byte(body[k:])}}
			out := readMasked(t, r, m)
			if run := unmaskedRun(out, 2, len(body)-2-strings.Count(body, ".")); run != 0 {
				t.Fatalf("cut-off secret in %q split at %d: %q", body, k, out)
			}
		}
	}
	// A start shorter than minPartial in the middle passes: it does not
	// rebuild the secret, and masking it would damage ordinary text.
	short := "a " + secretMarker[:minPartial-1] + " b"
	if out := readMasked(t, strings.NewReader(short), m); string(out) != short {
		t.Fatalf("short start changed: %q", out)
	}
}

// TestMaskEncodedForms: the secret percent-encoded and JSON-escaped, in a
// body split at every offset and in a header, is masked.
func TestMaskEncodedForms(t *testing.T) {
	m := maskOf(oddSecret, nil)
	// Written out by hand, so the test does not depend on the encoder list
	// it checks.
	fixed := []string{
		`SECRETMARKER%2F7f%2B3a%3C9c%22%26x%5Cy`,
		`SECRETMARKER%2f7f%2b3a%3c9c%22%26x%5cy`,
		`SECRETMARKER%2F7f+3a%3C9c%22&x%5Cy`,
		`SECRETMARKER/7f+3a<9c\"&x\\y`,
		`SECRETMARKER/7f+3a<9c\"&x\\y`,
		`SECRETMARKER/7f+3a<9c\"&x\\y`,
		`SECRETMARKER\/7f+3a<9c\"&x\\y`,
	}
	for _, form := range fixed {
		out := readMasked(t, strings.NewReader("<"+form+">"), m)
		if string(out) != "<"+strings.Repeat("*", len(form))+">" {
			t.Fatalf("form %q: %q", form, out)
		}
	}
	for i, enc := range encoders {
		form := enc(oddSecret)
		body := "{\"echo\":\"" + form + "\"}"
		for k := 0; k <= len(body); k++ {
			r := &splitReader{parts: [][]byte{[]byte(body[:k]), []byte(body[k:])}}
			out := readMasked(t, r, m)
			if bytes.Contains(out, []byte("SECRETMA")) || bytes.Contains(out, []byte(form)) || len(out) != len(body) {
				t.Fatalf("form %d split at %d: %q", i, k, out)
			}
		}
		if got := m.text("x " + form); got != "x "+enc(apiPlaceholder) {
			t.Fatalf("form %d in a header: %q", i, got)
		}
	}
	// Each form, cut off by one byte, in a header.
	for i, enc := range encoders {
		form := enc(oddSecret)
		if got := m.text(form[:len(form)-1]); strings.Contains(got, "SECRETMA") {
			t.Fatalf("cut-off form %d in a header: %q", i, got)
		}
	}
}

// TestMaskBasicBase64: the encoded user:secret pair of a basic swap is
// masked in each base64 form.
func TestMaskBasicBase64(t *testing.T) {
	plain := "kim:" + oddSecret
	sw := &swap{basicPlain: [2]string{plain, "kim:" + gitPlaceholder}}
	m := maskOf(basicMarker, sw)
	for i, enc := range base64Encoders {
		form := enc(plain)
		body := "auth=" + form + ";"
		for k := 0; k <= len(body); k++ {
			r := &splitReader{parts: [][]byte{[]byte(body[:k]), []byte(body[k:])}}
			out := readMasked(t, r, m)
			if bytes.Contains(out, []byte(form)) || unmaskedRun(out, 5, len(form)) >= minPartial {
				t.Fatalf("base64 form %d split at %d: %q", i, k, out)
			}
		}
		// Forms that are equal for the secret are kept once, so the
		// placeholder may come back padded where the secret's form had no
		// padding; its start is the same.
		if got := m.text("Basic " + form); strings.Contains(got, form) ||
			!strings.HasPrefix(got, "Basic "+enc("kim:"+gitPlaceholder)[:12]) {
			t.Fatalf("base64 form %d in a header: %q", i, got)
		}
	}
}

// TestFrameMaskSplitAtEveryOffset: a secret split across two WebSocket
// frames, at every offset, leaves at most a start shorter than minPartial;
// the secret itself never passes.
func TestFrameMaskSplitAtEveryOffset(t *testing.T) {
	m := maskOf(secretMarker, nil)
	msg := []byte("say " + secretMarker + " end")
	for k := 0; k <= len(msg); k++ {
		fm := &frameMasker{m: m}
		a, b := append([]byte(nil), msg[:k]...), append([]byte(nil), msg[k:]...)
		fm.frame(a)
		fm.frame(b)
		out := append(a, b...)
		if bytes.Contains(out, []byte(secretMarker)) || unmaskedRun(out, 4, len(secretMarker)) >= minPartial {
			t.Fatalf("frames split at %d: %q", k, out)
		}
		// Only the start of the secret may pass, never a later part.
		if s := strings.Trim(string(out[4:4+len(secretMarker)]), "*"); s != "" && !strings.HasPrefix(secretMarker, s) {
			t.Fatalf("frames split at %d pass a later part: %q", k, out)
		}
	}
}

// oddEnv runs an injector whose api secret is oddSecret.
func oddEnv(t *testing.T, up *upstream, start wire.Start) *env {
	t.Helper()
	c := newCerts(t)
	up.cert = &c.good
	e := newEnv(t, up, envOptions{roots: c.roots})
	cfg := testConfig()
	cfg.Credentials[0].Secret = wire.NewSecret([]byte(oddSecret))
	e.send(cfg)
	e.send(start)
	deadline := time.Now().Add(5 * time.Second)
	for e.srv.st.Load() == nil {
		if time.Now().After(deadline) {
			t.Fatal("injector did not start")
		}
		time.Sleep(time.Millisecond)
	}
	return e
}

// noOddSecret asserts the odd secret, in any form, is in no answer, record
// or log line.
func noOddSecret(t *testing.T, e *env) {
	t.Helper()
	for _, enc := range encoders {
		form := []byte(enc(oddSecret))
		for _, a := range e.answers {
			if bytes.Contains(a, form) || bytes.Contains(a, []byte("SECRETMA")) {
				t.Errorf("a form of the secret is in an answer: %q", a)
			}
		}
		if bytes.Contains(e.records.Bytes(), form) || bytes.Contains(e.logs.Bytes(), form) {
			t.Error("a form of the secret is in a record or the log")
		}
	}
}

// TestEchoedEncodedSecret: an upstream that echoes the secret percent-encoded
// and JSON-escaped, split across chunks and at the very end of the body, gets
// it masked, and the request asked for no compression.
func TestEchoedEncodedSecret(t *testing.T) {
	var acceptEnc []string
	up := &upstream{answer: func(r *http.Request, _ []byte) string {
		acceptEnc = r.Header.Values("Accept-Encoding")
		sec := strings.TrimPrefix(r.Header.Get("Authorization"), apiPrefix)
		var chunks []string
		for _, enc := range encoders {
			f := enc(sec)
			chunks = append(chunks, "v="+f[:5], f[5:]+";")
		}
		chunks = append(chunks, sec)
		var b strings.Builder
		b.WriteString("HTTP/1.1 200 OK\r\nx-echo: " + pctEnc(sec) + "\r\ntransfer-encoding: chunked\r\n\r\n")
		for _, c := range chunks {
			b.WriteString(strconv.FormatInt(int64(len(c)), 16) + "\r\n" + c + "\r\n")
		}
		b.WriteString("0\r\n\r\n")
		return b.String()
	}}
	e := oddEnv(t, up, testStart(wire.ModeAllowlist))
	out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot),
		"GET /v1/models HTTP/1.1\r\nhost: "+apiHost+"\r\naccept-encoding: gzip, br\r\nauthorization: "+apiPrefix+apiPlaceholder+"\r\n\r\n")
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	if status(t, out) != 200 {
		t.Fatalf("answer: %q", out)
	}
	if len(acceptEnc) != 1 || acceptEnc[0] != "identity" {
		t.Fatalf("accept-encoding upstream: %q", acceptEnc)
	}
	resp, err := http.ReadResponse(bufio.NewReader(strings.NewReader(out)), nil)
	if err != nil {
		t.Fatal(err)
	}
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasSuffix(string(body), ";"+strings.Repeat("*", len(oddSecret))) {
		t.Fatalf("secret at the end not masked: %q", body)
	}
	if resp.Header.Get("X-Echo") != pctEnc(apiPlaceholder) {
		t.Fatalf("header not masked: %q", resp.Header.Get("X-Echo"))
	}
	noOddSecret(t, e)
}

func pctEnc(v string) string { return encoders[1](v) }

// TestCompressedAnswerRefused: an answer that is compressed although the
// request asked for none is not relayed: 502 from Aviary and an alert.
func TestCompressedAnswerRefused(t *testing.T) {
	for _, ce := range []string{"gzip", "identity, gzip", "br"} {
		up := &upstream{answer: func(r *http.Request, _ []byte) string {
			var z bytes.Buffer
			w := gzip.NewWriter(&z)
			_, _ = w.Write([]byte("echo " + r.Header.Get("Authorization")))
			_ = w.Close()
			return "HTTP/1.1 200 OK\r\ncontent-encoding: " + ce + "\r\ncontent-length: " + itoa(z.Len()) + "\r\n\r\n" + z.String()
		}}
		e := oddEnv(t, up, testStart(wire.ModeAllowlist))
		out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot),
			"GET /v1/models HTTP/1.1\r\nhost: "+apiHost+"\r\naccept-encoding: gzip\r\nauthorization: "+apiPrefix+apiPlaceholder+"\r\n\r\n")
		if status(t, out) != http.StatusBadGateway || !strings.Contains(out, "Aviary") || !strings.Contains(out, ReasonCompressedAnswer) {
			t.Fatalf("%s: answer %q", ce, out)
		}
		if err := e.stop(); err != nil {
			t.Fatal(err)
		}
		as := e.alerts()
		if len(as) != 1 || as[0].Detail != detailCompressed || as[0].Slot != apiSlot {
			t.Fatalf("%s: alerts %+v", ce, as)
		}
		noOddSecret(t, e)
	}
}

// TestIdentityAnswerPasses: content-encoding identity is not compression.
func TestIdentityAnswerPasses(t *testing.T) {
	up := &upstream{answer: func(*http.Request, []byte) string {
		return "HTTP/1.1 200 OK\r\ncontent-encoding: identity\r\ncontent-length: 2\r\n\r\nok"
	}}
	e := oddEnv(t, up, testStart(wire.ModeAllowlist))
	out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	if status(t, out) != 200 || len(e.alerts()) != 0 {
		t.Fatalf("answer %q, alerts %+v", out, e.alerts())
	}
}

// TestWebSocketSecretAcrossFrames: an upstream that echoes the secret split
// over two WebSocket frames gets it masked.
func TestWebSocketSecretAcrossFrames(t *testing.T) {
	const key = "dGhlIHNhbXBsZSBub25jZQ=="
	up := &upstream{answer: func(r *http.Request, _ []byte) string {
		sum := sha1.Sum([]byte(r.Header.Get("Sec-WebSocket-Key") + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")) //nolint:gosec // RFC 6455.
		sec := strings.TrimPrefix(r.Header.Get("Authorization"), apiPrefix)
		frame := func(op byte, p string) string { return string([]byte{op, byte(len(p))}) + p }
		return "HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-accept: " +
			base64.StdEncoding.EncodeToString(sum[:]) + "\r\n\r\n" +
			frame(0x01, "a "+sec[:3]) + frame(0x80, sec[3:]+" b")
	}}
	start := testStart(wire.ModeAllowlist)
	start.Policy.Rules[0].WebSocket = true
	e := oddEnv(t, up, start)
	out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot),
		"GET /v1/ws HTTP/1.1\r\nhost: "+apiHost+"\r\nupgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-key: "+key+
			"\r\nsec-websocket-version: 13\r\nauthorization: "+apiPrefix+apiPlaceholder+"\r\n\r\n")
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	if status(t, out) != http.StatusSwitchingProtocols {
		t.Fatalf("answer: %q", out)
	}
	if !strings.Contains(out, strings.Repeat("*", len(oddSecret)-3)+" b") {
		t.Fatalf("second frame not masked: %q", out)
	}
	noOddSecret(t, e)
}

// TestAllowRuleWithCredentialRefused: an allow-rule that names a slot, or
// that would replace a credential rule, is refused and is an alert; the slot
// keeps its host from the start frame.
func TestAllowRuleWithCredentialRefused(t *testing.T) {
	cases := []wire.Rule{
		// Names a slot, for another host.
		{ID: "late", Protocol: "http", Host: "evil.example.test", Methods: []string{"GET"},
			Credential: apiSlot, MaxRequestBytes: 1 << 20},
		// Replaces the credential rule with one that names no slot.
		{ID: ruleAPI, Protocol: "http", Host: "evil.example.test", Methods: []string{"GET"}, MaxRequestBytes: 1 << 20},
	}
	for i, r := range cases {
		e, _ := newTLSEnv(t)
		e.start(wire.ModeAllowlist)
		before := e.srv.st.Load()
		e.send(wire.AllowRule{Rule: r})
		deadline := time.Now().Add(5 * time.Second)
		for len(e.alerts()) == 0 {
			if time.Now().After(deadline) {
				t.Fatalf("case %d: no alert", i)
			}
			time.Sleep(time.Millisecond)
		}
		if e.srv.st.Load() != before {
			t.Fatalf("case %d: the rule was taken", i)
		}
		out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
		if status(t, out) != 200 {
			t.Fatalf("case %d: the slot lost its rule: %q", i, out)
		}
		if err := e.stop(); err != nil {
			t.Fatal(err)
		}
		as := e.alerts()
		if len(as) != 1 || as[0].Slot != apiSlot || as[0].Host != apiHost || as[0].Detail != detailAllowRule {
			t.Fatalf("case %d: alerts %+v", i, as)
		}
		if strings.Contains(e.up.got(), "evil.example.test") || e.up.dialCount() != 1 {
			t.Fatalf("case %d: dials %d", i, e.up.dialCount())
		}
	}
	// An allow-rule without a credential is still taken.
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	before := e.srv.st.Load()
	e.send(wire.AllowRule{Rule: wire.Rule{ID: "late", Protocol: "http", Host: "new.example.test",
		Methods: []string{"GET"}, MaxRequestBytes: 1 << 20}})
	deadline := time.Now().Add(5 * time.Second)
	for e.srv.st.Load() == before {
		if time.Now().After(deadline) {
			t.Fatal("plain allow-rule not taken")
		}
		time.Sleep(time.Millisecond)
	}
	if e.srv.st.Load().slotHost[apiSlot] != apiHost {
		t.Fatal("slot host changed")
	}
	// A second rule with the same id is refused and replaces nothing
	// (review C-1). The rule sent after it shows that it was read.
	taken := e.srv.st.Load()
	e.send(wire.AllowRule{Rule: wire.Rule{ID: "late", Protocol: "http", Host: "other.example.test",
		Methods: []string{"GET"}, MaxRequestBytes: 1 << 20}})
	e.send(wire.AllowRule{Rule: wire.Rule{ID: "later", Protocol: "http", Host: "later.example.test",
		Methods: []string{"GET"}, MaxRequestBytes: 1 << 20}})
	deadline = time.Now().Add(5 * time.Second)
	for e.srv.st.Load() == taken {
		if time.Now().After(deadline) {
			t.Fatal("the rule after the refused one was not taken")
		}
		time.Sleep(time.Millisecond)
	}
	late := 0
	for _, r := range e.srv.st.Load().pol.Rules {
		if r.ID == "late" {
			late++
			if r.Host != "new.example.test" {
				t.Fatalf("the rule was replaced: host %q", r.Host)
			}
		}
	}
	if late != 1 {
		t.Fatalf("%d rules with the id, want 1", late)
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	if len(e.alerts()) != 0 {
		t.Fatalf("alerts %+v", e.alerts())
	}
}
