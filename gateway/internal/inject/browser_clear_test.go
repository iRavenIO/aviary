package inject

import (
	"net/http"
	"strconv"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// Negative: once aviaryd clears the run's scope, a request
// that still carries the cookie placeholder or the password fake goes out
// with them unchanged; no real value reaches the site. Before the clear the
// same request is swapped, so the test fails when the clear does nothing.
func TestBrowserClearScopeStopsSwap(t *testing.T) {
	up := siteUpstream()
	e := startBrowser(t, up)
	ph := signIn(t, e)
	body := "pass=" + fakePassword
	send := func() string {
		before := len(up.got())
		raw := "POST /login2 HTTP/1.1\r\nhost: " + wwwHost + "\r\ncookie: sid=" + ph +
			"\r\ncontent-type: text/plain\r\ncontent-length: " + strconv.Itoa(len(body)) + "\r\n\r\n" + body
		if out := e.do(siteHeader(wwwHost, ruleSite), raw); status(t, out) != http.StatusOK {
			t.Fatalf("request: %q", out)
		}
		return up.got()[before:]
	}
	if got := send(); !strings.Contains(got, realCookie) || !strings.Contains(got, "REALPW") {
		t.Fatalf("no swap before the clear: %q", got)
	}

	// A clear of another scope, or of another site, drops nothing.
	e.send(wire.ClearBrowserScope{Scope: "all"})
	e.send(wire.ClearBrowserScope{Scope: brScope, Sites: []string{"example.org"}})
	if got := send(); !strings.Contains(got, realCookie) || !strings.Contains(got, "REALPW") {
		t.Fatalf("a clear of another scope or site dropped a sign-in: %q", got)
	}

	e.send(wire.ClearBrowserScope{Scope: brScope, Sites: []string{wwwHost}})
	e.waitBrowser(func(b *browserStore) bool { return len(b.cookies) == 0 && len(b.fakes) == 0 })
	got := send()
	if strings.Contains(got, realCookie) || strings.Contains(got, "REALPW") {
		t.Fatalf("a real value went out after the clear: %q", got)
	}
	if !strings.Contains(got, "sid="+ph) || !strings.HasSuffix(got, body) {
		t.Fatalf("the placeholder or fake changed after the clear: %q", got)
	}
	e.srv.browser.mu.RLock()
	on := e.srv.browser.runScope == brScope
	e.srv.browser.mu.RUnlock()
	if !on {
		t.Fatal("the clear switched the swap off")
	}
	e.checkNoReal(e.stop())
}

// A clear with no sites drops every cookie and fake of the scope only.
func TestBrowserClearWholeScope(t *testing.T) {
	b := &browserStore{}
	b.init()
	b.runScope = "all"
	if err := b.setSecret(wire.SetBrowserSecret{Scope: "all", Site: "a.example.com", Fake: fakePassword, Secret: wire.NewSecret([]byte(realPassword))}); err != nil {
		t.Fatal(err)
	}
	if err := b.setSecret(wire.SetBrowserSecret{Scope: "run-2", Site: "example.org", Fake: fakePassword, Secret: wire.NewSecret([]byte(realPassword))}); err != nil {
		t.Fatal(err)
	}
	if _, rec, _ := b.setCookie("sid=s3cr3t-session-value; Path=/", "a.example.com"); rec == nil {
		t.Fatal("no cookie")
	}
	if err := b.clearScope(wire.ClearBrowserScope{Scope: "all"}); err != nil {
		t.Fatal(err)
	}
	if len(b.cookies) != 0 || len(b.fakes["example.com"]) != 0 || len(b.fakes["example.org"]) != 1 {
		t.Fatalf("cookies %d, fakes %v", len(b.cookies), len(b.fakes))
	}
}
