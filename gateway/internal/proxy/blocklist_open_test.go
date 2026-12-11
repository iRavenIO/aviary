package proxy

import (
	"bufio"
	"net/http"
	"strings"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// Next version plan, stage D, task D1: av-proxy and the block list in mode
// open, on plain http, on https through the run CA, and on the bypass path
// (run.network.tlsPassthrough).

func openStart(deny []string, bypass []string, rules ...wire.Rule) *wire.Start {
	return &wire.Start{Mode: wire.ModeOpen, Policy: wire.Policy{Rules: rules, Deny: deny, Bypass: bypass}}
}

var openDeny = []string{"tracker.example.com", "*.ads.example.net"}

func TestOpenDenyListedHostRefusedOverHTTP(t *testing.T) {
	h := newHarness(t, openStart(openDeny, nil))
	for _, host := range []string{"tracker.example.com", "cdn.tracker.example.com", "x.ads.example.net", "a.b.ads.example.net"} {
		if got := h.status(host); got != http.StatusForbidden {
			t.Fatalf("open mode, %s: %d, want 403", host, got)
		}
	}
	if got := h.status("docs.example.com"); got != http.StatusOK {
		t.Fatalf("open mode, a host on no list: %d, want 200", got)
	}
	for _, s := range h.inj.requests() {
		if s.req == nil {
			continue
		}
		if host := s.req.Host; host != "docs.example.com" {
			t.Fatalf("a deny-listed host reached av-injector: %q", host)
		}
	}
	for _, ex := range h.exchanges() {
		if ex.Host != "docs.example.com" && !strings.Contains(ex.Reason, "always-blocked") {
			t.Fatalf("record for %s: %+v", ex.Host, ex)
		}
	}
}

// Over https the guest talks TLS to av-proxy (run CA); the request inside is
// refused all the same.
func TestOpenDenyListedHostRefusedOverHTTPS(t *testing.T) {
	h := newHarness(t, openStart(openDeny, nil))
	for _, host := range []string{"tracker.example.com", "x.ads.example.net"} {
		c, id := h.dial(host, 443)
		tc, err := h.tlsClient(c, host)
		if err != nil {
			// A refusal before the handshake is a refusal too; the record
			// below must still say so.
			t.Logf("https %s: handshake refused: %v", host, err)
		} else {
			resp := roundTrip(t, tc, bufio.NewReader(tc), get(host))
			if resp.StatusCode != http.StatusForbidden {
				t.Fatalf("https %s: %d, want 403", host, resp.StatusCode)
			}
			_ = tc.Close()
		}
		h.connectionRecord(id)
	}
	if n := len(h.inj.requests()); n != 0 {
		t.Fatalf("av-injector got %d requests for deny-listed hosts", n)
	}
}

// With TLS passthrough on, a deny-listed host on the bypass list is refused
// before a byte goes to av-injector; a host on the bypass list and on no
// block list is relayed.
func TestOpenDenyListedHostRefusedOnBypassPath(t *testing.T) {
	bypass := []string{"*.example.com", "*.example.net"}
	for _, host := range []string{"tracker.example.com", "cdn.tracker.example.com", "x.ads.example.net"} {
		hello := realHello(t, host)
		h := newHarness(t, openStart(openDeny, bypass))
		h.inj.bypass = (&relayInjector{want: len(hello)}).serve("ok")
		guest, id := h.dial(host, 443)
		writeSlowly(guest, hello)
		rec := h.connectionRecord(id)
		if rec.Status != wire.StatusBlocked || rec.Visibility != wire.VisibilityBlocked {
			t.Fatalf("bypass %s: record %+v", host, rec)
		}
		mustContain(t, rec.Reason, ReasonBypassRefused, "always-blocked")
		if heads := bypassHeads(h); len(heads) != 0 {
			t.Fatalf("bypass %s: av-injector got %d bypass streams", host, len(heads))
		}
	}

	// Control: a bypass host on no block list is relayed in open mode.
	host := "docs.example.com"
	hello := realHello(t, host)
	h := newHarness(t, openStart(openDeny, bypass))
	h.inj.bypass = (&relayInjector{want: len(hello)}).serve("ok")
	guest, _ := h.dial(host, 443)
	writeSlowly(guest, hello)
	_ = guest.SetReadDeadline(time.Now().Add(10 * time.Second))
	buf := make([]byte, 2)
	if _, err := guest.Read(buf); err != nil || string(buf) != "ok" {
		t.Fatalf("bypass control: read %q, %v", buf, err)
	}
}

// BypassRefusal, the function the bypass path calls, in open mode.
func TestOpenBypassRefusalHonoursDeny(t *testing.T) {
	p := openStart(openDeny, []string{"*.example.com"})
	pol, err := policyFromStart(*p)
	if err != nil {
		t.Fatal(err)
	}
	for _, host := range []string{"tracker.example.com", "x.ads.example.net", "localhost", "10.0.0.1"} {
		if r := BypassRefusal(*pol, host); r == "" {
			t.Fatalf("BypassRefusal(%s) in open mode let it through", host)
		}
	}
	if r := BypassRefusal(*pol, "docs.example.com"); r != "" {
		t.Fatalf("BypassRefusal(docs.example.com): %q", r)
	}
}

// A blocked address is refused in open mode.
func TestOpenBlockedAddressRefused(t *testing.T) {
	h := newHarness(t, openStart(nil, nil))
	for _, host := range []string{"10.0.0.1", "127.0.0.1", "169.254.169.254", "192.168.1.1"} {
		if got := h.status(host); got != http.StatusForbidden {
			t.Fatalf("open mode, %s: %d, want 403", host, got)
		}
	}
	if n := len(h.inj.requests()); n != 0 {
		t.Fatalf("av-injector got %d requests for blocked addresses", n)
	}
}

// A placeholder sent to a host other than its credential rule's is refused
// with ReasonPlaceholder in open mode, where the other host is otherwise
// allowed.
func TestOpenPlaceholderToOtherHostRefused(t *testing.T) {
	h := newHarness(t, openStart(nil, nil, modelRule()))
	c, id := h.dial("docs.example.com", 80)
	raw := "GET / HTTP/1.1\r\nHost: docs.example.com\r\nAuthorization: Bearer " + placeholder + "\r\n\r\n"
	resp := roundTrip(t, c, bufio.NewReader(c), raw)
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("status %d, want 403", resp.StatusCode)
	}
	h.connectionRecord(id)
	found := false
	for _, ex := range h.exchanges() {
		if ex.Host == "docs.example.com" && ex.Reason == ReasonPlaceholder {
			found = true
		}
	}
	if !found {
		t.Fatalf("no exchange record with reason %q: %+v", ReasonPlaceholder, h.exchanges())
	}
	al := h.alerts()
	if len(al) != 1 || al[0].Kind != wire.AlertPlaceholderMisuse {
		t.Fatalf("alerts %+v", al)
	}
	for _, s := range h.inj.requests() {
		if s.req != nil && strings.Contains(s.req.Header.Get("Authorization"), placeholder) {
			t.Fatal("the placeholder reached av-injector")
		}
	}
}
