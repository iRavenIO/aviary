package proxy

import (
	"bufio"
	"errors"
	"io"
	"net"
	"os"
	"strings"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/policy"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// Tests of the fixes for review 3 of the bypass list.

// The wire's default body limit is the policy's, so a host-wide rule is
// never taken for one with a body limit.
func TestWireDefaultBodyLimitIsThePolicys(t *testing.T) {
	if wire.DefaultMaxRequestBytes != policy.DefaultMaxRequestBytes {
		t.Fatalf("wire %d, policy %d", wire.DefaultMaxRequestBytes, policy.DefaultMaxRequestBytes)
	}
}

// echoInjector answers open and then sends back every byte it gets.
func echoInjector(c net.Conn, br *bufio.Reader, _ InjectorHeader) {
	if _, err := c.Write([]byte{BypassOpen}); err != nil {
		return
	}
	_, _ = io.Copy(c, br)
}

// waitRule waits until the live policy holds (or, with want false, no longer
// holds) a rule with id.
func (h *harness) waitRule(id string, want bool) {
	h.t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		has := false
		for _, r := range h.srv.policy().Rules {
			if r.ID == id {
				has = true
			}
		}
		if has == want {
			return
		}
		time.Sleep(2 * time.Millisecond)
	}
	h.t.Fatalf("rule %s present %v never seen", id, want)
}

// echoes writes b and reads it back from the guest's end.
func echoes(t *testing.T, guest net.Conn, b []byte) {
	t.Helper()
	go func() { _, _ = guest.Write(b) }()
	got := make([]byte, len(b))
	_ = guest.SetReadDeadline(time.Now().Add(10 * time.Second))
	if _, err := io.ReadFull(guest, got); err != nil {
		t.Fatalf("echo: %v", err)
	}
}

// A-L1: in allowlist mode, removing the rule that allowed a bypass host
// closes the open tunnel; removing an unrelated rule does not.
func TestBypassRemoveRuleClosesTheTunnel(t *testing.T) {
	h := newHarness(t, bypassStart(wire.ModeAllowlist, []string{"*.example.com"}, nil))
	h.inj.bypass = echoInjector
	h.send(wire.AllowRule{Rule: hostWide("good", "good.example.com")})
	h.send(wire.AllowRule{Rule: hostWide("other", "other.org")})
	h.waitRule("other", true)

	guest, _ := h.dial("good.example.com", 443)
	echoes(t, guest, realHello(t, "good.example.com"))

	h.send(wire.RemoveRule{ID: "other"})
	h.waitRule("other", false)
	echoes(t, guest, []byte("still open"))

	h.send(wire.RemoveRule{ID: "good"})
	_ = guest.SetReadDeadline(time.Now().Add(10 * time.Second))
	_, err := io.ReadAll(guest)
	if errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatal("the tunnel stayed open after its rule was removed")
	}
}

// A-L3: an allow-rule with a credential or a limit for a host of the bypass
// list is refused with the plan's message; a host-wide one is taken.
func TestBypassAllowRuleWithLimitsRefused(t *testing.T) {
	h := newHarness(t, bypassStart(wire.ModeOpen, []string{"*.example.com"}, nil))
	limited := []wire.Rule{
		rule("methods", "api.example.com"),
		{ID: "paths", Protocol: "http", Host: "api.example.com", Paths: []string{"/a"}, MaxRequestBytes: wire.DefaultMaxRequestBytes},
		{ID: "body", Protocol: "http", Host: "*.example.com", MaxRequestBytes: 10},
		{ID: "ws", Protocol: "http", Host: "x.example.com", WebSocket: true, MaxRequestBytes: wire.DefaultMaxRequestBytes},
		{ID: "schema", Protocol: "http", Host: "x.example.com", Schema: "s1", MaxRequestBytes: wire.DefaultMaxRequestBytes},
		{ID: "cred", Protocol: "http", Host: "x.example.com", Credential: "slot", MaxRequestBytes: wire.DefaultMaxRequestBytes},
	}
	for _, r := range limited {
		h.send(wire.AllowRule{Rule: r})
	}
	h.send(wire.AllowRule{Rule: hostWide("wide", "api.example.com")})
	h.waitRule("wide", true)
	for _, r := range h.srv.policy().Rules {
		if r.ID != "wide" {
			t.Errorf("rule %s taken", r.ID)
		}
	}
	logs := string(h.logs.bytes())
	if !strings.Contains(logs, "a bypassed host is not inspected") || !strings.Contains(logs, "cannot add the credential") {
		t.Fatalf("logs %s", logs)
	}
}

// A-M1: a set-mode whose agent rules carry a limit for a host of the list
// is refused, and the helper ends rather than trust it.
func TestBypassSetModeWithLimitedAgentRuleRefused(t *testing.T) {
	h := newHarness(t, bypassStart(wire.ModeOpen, []string{"*.example.com"}, nil))
	h.send(wire.SetMode{Mode: wire.ModeAllowlist, AgentRules: []wire.Rule{rule("agent", "api.example.com")}})
	err := h.wait()
	if err == nil || !strings.Contains(err.Error(), "a bypassed host is not inspected") {
		t.Fatalf("run ended with %v", err)
	}
	if h.srv.policy().Mode != policy.ModeOpen {
		t.Fatal("the mode changed")
	}
}

// A-L2: when av-injector gives no verdict byte it wrote no record, so
// av-proxy keeps its own, as a fault (reset), not as blocked.
func TestBypassNoVerdictKeepsTheProxyRecord(t *testing.T) {
	h := newHarness(t, bypassStart(wire.ModeOpen, []string{"*.example.com"}, nil))
	h.inj.bypass = func(c net.Conn, _ *bufio.Reader, _ InjectorHeader) {
		_, _ = c.Write([]byte("H"))
	}
	guest, id := h.dial("api.example.com", 443)
	writeSlowly(guest, realHello(t, "api.example.com"))
	rec := h.connectionRecord(id)
	if rec.Status != wire.StatusReset || rec.Reason != ReasonInjector {
		t.Fatalf("record %+v", rec)
	}
}
