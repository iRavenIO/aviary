package inject

import (
	"encoding/base64"
	"io"
	"net/http"
	"strconv"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// The HTTP Basic sign-in. The VM sends base64 of user:fake; the
// gateway swaps it for user:real on https to the bound site only, and the
// answer never carries the real value in any form.

const (
	basicUser = "kim"
	// basicFake is the sign-in fake of realPassword (shape).
	basicFake = `xy.~z-_.5QWERTY`
)

// startBasic is startBrowser plus a sign-in fake for basicUser.
func startBasic(t *testing.T, up *upstream) *env {
	t.Helper()
	e := startBrowser(t, up)
	e.send(wire.SetBrowserSecret{Scope: brScope, Site: "www.example.com", Fake: basicFake, Secret: wire.NewSecret([]byte(realPassword)), User: basicUser, Basic: true})
	e.waitBrowser(func(b *browserStore) bool { return len(b.fakes["example.com"]) == 2 })
	return e
}

func basicOf(user, pass string) string {
	return "Basic " + base64.StdEncoding.EncodeToString([]byte(user+":"+pass))
}

// basicRealForms are the real pair's forms that must never reach the VM.
func basicRealForms() []string {
	pair := basicUser + ":" + realPassword
	out := []string{pair}
	for _, enc := range base64Encoders {
		out = append(out, enc(pair))
	}
	return out
}

func checkNoBasicReal(t *testing.T, e *env) {
	t.Helper()
	for _, sec := range basicRealForms() {
		if strings.Contains(string(e.logs.Bytes()), sec) {
			t.Errorf("the real basic pair is in the log")
		}
		for _, a := range e.answers {
			if strings.Contains(string(a), sec) {
				t.Errorf("the real basic pair is in an answer to the VM: %q", a[:min(len(a), 300)])
			}
		}
	}
}

func TestBrowserBasicSwapBoundSite(t *testing.T) {
	up := siteUpstream()
	e := startBasic(t, up)
	before := len(up.got())
	out := e.do(siteHeader(wwwHost, ruleSite), "GET /echo-auth HTTP/1.1\r\nhost: "+wwwHost+
		"\r\nauthorization: "+basicOf(basicUser, basicFake)+"\r\n\r\n")
	resp := parseAnswer(t, out)
	body, _ := io.ReadAll(resp.Body)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("%q", out)
	}
	if got := up.got()[before:]; !strings.Contains(got, "authorization: "+basicOf(basicUser, realPassword)+"\r\n") {
		t.Fatalf("upstream did not get the real pair: %q", got)
	}
	// The echo is masked back to the fake, in the field and in the body,
	// raw and decoded.
	want := basicOf(basicUser, basicFake) + "|" + basicUser + ":" + basicFake
	if string(body) != want || resp.Header.Get("X-Echo") != basicOf(basicUser, basicFake) {
		t.Errorf("answer not masked to the fake: %q / %q", body, resp.Header.Get("X-Echo"))
	}
	checkNoBasicReal(t, e)
	e.checkNoReal(e.stop())
}

// Negative: a fake of example.com in Basic to another site, or a look-alike
// host, goes out unchanged (it is only a random string there).
func TestBrowserBasicOtherSiteUnchanged(t *testing.T) {
	up := siteUpstream()
	e := startBasic(t, up)
	for _, c := range []struct{ host, rule string }{{otherHost, ruleOther}, {lookAlike, ruleEvil}} {
		before := len(up.got())
		out := e.do(siteHeader(c.host, c.rule), "GET /echo-auth HTTP/1.1\r\nhost: "+c.host+
			"\r\nauthorization: "+basicOf(basicUser, basicFake)+"\r\n\r\n")
		if status(t, out) != http.StatusOK {
			t.Fatalf("%s: %q", c.host, out)
		}
		if got := up.got()[before:]; !strings.Contains(got, basicOf(basicUser, basicFake)) || strings.Contains(got, "REALPW") {
			t.Errorf("%s got %q", c.host, got)
		}
	}
	checkNoBasicReal(t, e)
	e.checkNoReal(e.stop())
}

