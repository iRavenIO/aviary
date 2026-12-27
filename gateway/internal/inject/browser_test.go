package inject

import (
	"bufio"
	"bytes"
	"compress/gzip"
	"compress/zlib"
	"crypto/sha1" //nolint:gosec // the WebSocket accept value of RFC 6455.
	"encoding/base64"
	"html"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/proxy"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// Test values of the browser swap. None of the real ones, in any form, may
// show in a log line, a trace record, an error or an answer to the VM.
const (
	brScope        = "run-1"
	realCookie     = "REALCOOKIE-c0ffee91ab"
	realHostCookie = "HOSTONLY-77aa55bb33"
	realPassword   = `pw&"k=+%9REALPW`
	fakePassword   = `ab-_c.~-1ABCDEF`
	ruleSite       = "site"
	ruleEvil       = "evil"
	ruleOther      = "other"
	rulePort       = "port"
	wwwHost        = "www.example.com"
	subHost        = "sub.example.com"
	aHost          = "a.example.com"
	bHost          = "b.example.com"
	lookAlike      = "example.com.evil.test"
	otherHost      = "other.test"
)

var placeholderRE = regexp.MustCompile(`avs_[A-Za-z0-9]{32}`)

// realForms are the real values as they may leak: raw and in the encodings
// the swap writes or a page echoes.
func realForms() []string {
	var out []string
	for _, v := range []string{realCookie, realHostCookie, realPassword} {
		out = append(out, v, url.QueryEscape(v), jsonString(v, false), jsonString(v, true), html.EscapeString(v))
	}
	return out
}

func browserStartFrame() wire.Start {
	rule := func(id, host string) wire.Rule {
		return wire.Rule{ID: id, Protocol: "http", Host: host, Methods: []string{"GET", "POST"}, MaxRequestBytes: 4 << 20}
	}
	site := rule(ruleSite, "*.example.com")
	site.WebSocket = true
	port := rule(rulePort, wwwHost)
	port.Port = 8443
	return wire.Start{
		Mode:  wire.ModeAllowlist,
		Names: []string{},
		Policy: wire.Policy{
			Rules:        []wire.Rule{site, port, rule(ruleEvil, lookAlike), rule(ruleOther, otherHost)},
			Deny:         []string{},
			AllowPrivate: []string{},
		},
	}
}

// browserEnv starts an injector whose upstream speaks TLS for every test
// host, with no browser frame sent yet.
func browserEnv(t *testing.T, up *upstream) *env {
	t.Helper()
	ca, caKey := newCA(t, "Browser Test Root")
	cert := leaf(t, ca, caKey, []string{wwwHost, subHost, aHost, bHost, lookAlike, otherHost}, time.Now().Add(time.Hour))
	up.cert = &cert
	pool := newCerts(t).roots
	pool.AddCert(ca)
	e := newEnv(t, up, envOptions{roots: pool})
	e.send(testConfig())
	e.send(browserStartFrame())
	return e
}

// startBrowser starts the injector with the browser on (an empty
// browser-cookies frame naming the run's scope) and a password fake for
// example.com.
func startBrowser(t *testing.T, up *upstream) *env {
	t.Helper()
	e := browserEnv(t, up)
	e.send(wire.BrowserCookies{Scope: brScope, Run: true})
	e.send(wire.SetBrowserSecret{Scope: brScope, Site: "example.com", Fake: fakePassword, Secret: wire.NewSecret([]byte(realPassword))})
	e.waitBrowser(func(b *browserStore) bool { return b.runScope != "" && len(b.fakes["example.com"]) == 1 })
	return e
}

func (e *env) waitBrowser(ok func(b *browserStore) bool) {
	e.t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for {
		e.srv.browser.mu.RLock()
		done := e.srv.st.Load() != nil && ok(&e.srv.browser)
		e.srv.browser.mu.RUnlock()
		if done {
			return
		}
		if time.Now().After(deadline) {
			e.t.Fatal("browser frames not taken")
		}
		time.Sleep(time.Millisecond)
	}
}

func siteHeader(host, rule string) proxy.InjectorHeader {
	return header("https", host, 443, rule, "")
}

// checkNoReal asserts that no real value is in a log line, a record other
// than browser-cookie-seen, an error or an answer to the VM.
func (e *env) checkNoReal(runErr error) {
	e.t.Helper()
	e.checkNoSecret(runErr)
	var recs bytes.Buffer
	for _, m := range e.recordList() {
		if _, ok := m.(wire.BrowserCookieSeen); ok {
			continue
		}
		p, err := wire.Encode(m)
		if err != nil {
			e.t.Fatal(err)
		}
		recs.Write(p)
	}
	for _, sec := range realForms() {
		if bytes.Contains(e.logs.Bytes(), []byte(sec)) {
			e.t.Errorf("a real value is in the log")
		}
		if bytes.Contains(recs.Bytes(), []byte(sec)) {
			e.t.Errorf("a real value is in a trace record")
		}
		if runErr != nil && strings.Contains(runErr.Error(), sec) {
			e.t.Errorf("a real value is in the error of Run")
		}
		for _, err := range e.errs {
			if strings.Contains(err.Error(), sec) {
				e.t.Errorf("a real value is in an error")
			}
		}
		for _, a := range e.answers {
			if bytes.Contains(a, []byte(sec)) {
				e.t.Errorf("a real value is in an answer to the VM: %q", a[:min(len(a), 300)])
			}
		}
	}
}

func (e *env) seen() []wire.BrowserCookieSeen {
	var out []wire.BrowserCookieSeen
	for _, m := range e.recordList() {
		if s, ok := m.(wire.BrowserCookieSeen); ok {
			out = append(out, s)
		}
	}
	return out
}

func wsFrame(op byte, p string) string { return string([]byte{op, byte(len(p))}) + p }

// siteUpstream is a site: /login sets a Domain cookie and redirects with its
// real value, /login-host sets a host-only cookie, /echo reflects the
// request's cookie and body in the status text, a header and the body, /gz
// answers compressed, /ws opens a WebSocket that sends the cookie back.
func siteUpstream() *upstream {
	return &upstream{answer: func(r *http.Request, body []byte) string {
		cookie := r.Header.Get("Cookie")
		switch r.URL.Path {
		case "/login":
			return "HTTP/1.1 302 Found\r\n" +
				"set-cookie: sid=" + realCookie + "; Domain=.example.com; Path=/; Secure; HttpOnly\r\n" +
				"set-cookie: gone=; Max-Age=0\r\n" +
				"set-cookie: lang=en\r\n" +
				"location: https://" + otherHost + "/next?c=" + realCookie + "\r\n" +
				"content-length: 0\r\n\r\n"
		case "/echo-auth":
			// Echoes the Authorization value in a field and the body, raw
			// and decoded.
			a := r.Header.Get("Authorization")
			_, tok, _ := strings.Cut(a, " ")
			dec, _ := base64.StdEncoding.DecodeString(tok)
			b := a + "|" + string(dec)
			return "HTTP/1.1 200 OK\r\nx-echo: " + a + "\r\ncontent-type: text/plain\r\ncontent-length: " +
				strconv.Itoa(len(b)) + "\r\n\r\n" + b
		case "/login-host":
			return "HTTP/1.1 200 OK\r\nset-cookie: hid=" + realHostCookie + "; Path=/\r\ncontent-length: 0\r\n\r\n"
		case "/echo":
			b := string(body) + "|" + cookie + "|" + r.Header.Get("X-Csrf")
			return "HTTP/1.1 200 " + cookie + "\r\nx-echo: " + cookie + "\r\ncontent-type: text/html\r\ncontent-length: " +
				strconv.Itoa(len(b)) + "\r\n\r\n" + b
		case "/gz", "/deflate", "/br":
			// A server that compresses whatever the request asked for.
			plain := []byte("token " + strings.TrimPrefix(cookie, "sid=") + " end")
			enc := map[string]string{"/gz": "gzip", "/deflate": "deflate", "/br": "br"}[r.URL.Path]
			z := compressAs(enc, plain)
			return "HTTP/1.1 200 OK\r\ncontent-encoding: " + enc + "\r\ncontent-length: " + strconv.Itoa(len(z)) + "\r\n\r\n" + string(z)
		case "/bomb":
			z := compressAs("gzip", make([]byte, MaxBrowserAnswerBytes+1024))
			return "HTTP/1.1 200 OK\r\ncontent-encoding: gzip\r\ncontent-length: " + strconv.Itoa(len(z)) + "\r\n\r\n" + string(z)
		case "/ws":
			sum := sha1.Sum([]byte(r.Header.Get("Sec-WebSocket-Key") + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")) //nolint:gosec // RFC 6455.
			v := strings.TrimPrefix(cookie, "sid=")
			return "HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-accept: " +
				base64.StdEncoding.EncodeToString(sum[:]) + "\r\n\r\n" +
				wsFrame(0x01, "whole "+v+" token "+v[:5]) + wsFrame(0x80, v[5:]+" end")
		}
		return "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok"
	}}
}

func parseAnswer(t *testing.T, out string) *http.Response {
	t.Helper()
	resp, err := http.ReadResponse(bufio.NewReader(strings.NewReader(out)), nil)
	if err != nil {
		t.Fatalf("answer is not HTTP: %q", out)
	}
	return resp
}

// signIn gets the cookie set by www.example.com and returns the placeholder
// the VM got.
func signIn(t *testing.T, e *env) string {
	t.Helper()
	out := e.do(siteHeader(wwwHost, ruleSite), "GET /login HTTP/1.1\r\nhost: "+wwwHost+"\r\n\r\n")
	resp := parseAnswer(t, out)
	if resp.StatusCode != http.StatusFound {
		t.Fatalf("sign-in answer: %q", out)
	}
	var ph string
	for _, v := range resp.Header.Values("Set-Cookie") {
		if strings.HasPrefix(v, "sid=") {
			ph = placeholderRE.FindString(v)
			if v != "sid="+ph+"; Domain=.example.com; Path=/; Secure; HttpOnly" {
				t.Fatalf("the cookie's attributes changed: %q", v)
			}
		}
	}
	if ph == "" {
		t.Fatalf("no placeholder in the answer: %q", out)
	}
	sc := resp.Header.Values("Set-Cookie")
	if !slicesContain(sc, "gone=; Max-Age=0") || !slicesContain(sc, "lang=en") {
		t.Fatalf("a removal or a short cookie was changed: %q", sc)
	}
	// The redirect's real value is masked back to the placeholder.
	if loc := resp.Header.Get("Location"); loc != "https://"+otherHost+"/next?c="+ph {
		t.Fatalf("location not masked: %q", loc)
	}
	return ph
}

func slicesContain(list []string, v string) bool {
	for _, x := range list {
		if x == v {
			return true
		}
	}
	return false
}

// The cookie swap both ways: Set-Cookie to a placeholder, aviaryd gets the
// real value, and the placeholder goes back as the real value in the cookie
// and CSRF fields to a host the cookie's Domain covers. Other fields keep
// the placeholder.
func TestBrowserCookieSwapBothWays(t *testing.T) {
	up := siteUpstream()
	e := startBrowser(t, up)
	ph := signIn(t, e)

	seen := e.seen()
	if len(seen) != 1 || seen[0].Scope != brScope || seen[0].Site != "example.com" || seen[0].Host != wwwHost ||
		seen[0].Name != "sid" || seen[0].Placeholder != ph || string(seen[0].Value.Reveal()) != realCookie ||
		seen[0].Attrs != "Domain=.example.com; Path=/; Secure; HttpOnly" {
		t.Fatalf("browser-cookie-seen: %d records", len(seen))
	}

	// Domain=.example.com used on a subdomain: allowed and swapped.
	before := len(up.got())
	out := e.do(siteHeader(subHost, ruleSite), "GET /home HTTP/1.1\r\nhost: "+subHost+"\r\ncookie: sid="+ph+
		"; theme=dark\r\nx-csrf: "+ph+"\r\nx-other: "+ph+"\r\n\r\n")
	if status(t, out) != http.StatusOK {
		t.Fatalf("subdomain request: %q", out)
	}
	got := up.got()[before:]
	if !strings.Contains(got, "sid="+realCookie+"; theme=dark") || !strings.Contains(got, "x-csrf: "+realCookie) ||
		!strings.Contains(got, "x-other: "+ph) {
		t.Fatalf("swap upstream: %q", got)
	}
	if !strings.Contains(got, "accept-encoding: identity") {
		t.Fatal("a swapped request did not ask for no compression")
	}

	// The same cookie set again keeps its placeholder.
	if again := signIn(t, e); again != ph {
		t.Fatal("a cookie set again got a new placeholder")
	}
	e.checkNoReal(e.stop())
}

// Negative: every real value a request carried is masked out of
// the answer's status text, headers and body, in every encoding.
func TestBrowserAnswerReflectionMasked(t *testing.T) {
	up := siteUpstream()
	e := startBrowser(t, up)
	ph := signIn(t, e)
	cases := []struct{ ctype, body string }{
		{"application/x-www-form-urlencoded", "user=kim&pass=" + fakePassword},
		{"application/json", `{"pass":"` + fakePassword + `"}`},
		{"multipart/form-data; boundary=x", "--x\r\n\r\n" + fakePassword + "\r\n--x--"},
		{"text/plain", "pass=" + fakePassword + "\r\n"},
	}
	for _, c := range cases {
		before := len(up.got())
		out := e.do(siteHeader(wwwHost, ruleSite), "POST /echo HTTP/1.1\r\nhost: "+wwwHost+"\r\ncookie: sid="+ph+
			"\r\nx-csrf: "+ph+"\r\ncontent-type: "+c.ctype+"\r\ncontent-length: "+strconv.Itoa(len(c.body))+"\r\n\r\n"+c.body)
		resp := parseAnswer(t, out)
		if resp.StatusCode != http.StatusOK || resp.Status != "200 sid="+ph || resp.Header.Get("X-Echo") != "sid="+ph {
			t.Errorf("%s: status or header not masked: %q", c.ctype, out)
		}
		if !strings.Contains(up.got()[before:], "REALPW") {
			t.Errorf("%s: the fake was not swapped upstream", c.ctype)
		}
	}
	e.checkNoReal(e.stop())
}

// Negative: a WebSocket that sends the real cookie back has it
// masked, also when it is split over two frames.
func TestBrowserWebSocketReflectionMasked(t *testing.T) {
	up := siteUpstream()
	e := startBrowser(t, up)
	ph := signIn(t, e)
	out := e.do(siteHeader(wwwHost, ruleSite), "GET /ws HTTP/1.1\r\nhost: "+wwwHost+
		"\r\nupgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\nsec-websocket-version: 13\r\ncookie: sid="+ph+"\r\n\r\n")
	if status(t, out) != http.StatusSwitchingProtocols || !strings.Contains(out, " end") {
		t.Fatalf("%q", out)
	}
	if !strings.Contains(up.got(), "sid="+realCookie) {
		t.Fatal("the cookie was not swapped upstream")
	}
	if strings.Contains(out, realCookie[5:]) {
		t.Fatal("the tail of a split real value reached the VM")
	}
	e.checkNoReal(e.stop())
}

// Negative: a compressed answer to a swapped request is refused.
// An answer compressed against the request's wish is opened
// (gzip, deflate), masked and sent plain; another encoding is refused and
// traced; an opened answer past the limit ends.
func TestBrowserCompressedAnswerRefused(t *testing.T) {
	up := siteUpstream()
	e := startBrowser(t, up)
	ph := signIn(t, e)
	get := func(path string) string {
		return e.do(siteHeader(wwwHost, ruleSite), "GET "+path+" HTTP/1.1\r\nhost: "+wwwHost+"\r\naccept-encoding: gzip\r\ncookie: sid="+ph+"\r\n\r\n")
	}
	for _, path := range []string{"/gz", "/deflate"} {
		resp := parseAnswer(t, get(path))
		body, _ := io.ReadAll(resp.Body)
		if resp.StatusCode != http.StatusOK || resp.Header.Get("Content-Encoding") != "" || string(body) != "token "+ph+" end" {
			t.Errorf("%s: %d %q %q", path, resp.StatusCode, resp.Header, body)
		}
	}
	if out := get("/br"); status(t, out) != http.StatusBadGateway {
		t.Fatalf("br: %q", out)
	}
	// The bomb opens to 64 MiB; its time depends on the load, so no deadline.
	bomb := e.doNoDeadline(siteHeader(wwwHost, ruleSite), "GET /bomb HTTP/1.1\r\nhost: "+wwwHost+"\r\naccept-encoding: gzip\r\ncookie: sid="+ph+"\r\n\r\n")
	if out := bomb; len(out) > MaxBrowserAnswerBytes+64<<10 {
		t.Fatalf("the opened answer passed the limit: %d bytes", len(out))
	}
	e.checkNoReal(e.stop())
	reasons := map[string]bool{}
	for _, c := range e.connections() {
		reasons[c.Reason] = true
	}
	if !reasons[ReasonBrowserEncoding] || !reasons[ReasonBrowserAnswerLarge] {
		t.Fatalf("not traced: %v", reasons)
	}
}

func compressAs(enc string, plain []byte) []byte {
	var b bytes.Buffer
	switch enc {
	case "gzip":
		w := gzip.NewWriter(&b)
		_, _ = w.Write(plain)
		_ = w.Close()
	case "deflate":
		w := zlib.NewWriter(&b)
		_, _ = w.Write(plain)
		_ = w.Close()
	default:
		b.Write(plain)
	}
	return b.Bytes()
}

// Negative: plain http never gets a real value; https on another
// port does.
func TestBrowserPlainHTTPNotSwapped(t *testing.T) {
	up := siteUpstream()
	e := startBrowser(t, up)
	ph := signIn(t, e)
	up.mu.Lock()
	up.cert = nil
	up.mu.Unlock()
	before := len(up.got())
	body := "pass=" + fakePassword
	out := e.do(header("http", wwwHost, 80, ruleSite, ""), "POST / HTTP/1.1\r\nhost: "+wwwHost+"\r\ncookie: sid="+ph+
		"\r\ncontent-type: application/x-www-form-urlencoded\r\ncontent-length: "+strconv.Itoa(len(body))+"\r\n\r\n"+body)
	if status(t, out) != http.StatusOK {
		t.Fatalf("%q", out)
	}
	got := up.got()[before:]
	if !strings.Contains(got, "sid="+ph) || !strings.HasSuffix(got, body) || strings.Contains(got, "REAL") {
		t.Fatalf("plain http carried a real value or lost the placeholder: %q", got)
	}
	traced := false
	for _, c := range e.connections() {
		traced = traced || c.Reason == ReasonBrowserPlainHTTP
	}
	if !traced {
		t.Error("the skipped swap on plain http is not traced")
	}
	up.mu.Lock()
	ca, caKey := newCA(t, "Port Root")
	cert := leaf(t, ca, caKey, []string{wwwHost}, time.Now().Add(time.Hour))
	up.cert = &cert
	up.mu.Unlock()
	e.srv.cfg.Roots.AddCert(ca)
	before = len(up.got())
	out = e.do(header("https", wwwHost, 8443, rulePort, ""), "GET / HTTP/1.1\r\nhost: "+wwwHost+":8443\r\ncookie: sid="+ph+"\r\n\r\n")
	if status(t, out) != http.StatusOK || !strings.Contains(up.got()[before:], "sid="+realCookie) {
		t.Fatalf("https on another port not swapped: %q", out)
	}
	e.checkNoReal(e.stop())
}

// Negative: a host-only cookie goes to its own host only; on
// another host of the same site its placeholder passes unchanged.
func TestBrowserHostOnlyCookie(t *testing.T) {
	up := siteUpstream()
	e := startBrowser(t, up)
	out := e.do(siteHeader(aHost, ruleSite), "GET /login-host HTTP/1.1\r\nhost: "+aHost+"\r\n\r\n")
	ph := placeholderRE.FindString(parseAnswer(t, out).Header.Get("Set-Cookie"))
	if ph == "" {
		t.Fatalf("%q", out)
	}
	for host, want := range map[string]string{aHost: "hid=" + realHostCookie, bHost: "hid=" + ph} {
		before := len(up.got())
		if out := e.do(siteHeader(host, ruleSite), "GET / HTTP/1.1\r\nhost: "+host+"\r\ncookie: hid="+ph+"\r\n\r\n"); status(t, out) != http.StatusOK {
			t.Fatalf("%s: %q", host, out)
		}
		if got := up.got()[before:]; !strings.Contains(got, want) {
			t.Errorf("%s: upstream got %q", host, got)
		}
	}
	e.checkNoReal(e.stop())
}

// Negative: a new cookie is filed under the run's scope, a
// cookie loaded from another scope keeps that scope when its site sets it
// again, whatever order the frames came in.
func TestBrowserScopeOrder(t *testing.T) {
	up := siteUpstream()
	e := browserEnv(t, up)
	loaded := "avs_" + strings.Repeat("L0ad", 8)
	e.send(wire.BrowserCookies{Scope: brScope, Run: true})
	e.send(wire.BrowserCookies{Scope: "all", Items: []wire.BrowserCookie{{Site: "example.com", Host: aHost, Name: "hid",
		Placeholder: loaded, Value: wire.NewSecret([]byte("OLDVALUE-123456")), Attrs: "Path=/"}}})
	e.waitBrowser(func(b *browserStore) bool { return len(b.cookies) == 1 })
	signIn(t, e)
	out := e.do(siteHeader(aHost, ruleSite), "GET /login-host HTTP/1.1\r\nhost: "+aHost+"\r\n\r\n")
	if !strings.Contains(out, "hid="+loaded) {
		t.Fatalf("a held cookie got a new placeholder: %q", out)
	}
	scopes := map[string]string{}
	for _, s := range e.seen() {
		scopes[s.Name] = s.Scope
	}
	if scopes["sid"] != brScope || scopes["hid"] != "all" {
		t.Fatalf("scopes: %v", scopes)
	}
	e.checkNoReal(e.stop())
}

// Negative: a placeholder sent to another site, to a look-alike domain, and
// in the URL a redirect points to, is refused and traced; nothing reaches
// upstream.
func TestBrowserPlaceholderToOtherSiteRefused(t *testing.T) {
	up := siteUpstream()
	e := startBrowser(t, up)
	ph := signIn(t, e)
	dials := up.dialCount()

	cases := []struct {
		name, host, rule, raw string
	}{
		{"look-alike cookie", lookAlike, ruleEvil, "GET / HTTP/1.1\r\nhost: " + lookAlike + "\r\ncookie: sid=" + ph + "\r\n\r\n"},
		{"other registrable domain", otherHost, ruleOther, "GET / HTTP/1.1\r\nhost: " + otherHost + "\r\ncookie: sid=" + ph + "\r\n\r\n"},
		{"redirect target", otherHost, ruleOther, "GET /next?c=" + ph + " HTTP/1.1\r\nhost: " + otherHost + "\r\n\r\n"},
		{"percent-encoded in target", otherHost, ruleOther, "GET /next?c=%61" + ph[1:] + " HTTP/1.1\r\nhost: " + otherHost + "\r\n\r\n"},
		{"other header", otherHost, ruleOther, "GET / HTTP/1.1\r\nhost: " + otherHost + "\r\nx-token: Bearer " + ph + "\r\n\r\n"},
		{"body", otherHost, ruleOther, "POST / HTTP/1.1\r\nhost: " + otherHost + "\r\ncontent-type: text/plain\r\ncontent-length: 40\r\n\r\nt=" + ph + "xx"},
		{"chunked body", otherHost, ruleOther, "POST / HTTP/1.1\r\nhost: " + otherHost + "\r\ncontent-type: application/json\r\ntransfer-encoding: chunked\r\n\r\n" +
			"a\r\n{\"t\":\"" + ph[:4] + "\r\n" + strconv.FormatInt(int64(len(ph)-4+2), 16) + "\r\n" + ph[4:] + "\"}\r\n0\r\n\r\n"},
	}
	for _, c := range cases {
		before := len(e.alerts())
		out := e.do(siteHeader(c.host, c.rule), c.raw)
		if status(t, out) != http.StatusForbidden {
			t.Errorf("%s: not refused: %q", c.name, out)
		}
		if n := len(e.alerts()); n != before+1 {
			t.Errorf("%s: %d alerts, want one more", c.name, n-before)
		}
	}
	for _, a := range e.alerts() {
		if a.Kind != wire.AlertPlaceholderMisuse || a.Detail != detailBrowserPlaceholder {
			t.Errorf("alert %s: %s", a.Kind, a.Detail)
		}
	}
	// The head cases never dial; the body cases close upstream first.
	if up.dialCount() > dials+2 {
		t.Errorf("%d dials for refused requests", up.dialCount()-dials)
	}
	if strings.Contains(up.got(), realCookie+"\r\n") || strings.Count(up.got(), "sid="+realCookie) > 0 {
		t.Error("the real cookie reached another site")
	}
	e.checkNoReal(e.stop())
}

// Limit: a placeholder in a JSON \u escape to another site is
// not seen and goes out unrefused. Only the placeholder leaves, never the
// real value.
func TestBrowserEscapedPlaceholderLimit(t *testing.T) {
	up := siteUpstream()
	e := startBrowser(t, up)
	ph := signIn(t, e)
	before := len(up.got())
	body := `{"t":"\u0061` + ph[1:] + `"}`
	out := e.do(siteHeader(otherHost, ruleOther), "POST / HTTP/1.1\r\nhost: "+otherHost+"\r\ncontent-type: application/json\r\ncontent-length: "+
		strconv.Itoa(len(body))+"\r\n\r\n"+body)
	if status(t, out) != http.StatusOK || !strings.HasSuffix(up.got()[before:], body) {
		t.Fatalf("the documented limit changed: %q", out)
	}
	e.checkNoReal(e.stop())
}

// A password fake goes out as the real value, encoded for the body, only to
// its own site and only as a whole value; to another site it goes out
// unchanged.
func TestBrowserPasswordSwapEncodings(t *testing.T) {
	up := siteUpstream()
	e := startBrowser(t, up)

	q := url.QueryEscape(realPassword)
	cases := []struct {
		name, ctype, body, want string
	}{
		{"form", "application/x-www-form-urlencoded", "user=kim&pass=" + fakePassword, "user=kim&pass=" + q},
		{"twice", "application/x-www-form-urlencoded", "pass=" + fakePassword + "&again=" + fakePassword, "pass=" + q + "&again=" + q},
		{"inside a longer token", "application/x-www-form-urlencoded", "pass=" + fakePassword + "&note=x" + fakePassword + "x",
			"pass=" + q + "&note=x" + fakePassword + "x"},
		{"json", "application/json", `{"pass":"` + fakePassword + `","n":"a ` + fakePassword + `"}`,
			`{"pass":"` + jsonString(realPassword, false) + `","n":"a ` + fakePassword + `"}`},
		{"json escaped quote", "application/json", `{"n":"\"` + fakePassword + `\""}`, `{"n":"\"` + fakePassword + `\""}`},
		{"text/plain", "text/plain", "pass=" + fakePassword + "\r\nn=a" + fakePassword + "\r\n", "pass=" + realPassword + "\r\nn=a" + fakePassword + "\r\n"},
		{"multipart", "multipart/form-data; boundary=x", "--x\r\n\r\n" + fakePassword + "\r\n--x--", "--x\r\n\r\n" + realPassword + "\r\n--x--"},
		{"unknown type", "application/xml", "<p>" + fakePassword + "</p>", "<p>" + fakePassword + "</p>"},
	}
	for _, c := range cases {
		upBefore := len(up.got())
		raw := "POST /login2 HTTP/1.1\r\nhost: " + wwwHost + "\r\ncontent-type: " + c.ctype + "\r\ncontent-length: " + strconv.Itoa(len(c.body)) + "\r\n\r\n" + c.body
		if out := e.do(siteHeader(wwwHost, ruleSite), raw); status(t, out) != http.StatusOK {
			t.Fatalf("%s: %q", c.name, out)
		}
		got := up.got()[upBefore:]
		if !strings.HasSuffix(got, "\r\n\r\n"+c.want) || !strings.Contains(got, "content-length: "+strconv.Itoa(len(c.want))+"\r\n") {
			t.Errorf("%s: upstream got %q", c.name, got)
		}
	}

	// Another site gets the fake unchanged.
	upBefore := len(up.got())
	body := "pass=" + fakePassword
	raw := "POST / HTTP/1.1\r\nhost: " + otherHost + "\r\ncontent-type: application/x-www-form-urlencoded\r\ncontent-length: " + strconv.Itoa(len(body)) + "\r\n\r\n" + body
	if out := e.do(siteHeader(otherHost, ruleOther), raw); status(t, out) != http.StatusOK {
		t.Fatalf("other site: %q", out)
	}
	if got := up.got()[upBefore:]; !strings.HasSuffix(got, body) || strings.Contains(got, "REALPW") {
		t.Errorf("other site got %q", got)
	}
	e.checkNoReal(e.stop())
}

// Negative: a credential placeholder in a body the browser swap
// reads is refused once, with one answer and one alert.
func TestBrowserCredentialPlaceholderRefusedOnce(t *testing.T) {
	up := siteUpstream()
	e := startBrowser(t, up)
	body := "pass=" + fakePassword + "&k=" + apiPlaceholder
	out := e.do(siteHeader(wwwHost, ruleSite), "POST / HTTP/1.1\r\nhost: "+wwwHost+
		"\r\ncontent-type: application/x-www-form-urlencoded\r\ncontent-length: "+strconv.Itoa(len(body))+"\r\n\r\n"+body)
	if status(t, out) != http.StatusForbidden || strings.Count(out, "HTTP/1.1 ") != 1 {
		t.Fatalf("%q", out)
	}
	if n := len(e.alerts()); n != 1 {
		t.Fatalf("%d alerts", n)
	}
	e.checkNoReal(e.stop())
	for _, c := range e.connections() {
		if c.Reason == ReasonBrowserPlaceholder {
			t.Fatal("the record took the browser reason")
		}
	}
}

// A chunked body to the bound site is swapped and re-sent with a length.
func TestBrowserChunkedBodySentWithLength(t *testing.T) {
	up := siteUpstream()
	e := startBrowser(t, up)
	half := len(fakePassword) / 2
	raw := "POST /login2 HTTP/1.1\r\nhost: " + wwwHost + "\r\ncontent-type: application/x-www-form-urlencoded\r\ntransfer-encoding: chunked\r\n\r\n" +
		strconv.FormatInt(int64(len("pass=")+half), 16) + "\r\npass=" + fakePassword[:half] + "\r\n" +
		strconv.FormatInt(int64(len(fakePassword)-half), 16) + "\r\n" + fakePassword[half:] + "\r\n0\r\n\r\n"
	if out := e.do(siteHeader(wwwHost, ruleSite), raw); status(t, out) != http.StatusOK {
		t.Fatalf("%q", out)
	}
	got := up.got()
	want := "pass=" + url.QueryEscape(realPassword)
	if !strings.HasSuffix(got, "\r\n\r\n"+want) || strings.Contains(got, "transfer-encoding") ||
		!strings.Contains(got, "content-length: "+strconv.Itoa(len(want))+"\r\n") {
		t.Fatalf("upstream got %q", got)
	}
	e.checkNoReal(e.stop())
}

// A body over 1 MiB passes unchanged and the record says the swap was
// skipped; with a declared length and chunked.
func TestBrowserLargeBodyUnchangedAndTraced(t *testing.T) {
	up := siteUpstream()
	e := startBrowser(t, up)
	big := "pass=" + fakePassword + "&x=" + strings.Repeat("x", MaxBrowserBody)
	for _, chunked := range []bool{false, true} {
		upBefore := len(up.got())
		raw := "POST /upload HTTP/1.1\r\nhost: " + wwwHost + "\r\ncontent-type: application/x-www-form-urlencoded\r\n"
		if chunked {
			raw += "transfer-encoding: chunked\r\n\r\n" + strconv.FormatInt(int64(len(big)), 16) + "\r\n" + big + "\r\n0\r\n\r\n"
		} else {
			raw += "content-length: " + strconv.Itoa(len(big)) + "\r\n\r\n" + big
		}
		if out := e.do(siteHeader(wwwHost, ruleSite), raw); status(t, out) != http.StatusOK {
			t.Fatalf("chunked %v: %q", chunked, out[:min(len(out), 200)])
		}
		got := up.got()[upBefore:]
		if !strings.Contains(got, fakePassword+"&x=xxxx") || strings.Contains(got, "REALPW") {
			t.Errorf("chunked %v: the large body changed", chunked)
		}
	}
	e.checkNoReal(e.stop())
	n := 0
	for _, c := range e.connections() {
		if c.Reason == ReasonBrowserBodyLarge && c.Status == wire.StatusCompleted {
			n++
		}
	}
	if n != 2 {
		t.Fatalf("%d records trace the skipped swap, want 2", n)
	}
}

// Negative: with the browser off nothing changes: a Set-Cookie reaches the
// VM as it is (the injector holds nothing to swap) and no record is sent.
func TestBrowserOffChangesNothing(t *testing.T) {
	up := &upstream{answer: func(*http.Request, []byte) string {
		return "HTTP/1.1 200 OK\r\nset-cookie: a=plainvalue1234\r\ncontent-length: 0\r\n\r\n"
	}}
	e := browserEnv(t, up)
	e.waitBrowser(func(*browserStore) bool { return true })
	out := e.do(siteHeader(wwwHost, ruleSite), "GET / HTTP/1.1\r\nhost: "+wwwHost+"\r\n\r\n")
	if !strings.Contains(out, "a=plainvalue1234") {
		t.Fatalf("%q", out)
	}
	if len(e.seen()) != 0 {
		t.Fatal("records sent with the browser off")
	}
	_ = e.stop()
}

// Negative: a Set-Cookie with no name, or with a Domain past the site,
// would put its real value in the VM, so it is dropped; a real value that
// only has the placeholder form is still swapped.
func TestBrowserBadCookiesDropped(t *testing.T) {
	lookalike := "avs_" + strings.Repeat("R3al", 8)
	up := &upstream{answer: func(*http.Request, []byte) string {
		return "HTTP/1.1 200 OK\r\nset-cookie: " + realCookie + "\r\nset-cookie: =" + realCookie +
			"\r\nset-cookie: x=" + realCookie + "; Domain=com\r\nset-cookie: y=" + realCookie + "; Domain=other.test" +
			"\r\nset-cookie: z=" + lookalike + "\r\ncontent-length: 0\r\n\r\n"
	}}
	e := startBrowser(t, up)
	out := e.do(siteHeader(wwwHost, ruleSite), "GET / HTTP/1.1\r\nhost: "+wwwHost+"\r\n\r\n")
	sc := parseAnswer(t, out).Header.Values("Set-Cookie")
	if len(sc) != 1 || !strings.HasPrefix(sc[0], "z=avs_") || strings.Contains(sc[0], lookalike) {
		t.Fatalf("%q", sc)
	}
	_ = e.stop()
	if s := e.seen(); len(s) != 1 || string(s[0].Value.Reveal()) != lookalike {
		t.Fatal("a real value with the placeholder form was not held")
	}
}

// Negative: browser frames with a bad site or fake are refused; the store
// stays empty and the error holds no value.
func TestBrowserFramesRefused(t *testing.T) {
	var b browserStore
	// A host is bound to its site (computed here).
	if err := b.setSecret(wire.SetBrowserSecret{Scope: brScope, Site: "www.example.com", Fake: fakePassword, Secret: wire.NewSecret([]byte(realPassword))}); err != nil || len(b.fakes["example.com"]) != 1 || len(b.fakes["www.example.com"]) != 0 {
		t.Fatalf("a host is not bound to its site: %v", err)
	}
	b.wipe()
	bad := []wire.SetBrowserSecret{
		{Scope: brScope, Site: "example.com", Fake: realPassword, Secret: wire.NewSecret([]byte(realPassword))},
		{Scope: brScope, Site: "example.com", Fake: "aaaaaaaa", Secret: wire.NewSecret([]byte(realPassword))},
		{Scope: brScope, Site: "example.com", Fake: "abcdefg", Secret: wire.NewSecret([]byte("hijklmn"))},
		{Scope: "nope", Site: "example.com", Fake: fakePassword, Secret: wire.NewSecret([]byte(realPassword))},
	}
	for i, m := range bad {
		err := b.setSecret(m)
		if err == nil {
			t.Errorf("frame %d taken", i)
			continue
		}
		for _, f := range realForms() {
			if strings.Contains(err.Error(), f) {
				t.Errorf("frame %d: a real value in the error", i)
			}
		}
	}
	if len(b.fakes) != 0 {
		t.Fatal("a refused frame changed the store")
	}
	ph := "avs_" + strings.Repeat("Ab1", 10) + "xy"
	for _, item := range []wire.BrowserCookie{
		{Site: "www.example.com", Host: "www.example.com", Name: "sid", Placeholder: ph, Value: wire.NewSecret([]byte(realCookie))},
		{Site: "example.com", Host: "other.test", Name: "sid", Placeholder: ph, Value: wire.NewSecret([]byte(realCookie))},
		{Site: "example.com", Host: "a.example.com", Name: "sid", Placeholder: ph, Value: wire.NewSecret([]byte(realCookie)), Attrs: "Domain=b.example.com"},
	} {
		if err := b.setCookies(wire.BrowserCookies{Scope: brScope, Items: []wire.BrowserCookie{item}}); err == nil || len(b.cookies) != 0 {
			t.Fatalf("a cookie outside its site was taken: %s %s", item.Host, item.Attrs)
		}
	}
	// A taken cookie is removed by an item with no value and wiped.
	if err := b.setCookies(wire.BrowserCookies{Scope: brScope, Items: []wire.BrowserCookie{
		{Site: "example.com", Host: "example.com", Name: "sid", Placeholder: ph, Value: wire.NewSecret([]byte(realCookie))},
	}}); err != nil {
		t.Fatal(err)
	}
	held := b.cookies[ph].value
	if err := b.setCookies(wire.BrowserCookies{Scope: brScope, Items: []wire.BrowserCookie{
		{Site: "example.com", Host: "example.com", Name: "sid", Placeholder: ph},
	}}); err != nil {
		t.Fatal(err)
	}
	if len(b.cookies) != 0 || len(b.byKey) != 0 || string(held) == realCookie {
		t.Fatal("a removed cookie is still held or not wiped")
	}
}

// Wiping the server clears every real value and switches the swap off.
func TestBrowserWipe(t *testing.T) {
	var b browserStore
	ph := "avs_" + strings.Repeat("Zz9", 10) + "ab"
	if err := b.setCookies(wire.BrowserCookies{Scope: brScope, Run: true, Items: []wire.BrowserCookie{
		{Site: "example.com", Host: "example.com", Name: "sid", Placeholder: ph, Value: wire.NewSecret([]byte(realCookie))},
	}}); err != nil {
		t.Fatal(err)
	}
	if err := b.setSecret(wire.SetBrowserSecret{Scope: brScope, Site: "example.com", Fake: fakePassword, Secret: wire.NewSecret([]byte(realPassword))}); err != nil {
		t.Fatal(err)
	}
	c, f := b.cookies[ph].value, b.fakes["example.com"][0].secret
	b.wipe()
	if strings.Contains(string(c), "REAL") || strings.Contains(string(f), "REAL") || b.cookies != nil || b.runScope != "" {
		t.Fatal("real values survive the wipe")
	}
}

// The site is the registrable domain; an address is its own site.
func TestSiteOf(t *testing.T) {
	for host, want := range map[string]string{
		"www.example.com":       "example.com",
		"a.b.example.co.uk":     "example.co.uk",
		"example.com.evil.test": "evil.test",
		"user.github.io":        "user.github.io",
		"github.io":             "github.io",
		"10.0.0.1":              "10.0.0.1",
		"2001:db8::1":           "2001:db8::1",
	} {
		if got := siteOf(host); got != want {
			t.Errorf("siteOf(%s) = %s, want %s", host, got, want)
		}
	}
}

// Placeholders have the right form and differ.
func TestNewBrowserPlaceholder(t *testing.T) {
	seen := map[string]bool{}
	for range 200 {
		p := newBrowserPlaceholder()
		if !wire.IsBrowserPlaceholder(p) || seen[p] {
			t.Fatalf("placeholder %q", p)
		}
		seen[p] = true
	}
}

// The guard catches a placeholder split over two reads.
func TestBrowserGuardSplitRead(t *testing.T) {
	var b browserStore
	ph := "avs_" + strings.Repeat("Qw3", 10) + "ab"
	if err := b.setCookies(wire.BrowserCookies{Scope: brScope, Items: []wire.BrowserCookie{
		{Site: "example.com", Host: "example.com", Name: "sid", Placeholder: ph, Value: wire.NewSecret([]byte(realCookie))},
	}}); err != nil {
		t.Fatal(err)
	}
	r := io.MultiReader(strings.NewReader("x="+ph[:10]), strings.NewReader(ph[10:]+"&y=1"))
	g := &browserGuard{r: r, b: &b, site: "other.test"}
	if _, err := io.ReadAll(g); err != errBrowserPlaceholder {
		t.Fatalf("guard: %v", err)
	}
	g = &browserGuard{r: strings.NewReader("x=" + ph), b: &b, site: "example.com"}
	if _, err := io.ReadAll(g); err != nil {
		t.Fatalf("own site refused: %v", err)
	}
}

// Negative: a cookie that an answer sets is masked out of that
// same answer's body and WebSocket frames, and so is a held cookie of the
// host that the request did not carry.
func TestBrowserCookieSetInAnswerMaskedInBody(t *testing.T) {
	const realToken = "REALTOKEN-5e5510n-abcdef"
	up := siteUpstream()
	inner := up.answer
	up.answer = func(r *http.Request, body []byte) string {
		if r.URL.Path != "/api/login" && r.URL.Path != "/api/me" {
			return inner(r, body)
		}
		b := `{"token":"` + realToken + `","sid":"` + realCookie + `"}`
		sc := ""
		if r.URL.Path == "/api/login" {
			sc = "set-cookie: token=" + realToken + "; Path=/; Secure\r\n"
		}
		return "HTTP/1.1 200 OK\r\n" + sc + "content-type: application/json\r\ncontent-length: " +
			strconv.Itoa(len(b)) + "\r\n\r\n" + b
	}
	e := startBrowser(t, up)
	signIn(t, e)
	before := len(up.got())
	out := e.do(siteHeader(wwwHost, ruleSite), "POST /api/login HTTP/1.1\r\nhost: "+wwwHost+"\r\naccept-encoding: gzip\r\ncontent-length: 0\r\n\r\n")
	if status(t, out) != http.StatusOK || !strings.Contains(out, "token=avs_") {
		t.Fatalf("%q", out)
	}
	if !strings.Contains(up.got()[before:], "accept-encoding: identity") {
		t.Fatal("a request while the swap is on did not ask for no compression")
	}
	// The next answer repeats both held values without setting them.
	out = e.do(siteHeader(wwwHost, ruleSite), "GET /api/me HTTP/1.1\r\nhost: "+wwwHost+"\r\n\r\n")
	if status(t, out) != http.StatusOK {
		t.Fatalf("%q", out)
	}
	for _, a := range e.answers {
		if bytes.Contains(a, []byte(realToken)) {
			t.Fatalf("the new cookie reached the VM: %q", a)
		}
	}
	// the body holds the placeholders, not stars.
	body, _ := io.ReadAll(parseAnswer(t, out).Body)
	if !regexp.MustCompile(`^\{"token":"avs_[A-Za-z0-9]{32}","sid":"avs_[A-Za-z0-9]{32}"\}$`).Match(body) {
		t.Fatalf("body: %q", body)
	}
	e.checkNoReal(e.stop())
}

// Negative: masking a carried JWT does not harm a new JWT with
// the same long start, in its Set-Cookie line, in the store, or in the body.
func TestBrowserJWTSharedPrefixUnharmed(t *testing.T) {
	const (
		head = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9."
		jwtA = head + "eyJzdWIiOiJhIn0.AAAAAAAAAAAAAAAA"
		jwtB = head + "eyJzdWIiOiJiIn0.BBBBBBBBBBBBBBBB"
		jwtC = head + "eyJzdWIiOiJjIn0.CCCCCCCCCCCCCCCC"
	)
	up := siteUpstream()
	up.answer = func(r *http.Request, _ []byte) string {
		b := "other " + jwtC + " end"
		return "HTTP/1.1 200 OK\r\nset-cookie: jwt=" + jwtB + "; Path=/\r\ncontent-length: " + strconv.Itoa(len(b)) + "\r\n\r\n" + b
	}
	e := startBrowser(t, up)
	phA := "avs_" + strings.Repeat("Jw7a", 8)
	e.send(wire.BrowserCookies{Scope: "all", Items: []wire.BrowserCookie{{Site: "example.com", Host: wwwHost, Name: "jwt",
		Placeholder: phA, Value: wire.NewSecret([]byte(jwtA)), Attrs: "Path=/"}}})
	e.waitBrowser(func(b *browserStore) bool { return b.cookies[phA] != nil })
	out := e.do(siteHeader(wwwHost, ruleSite), "GET / HTTP/1.1\r\nhost: "+wwwHost+"\r\ncookie: jwt="+phA+"\r\n\r\n")
	resp := parseAnswer(t, out)
	if sc := resp.Header.Get("Set-Cookie"); sc != "jwt="+phA+"; Path=/" {
		t.Fatalf("set-cookie: %q", sc)
	}
	body, _ := io.ReadAll(resp.Body)
	if string(body) != "other "+jwtC+" end" {
		t.Fatalf("an unrelated JWT was harmed: %q", body)
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	s := e.seen()
	if len(s) != 1 || string(s[0].Value.Reveal()) != jwtB || s[0].Scope != "all" {
		t.Fatal("the new JWT was not stored whole")
	}
	for _, a := range e.answers {
		if bytes.Contains(a, []byte(jwtA)) || bytes.Contains(a, []byte(jwtB)) {
			t.Fatal("a real JWT reached the VM")
		}
	}
}

// A password the site echoes in an answer body becomes its fake,
// and the answer is sent with a new length.
func TestBrowserEchoedPasswordBecomesFake(t *testing.T) {
	up := siteUpstream()
	e := startBrowser(t, up)
	body := "pass=" + fakePassword
	out := e.do(siteHeader(wwwHost, ruleSite), "POST /echo HTTP/1.1\r\nhost: "+wwwHost+
		"\r\ncontent-type: application/x-www-form-urlencoded\r\ncontent-length: "+strconv.Itoa(len(body))+"\r\n\r\n"+body)
	got, _ := io.ReadAll(parseAnswer(t, out).Body)
	if string(got) != body+"||" {
		t.Fatalf("body: %q", got)
	}
	e.checkNoReal(e.stop())
}

// Negative: a cookie whose value holds a run secret is
// dropped and never held; a start of a run secret in another line's
// attributes does not let that line's real value through.
func TestBrowserRunSecretCookieNotHeld(t *testing.T) {
	up := &upstream{answer: func(*http.Request, []byte) string {
		return "HTTP/1.1 200 OK\r\nset-cookie: k=" + secretMarker + "; Path=/\r\n" +
			"set-cookie: sid=" + realCookie + "; Path=/" + secretMarker[:9] + "\r\ncontent-length: 0\r\n\r\n"
	}}
	e := startBrowser(t, up)
	out := e.do(siteHeader(wwwHost, ruleSite), "GET / HTTP/1.1\r\nhost: "+wwwHost+"\r\n\r\n")
	sc := parseAnswer(t, out).Header.Values("Set-Cookie")
	if len(sc) != 1 || !strings.HasPrefix(sc[0], "sid=avs_") {
		t.Fatalf("set-cookie: %q", sc)
	}
	e.srv.browser.mu.RLock()
	held := len(e.srv.browser.cookies)
	e.srv.browser.mu.RUnlock()
	e.checkNoReal(e.stop())
	if s := e.seen(); len(s) != 1 || s[0].Name != "sid" || held != 1 {
		t.Fatal("a run secret was held as a browser cookie, or the real cookie was not")
	}
}

// Negative: two held values that overlap in a body leave no
// byte of either: the longest match is replaced, the rest starred.
func TestBrowserOverlappingValuesMasked(t *testing.T) {
	const (
		valA = "COOKIEA-0123456789abcdef"
		valB = "89abcdef-COOKIEB-tail"
	)
	up := &upstream{answer: func(*http.Request, []byte) string {
		b := "x " + valA + valB[8:] + " y"
		return "HTTP/1.1 200 OK\r\ncontent-length: " + strconv.Itoa(len(b)) + "\r\n\r\n" + b
	}}
	e := startBrowser(t, up)
	phA, phB := "avs_"+strings.Repeat("Ov1a", 8), "avs_"+strings.Repeat("Ov2b", 8)
	e.send(wire.BrowserCookies{Scope: brScope, Items: []wire.BrowserCookie{
		{Site: "example.com", Host: wwwHost, Name: "a", Placeholder: phA, Value: wire.NewSecret([]byte(valA))},
		{Site: "example.com", Host: wwwHost, Name: "b", Placeholder: phB, Value: wire.NewSecret([]byte(valB))},
	}})
	e.waitBrowser(func(b *browserStore) bool { return len(b.cookies) == 2 })
	out := e.do(siteHeader(wwwHost, ruleSite), "GET / HTTP/1.1\r\nhost: "+wwwHost+"\r\n\r\n")
	body, _ := io.ReadAll(parseAnswer(t, out).Body)
	if string(body) != "x "+phA+strings.Repeat("*", len(valB)-8)+" y" {
		t.Fatalf("body: %q", body)
	}
	_ = e.stop()
}

// Negative: while the answer may be rewritten, the request asks
// for the whole answer, a partial answer is refused and traced, and digest
// fields are removed and a strong ETag weakened.
func TestBrowserRangeAndDigests(t *testing.T) {
	up := &upstream{answer: func(r *http.Request, _ []byte) string {
		if r.URL.Path == "/part" {
			return "HTTP/1.1 206 Partial Content\r\ncontent-range: bytes 0-1/10\r\ncontent-length: 2\r\n\r\nab"
		}
		return "HTTP/1.1 200 OK\r\netag: \"v1\"\r\ndigest: sha-256=x\r\nrepr-digest: sha-256=:x:\r\ncontent-digest: sha-256=:x:\r\n" +
			"content-md5: eA==\r\ncontent-length: 2\r\n\r\nok"
	}}
	e := startBrowser(t, up)
	e.send(wire.BrowserCookies{Scope: brScope, Items: []wire.BrowserCookie{
		{Site: "example.com", Host: wwwHost, Name: "a", Placeholder: "avs_" + strings.Repeat("Rg1a", 8), Value: wire.NewSecret([]byte(realCookie))},
	}})
	e.waitBrowser(func(b *browserStore) bool { return len(b.cookies) == 1 })
	out := e.do(siteHeader(wwwHost, ruleSite), "GET / HTTP/1.1\r\nhost: "+wwwHost+"\r\nrange: bytes=0-1\r\nif-range: \"v1\"\r\n\r\n")
	resp := parseAnswer(t, out)
	if strings.Contains(up.got(), "range:") {
		t.Fatalf("range reached upstream: %q", up.got())
	}
	for _, f := range []string{"Digest", "Repr-Digest", "Content-Digest", "Content-Md5"} {
		if resp.Header.Get(f) != "" {
			t.Errorf("%s kept", f)
		}
	}
	if resp.Header.Get("Etag") != `W/"v1"` {
		t.Errorf("etag: %q", resp.Header.Get("Etag"))
	}
	if out := e.do(siteHeader(wwwHost, ruleSite), "GET /part HTTP/1.1\r\nhost: "+wwwHost+"\r\n\r\n"); status(t, out) != http.StatusBadGateway {
		t.Fatalf("206: %q", out)
	}
	_ = e.stop()
	traced := false
	for _, c := range e.connections() {
		traced = traced || c.Reason == ReasonBrowserRange
	}
	if !traced {
		t.Fatal("the refused partial answer is not traced")
	}
}

// A browser value split over reads of any size becomes its
// placeholder whole; a cut-off start at the end is starred.
func TestMaskReaderReplacesBrowserValue(t *testing.T) {
	ph := "avs_" + strings.Repeat("Rp1x", 8)
	for _, size := range []int{1, 2, 3, 7, 64} {
		m := &mask{}
		m.addBrowser([]realPair{{real: realCookie, held: ph}})
		in := "a " + realCookie + " b " + jsonString(realCookie, false) + realCookie + " c " + realCookie[:9]
		got := readMasked(t, &chunkReader{s: in, n: size}, m)
		want := "a " + ph + " b " + ph + ph + " c " + strings.Repeat("*", 9)
		if string(got) != want {
			t.Fatalf("size %d: %q", size, got)
		}
	}
}

type chunkReader struct {
	s string
	n int
}

func (c *chunkReader) Read(p []byte) (int, error) {
	if c.s == "" {
		return 0, io.EOF
	}
	k := copy(p[:min(len(p), c.n)], c.s)
	c.s = c.s[k:]
	return k, nil
}
