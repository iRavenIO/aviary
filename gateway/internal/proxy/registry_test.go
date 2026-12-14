package proxy

import (
	"bufio"
	"errors"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/policy"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// Task K2: the VM reaches the Mac registry cache by registry.aviary.internal
// on port 80, only while the run's policy allows the registry itself.

const testRegistryPort = 5123

func registryGet(path string) string {
	return "GET " + path + " HTTP/1.1\r\nHost: " + policy.RegistryName + "\r\n\r\n"
}

// toRegistry sends raw on a new stream to the registry name and returns the
// status and the body, or 0 when the stream closed with no answer.
func (h *harness) toRegistry(port uint16, raw string) (int, string) {
	h.t.Helper()
	c, _ := h.dial(policy.RegistryName, port)
	br := bufio.NewReader(c)
	_ = c.SetDeadline(time.Now().Add(10 * time.Second))
	go func() { _, _ = io.WriteString(c, raw) }()
	resp, err := http.ReadResponse(br, nil)
	if err != nil {
		return 0, ""
	}
	b, _ := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	return resp.StatusCode, string(b)
}

// hubStart allows every host the cache may contact, leaving out skip.
func hubStart(skip string) *wire.Start {
	var rs []wire.Rule
	for i, h := range policy.RegistryHosts() {
		if h != skip {
			rs = append(rs, rule("hub"+itoa(i), h))
		}
	}
	st := allowlist(rs...)
	st.RegistryPort = testRegistryPort
	return st
}

func TestRegistryForwardAllowedWithTheHub(t *testing.T) {
	st := hubStart("")
	h := newHarness(t, st)
	if got, _ := h.toRegistry(80, registryGet("/v2/library/python/manifests/3.12")); got != 200 {
		t.Fatalf("the forward: %d", got)
	}
	reqs := h.inj.requests()
	last := reqs[len(reqs)-1].head
	if last.Host != policy.RegistryName || last.Port != 80 || last.Scheme != "http" || last.RuleID != policy.RegistryRuleID {
		t.Fatalf("the injector header: %+v", last)
	}
}

// Negative: without the hub in the policy, with the feature off, over TLS,
// on another port or for a write, the forward answers 403 or resets, and
// nothing reaches the injector.
func TestRegistryForwardRefusals(t *testing.T) {
	type tc struct {
		start *wire.Start
		port  uint16
		raw   string
	}
	withHub := hubStart("")
	noToken := hubStart(policy.RegistryTokenHost)
	noCDN := hubStart(policy.RegistryBlobHosts[0])
	noHub := allowlist(rule("gh", "github.com"))
	noHub.RegistryPort = testRegistryPort
	off := allowlist(rule("hub", policy.RegistryUpstreamHost))
	openOff := allowlist()
	openOff.Mode = wire.ModeOpen
	blocked := allowlist(rule("hub", policy.RegistryUpstreamHost))
	blocked.Mode = wire.ModeBlocked
	blocked.RegistryPort = testRegistryPort
	get := registryGet("/v2/library/python/manifests/3.12")
	cases := map[string]tc{
		"policy without the hub":  {noHub, 80, get},
		"policy without auth":     {noToken, 80, get},
		"policy without a CDN":    {noCDN, 80, get},
		"the helper's stats":      {withHub, 80, registryGet("/_aviary/stats")},
		"blocked, hub no agent":   {blocked, 80, get},
		"registry port 0":         {off, 80, get},
		"open mode, port 0":       {openOff, 80, get},
		"another port":            {withHub, testRegistryPort, get},
		"push (PUT)":              {withHub, 80, "PUT /v2/x/blobs/uploads/1 HTTP/1.1\r\nHost: " + policy.RegistryName + "\r\nContent-Length: 2\r\n\r\n{}"},
		"POST":                    {withHub, 80, "POST /v2/x/blobs/uploads/ HTTP/1.1\r\nHost: " + policy.RegistryName + "\r\nContent-Length: 0\r\n\r\n"},
		"DELETE":                  {withHub, 80, "DELETE /v2/x/manifests/latest HTTP/1.1\r\nHost: " + policy.RegistryName + "\r\n\r\n"},
		"CONNECT":                 {withHub, 80, "CONNECT " + policy.RegistryName + ":443 HTTP/1.1\r\nHost: " + policy.RegistryName + ":443\r\n\r\n"},
		"a Host header elsewhere": {withHub, 80, "GET /v2/ HTTP/1.1\r\nHost: github.com\r\n\r\n"},
		"an upgrade to websocket": {withHub, 80, "GET /v2/ HTTP/1.1\r\nHost: " + policy.RegistryName + "\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"},
	}
	for name, c := range cases {
		h := newHarness(t, c.start)
		got, body := h.toRegistry(c.port, c.raw)
		if got == 200 {
			t.Errorf("%s: allowed", name)
		}
		if name == "policy without the hub" && (got != http.StatusForbidden || !strings.Contains(body, policy.RegistryName)) {
			t.Errorf("%s: %d %q, want 403 with a fixed text", name, got, body)
		}
		if n := len(h.inj.requests()); n != 0 {
			t.Errorf("%s: reached the injector", name)
		}
	}
	// TLS to the registry name is reset: no leaf is minted for it.
	h := newHarness(t, withHub)
	c, _ := h.dial(policy.RegistryName, 443)
	if _, err := h.tlsClient(c, policy.RegistryName); err == nil {
		t.Fatal("a TLS handshake to the registry forward succeeded")
	}
	if len(h.inj.requests()) != 0 {
		t.Fatal("TLS reached the injector")
	}
}

// Negative: a start whose rule names the registry name, or carries the
// reserved id, is refused on the wire before any policy is built.
func TestRegistryReservedRuleOnStart(t *testing.T) {
	for _, r := range []wire.Rule{rule("x", policy.RegistryName), rule(policy.RegistryRuleID, "api.example.com")} {
		st := allowlist(r)
		st.RegistryPort = testRegistryPort
		if st.Validate() == nil {
			t.Errorf("start took rule %s %s", r.ID, r.Host)
		}
	}
}

// Negative (review of K2, S2): a set-mode that lists the registry port as a
// loopback port ends the helper with the mode unchanged.
func TestRegistryPortRefusedAsLoopbackPort(t *testing.T) {
	h := newHarness(t, hubStart(""))
	h.send(wire.SetMode{Mode: wire.ModeAgentMcp, AgentRules: []wire.Rule{rule("hub0", policy.RegistryUpstreamHost)},
		LoopbackPorts: []int{testRegistryPort}})
	if err := h.wait(); !errors.Is(err, ErrControlFrame) {
		t.Fatalf("Run: %v", err)
	}
	if p := h.srv.policy(); p.Mode != policy.ModeAllowlist || len(p.LoopbackPorts) != 0 {
		t.Fatalf("the policy changed: %+v", p)
	}
}