// Negative: on plain http the Basic fake is not swapped, and the skip is
// traced.
func TestBrowserBasicPlainHTTPNotSwapped(t *testing.T) {
	up := siteUpstream()
	e := startBasic(t, up)
	up.mu.Lock()
	up.cert = nil
	up.mu.Unlock()
	before := len(up.got())
	out := e.do(header("http", wwwHost, 80, ruleSite, ""), "GET /echo-auth HTTP/1.1\r\nhost: "+wwwHost+
		"\r\nauthorization: "+basicOf(basicUser, basicFake)+"\r\n\r\n")
	if status(t, out) != http.StatusOK {
		t.Fatalf("%q", out)
	}
	if got := up.got()[before:]; !strings.Contains(got, basicOf(basicUser, basicFake)) || strings.Contains(got, basicOf(basicUser, realPassword)) {
		t.Fatalf("plain http carried the real pair: %q", got)
	}
	traced := false
	for _, c := range e.connections() {
		traced = traced || c.Reason == ReasonBrowserPlainHTTP
	}
	if !traced {
		t.Error("the skipped Basic swap on plain http is not traced")
	}
	checkNoBasicReal(t, e)
	e.checkNoReal(e.stop())
}

// Negative: only a whole fake as the password is swapped; a fake inside a
// longer password, as the user name, or a value that is not Basic passes
// unchanged.
func TestBrowserBasicOnlyWholeFake(t *testing.T) {
	up := siteUpstream()
	e := startBasic(t, up)
	for _, v := range []string{
		basicOf(basicUser, basicFake+"x"),
		basicOf(basicFake, "pw"),
		"Bearer " + basicFake,
		"Basic not*base64",
	} {
		before := len(up.got())
		out := e.do(siteHeader(wwwHost, ruleSite), "GET / HTTP/1.1\r\nhost: "+wwwHost+"\r\nauthorization: "+v+"\r\n\r\n")
		if status(t, out) != http.StatusOK {
			t.Fatalf("%q: %q", v, out)
		}
		if got := up.got()[before:]; !strings.Contains(got, "authorization: "+v+"\r\n") || strings.Contains(got, "REALPW") {
			t.Errorf("%q changed: %q", v, got)
		}
	}
	e.checkNoReal(e.stop())
}

// swapBasic on its own: case of the scheme, carried forms.
func TestSwapBasicUnit(t *testing.T) {
	var b browserStore
	b.init()
	b.fakes["example.com"] = []browserFake{{fake: basicFake, secret: []byte(realPassword), user: "u", basic: true}}
	var carried []realPair
	got, own := b.swapBasic("basic "+base64.StdEncoding.EncodeToString([]byte("u:"+basicFake)), "example.com", &carried)
	if !own || got != "basic "+base64.StdEncoding.EncodeToString([]byte("u:"+realPassword)) {
		t.Fatalf("got %q %v", got, own)
	}
	found := false
	for _, p := range carried {
		found = found || p.real == base64.StdEncoding.EncodeToString([]byte("u:"+realPassword))
	}
	if !found {
		t.Error("the base64 pair is not carried for the mask")
	}
	if _, own := b.swapBasic(basicOf("u", basicFake), "other.test", &carried); own {
		t.Error("swapped for a site without the fake")
	}
}

// Negative: a sign-in fake under a user other than the one
// the person typed, or with no user, goes out unchanged, and the skip is
// traced. A form fake in Basic is never swapped either.
func TestBrowserBasicOtherUserNotSwapped(t *testing.T) {
	up := siteUpstream()
	e := startBasic(t, up)
	for _, v := range []string{basicOf("admin", basicFake), basicOf("", basicFake), basicOf(basicUser, fakePassword)} {
		before := len(up.got())
		out := e.do(siteHeader(wwwHost, ruleSite), "GET / HTTP/1.1\r\nhost: "+wwwHost+"\r\nauthorization: "+v+"\r\n\r\n")
		if status(t, out) != http.StatusOK {
			t.Fatalf("%q: %q", v, out)
		}
		if got := up.got()[before:]; !strings.Contains(got, "authorization: "+v+"\r\n") || strings.Contains(got, "REALPW") {
			t.Errorf("%q changed: %q", v, got)
		}
	}
	traced := 0
	for _, c := range e.connections() {
		if c.Reason == ReasonBrowserBasicUser {
			traced++
		}
	}
	if traced < 3 {
		t.Errorf("a Basic fake under another user is not traced (%d)", traced)
	}
	checkNoBasicReal(t, e)
	e.checkNoReal(e.stop())
}

