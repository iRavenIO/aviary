package proxy

import (
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// What npm asks for a scoped package reaches the next hop
// with its bytes unchanged, and the record shows the encoding.
func TestEncodedSlashForwardedAsSent(t *testing.T) {
	for name, start := range map[string]*wire.Start{
		"open":      openStart(nil, nil),
		"allowlist": allowlist(rule("npm", "registry.npmjs.org")),
	} {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t, start)
			resp, _, _ := h.call("registry.npmjs.org",
				"GET /@jest%2fcore HTTP/1.1\r\nHost: registry.npmjs.org\r\nConnection: close\r\n\r\n")
			if resp.StatusCode != 200 {
				t.Fatalf("status %d", resp.StatusCode)
			}
			reqs := h.inj.requests()
			if len(reqs) != 1 || reqs[0].req.RequestURI != "/@jest%2fcore" {
				t.Fatalf("forwarded %+v", reqs)
			}
			h.stop()
			ex := h.exchanges()
			if len(ex) != 1 || ex[0].Path != "/@jest%2Fcore" || ex[0].Decision != wire.DecisionAllowed {
				t.Fatalf("records %+v", ex)
			}
		})
	}
}

// A path the rule does not cover in both readings never leaves the proxy.
func TestEncodedSlashOutsideRuleNotForwarded(t *testing.T) {
	r := rule("pub", "e.example.com")
	r.Paths = []string{"/public/*"}
	for _, target := range []string{
		"/public/x%2fadmin", "/public%2fx", "/public/x%2f..%2f..%2fadmin", "/public/x%2F..%2fy",
		"/public/x%252fadmin", "/public/x%5cadmin", "/public/x%5Cadmin",
	} {
		h := newHarness(t, allowlist(r))
		resp, _, _ := h.call("e.example.com",
			"GET "+target+" HTTP/1.1\r\nHost: e.example.com\r\nConnection: close\r\n\r\n")
		if resp.StatusCode != 400 && resp.StatusCode != 403 {
			t.Errorf("%s: status %d", target, resp.StatusCode)
		}
		if reqs := h.inj.requests(); len(reqs) != 0 {
			t.Errorf("%s was forwarded: %s", target, strings.TrimSpace(reqs[0].req.RequestURI))
		}
		h.stop()
	}
}
