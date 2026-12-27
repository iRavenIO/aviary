package proxy

import (
	"testing"

	"github.com/iRavenIO/aviary/gateway/internal/anthropic"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// The four endpoints of the anthropic slot as the daemon sends them in
// every mode: the two schema
// rules and the two start-up reads, GET only, no body, no schema.
const (
	anthropicSettings     = "/api/claude_code/settings"
	anthropicPolicyLimits = "/api/claude_code/policy_limits"
	anthropicHead         = "X-Api-Key: " + placeholder + "\r\n"
	// A Claude subscription token rides in authorization.
	anthropicBearer = "Authorization: Bearer " + placeholder + "\r\n"
)

func anthropicStart(mode string) *wire.Start {
	m := schemaRule("anthropic-messages", "api.anthropic.com", anthropic.Schema, "POST", "/v1/messages")
	m.Port, m.Credential, m.MaxRequestBytes = 443, "anthropic", 33554432
	c := schemaRule("anthropic-count-tokens", "api.anthropic.com", "anthropic-count-tokens", "POST", "/v1/messages/count_tokens")
	c.Port, c.Credential, c.MaxRequestBytes = 443, "anthropic", 33554432
	s := rule("anthropic-settings", "api.anthropic.com")
	s.Port, s.Methods, s.Paths, s.Credential, s.MaxRequestBytes = 443, []string{"GET"}, []string{anthropicSettings}, "anthropic", 0
	l := s
	l.ID, l.Name, l.Paths = "anthropic-policy-limits", "anthropic-policy-limits", []string{anthropicPolicyLimits}
	st := allowlist(m, c, s, l)
	st.Mode = mode
	return st
}

func anthropicGet(path, extra string) string {
	return "GET " + path + " HTTP/1.1\r\nHost: api.anthropic.com\r\n" + extra + "\r\n"
}

var anthropicModes = []string{wire.ModeAllowlist, wire.ModeOpen}

// In both modes the two reads reach the injector with the anthropic slot,
// with the API key or the subscription token, and are not decoded.
func TestAnthropicReadsAreForwarded(t *testing.T) {
	for _, mode := range anthropicModes {
		for _, head := range []string{anthropicHead, anthropicBearer} {
			for path, id := range map[string]string{anthropicSettings: "anthropic-settings", anthropicPolicyLimits: "anthropic-policy-limits"} {
				t.Run(mode+" "+id, func(t *testing.T) {
					h := newHarness(t, anthropicStart(mode))
					h.script(rawAnswer("200 OK", "Content-Type: application/json\r\n", []byte(`{}`)))
					resp, _, _ := h.call("api.anthropic.com", anthropicGet(path, head))
					if resp.StatusCode != 200 {
						t.Fatalf("status %d", resp.StatusCode)
					}
					reqs := h.inj.requests()
					if len(reqs) != 1 || reqs[0].head.RuleID != id || reqs[0].head.Slot != "anthropic" {
						t.Fatalf("injector requests %+v", reqs)
					}
					if n := len(h.events()); n != 0 {
						t.Errorf("the read was decoded: %d events", n)
					}
				})
			}
		}
	}
}

// Security: open mode keeps the messages rule exact. A
// checked messages call reaches the injector with the slot.
func TestAnthropicMessagesInjectedInOpenMode(t *testing.T) {
	h := newHarness(t, anthropicStart(wire.ModeOpen))
	h.script(rawAnswer("200 OK", "Content-Type: application/json\r\n", []byte(`{}`)))
	resp, _ := modelRequest(t, h, validMessages, anthropicHead)
	if resp.StatusCode != 200 {
		t.Fatalf("status %d", resp.StatusCode)
	}
	reqs := h.inj.requests()
	if len(reqs) != 1 || reqs[0].head.RuleID != "anthropic-messages" || reqs[0].head.Slot != "anthropic" {
		t.Fatalf("injector requests %+v", reqs)
	}
}

// Security: in both modes the person's key
// or subscription token goes on none of these. A POST to the two reads, a
// GET with a body (sized or chunked), another /api/ path, another method or
// path of api.anthropic.com, and every look-alike path are blocked before
// the injector.
func TestAnthropicReadsNearMissesBlocked(t *testing.T) {
	for _, mode := range anthropicModes {
		for _, head := range []string{anthropicHead, anthropicBearer} {
			for name, raw := range map[string]string{
				"POST settings":      post("api.anthropic.com", anthropicSettings, head, []byte("{}")),
				"POST policy limits": post("api.anthropic.com", anthropicPolicyLimits, head, []byte("{}")),
				"GET with a body":    anthropicGet(anthropicSettings, head+"Content-Length: 2\r\n") + "{}",
				"GET chunked body":   anthropicGet(anthropicPolicyLimits, head+"Transfer-Encoding: chunked\r\n") + "2\r\n{}\r\n0\r\n\r\n",
				"HEAD settings":      "HEAD " + anthropicSettings + " HTTP/1.1\r\nHost: api.anthropic.com\r\n" + head + "\r\n",
				"other api path":     anthropicGet("/api/oauth/profile", head),
				"other claude path":  anthropicGet("/api/claude_code/metrics", head),
				"settings sub path":  anthropicGet(anthropicSettings+"/x", head),
				"settings longer":    anthropicGet(anthropicSettings+"X", head),
				"trailing slash":     anthropicGet(anthropicSettings+"/", head),
				"segment case":       anthropicGet("/api/claude_code/Settings", head),
				"encoded slash":      anthropicGet("/api/claude_code%2Fsettings", head),
				"dot segments":       anthropicGet("/api/claude_code/settings/../../oauth/profile", head),
				"GET messages":       anthropicGet("/v1/messages", head),
				"GET models":         anthropicGet("/v1/models", head),
				"GET files":          anthropicGet("/v1/files", head),
				"POST files":         post("api.anthropic.com", "/v1/files", head, []byte("{}")),
				"POST batches":       post("api.anthropic.com", "/v1/messages/batches", head, []byte("{}")),
			} {
				t.Run(mode+" "+name, func(t *testing.T) {
					h := newHarness(t, anthropicStart(mode))
					resp, _, _ := h.call("api.anthropic.com", raw)
					if resp.StatusCode < 400 {
						t.Fatalf("status %d, want blocked", resp.StatusCode)
					}
					if n := len(h.inj.requests()); n != 0 {
						t.Fatalf("%d requests reached the injector", n)
					}
				})
			}
		}
	}
}

// A query string is no part of the match (as for the
// ChatGPT reads): the read still goes to the injector with the slot.
func TestAnthropicReadsQueryIgnored(t *testing.T) {
	h := newHarness(t, anthropicStart(wire.ModeAllowlist))
	h.script(rawAnswer("200 OK", "Content-Type: application/json\r\n", []byte(`{}`)))
	resp, _, _ := h.call("api.anthropic.com", anthropicGet(anthropicSettings+"?x=1", anthropicHead))
	if resp.StatusCode != 200 || len(h.inj.requests()) != 1 {
		t.Fatalf("status %d, %d injector requests", resp.StatusCode, len(h.inj.requests()))
	}
}