// Negative: a sign-in fake in a form body is not swapped.
func TestBrowserBasicFakeNotInBody(t *testing.T) {
	up := siteUpstream()
	e := startBasic(t, up)
	before := len(up.got())
	body := "pw=" + basicFake
	out := e.do(siteHeader(wwwHost, ruleSite), "POST /echo HTTP/1.1\r\nhost: "+wwwHost+
		"\r\ncontent-type: application/x-www-form-urlencoded\r\ncontent-length: "+strconv.Itoa(len(body))+"\r\n\r\n"+body)
	if status(t, out) != http.StatusOK {
		t.Fatalf("%q", out)
	}
	if got := up.got()[before:]; !strings.Contains(got, body) || strings.Contains(got, "REALPW") {
		t.Errorf("the sign-in fake was swapped in a body: %q", got)
	}
	e.checkNoReal(e.stop())
}

// Negative: a later answer of the bound site that echoes a
// stored Authorization header, with no swap in its own request, is masked
// for the pair and its base64 forms, in a header and in the body.
func TestBrowserBasicStoredEchoMasked(t *testing.T) {
	pair := basicUser + ":" + realPassword
	enc := base64.StdEncoding.EncodeToString([]byte(pair))
	b := "log: Basic " + enc + " | " + pair
	up := &upstream{answer: func(*http.Request, []byte) string {
		return "HTTP/1.1 200 OK\r\nx-last-auth: Basic " + enc + "\r\ncontent-type: text/plain\r\ncontent-length: " +
			strconv.Itoa(len(b)) + "\r\n\r\n" + b
	}}
	e := startBasic(t, up)
	out := e.do(siteHeader(wwwHost, ruleSite), "GET /log HTTP/1.1\r\nhost: "+wwwHost+"\r\n\r\n")
	resp := parseAnswer(t, out)
	got, _ := io.ReadAll(resp.Body)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("%q", out)
	}
	held := base64.StdEncoding.EncodeToString([]byte(basicUser + ":" + basicFake))
	if resp.Header.Get("X-Last-Auth") != "Basic "+held || !strings.Contains(string(got), held) {
		t.Errorf("echo not masked to the fake: %q / %q", got, resp.Header.Get("X-Last-Auth"))
	}
	checkNoBasicReal(t, e)
	e.checkNoReal(e.stop())
}

// A secret set for a subdomain binds to the eTLD+1,
// so a sibling subdomain is swapped; under a private suffix (github.io) a
// sibling is another site and is not.
func TestBrowserSecretSiteBinding(t *testing.T) {
	var b browserStore
	for _, host := range []string{"login.example.com", "a.github.io"} {
		if err := b.setSecret(wire.SetBrowserSecret{Scope: brScope, Site: host, Fake: basicFake, Secret: wire.NewSecret([]byte(realPassword)), User: "u", Basic: true}); err != nil {
			t.Fatal(err)
		}
	}
	if len(b.fakes["example.com"]) != 1 || len(b.fakes["a.github.io"]) != 1 || len(b.fakes["github.io"]) != 0 {
		t.Fatalf("bound to the wrong sites: %v", len(b.fakes))
	}
	for _, c := range []struct {
		host string
		swap bool
	}{{"www.example.com", true}, {"example.com", true}, {"a.github.io", true}, {"b.github.io", false}, {"github.io", false}} {
		var carried []realPair
		_, own := b.swapBasic(basicOf("u", basicFake), siteOf(c.host), &carried)
		if own != c.swap {
			t.Errorf("%s: swapped %v, want %v", c.host, own, c.swap)
		}
	}
}

// Negative: the frame refuses a user on a form fake, and a user with a colon.
func TestSetBrowserSecretUserChecks(t *testing.T) {
	var b browserStore
	for _, m := range []wire.SetBrowserSecret{
		{Scope: brScope, Site: "example.com", Fake: basicFake, Secret: wire.NewSecret([]byte(realPassword)), User: "u"},
		{Scope: brScope, Site: "example.com", Fake: basicFake, Secret: wire.NewSecret([]byte(realPassword)), User: "a:b", Basic: true},
	} {
		err := b.setSecret(m)
		if err == nil {
			t.Errorf("user %q basic %v taken", m.User, m.Basic)
		} else if strings.Contains(err.Error(), realPassword) || strings.Contains(err.Error(), basicFake) {
			t.Error("the error names a value")
		}
	}
}
