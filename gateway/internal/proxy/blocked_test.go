package proxy

import (
	"bufio"
	"errors"
	"io"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/policy"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// Amendment C65, mode blocked: only the agent's own rules hold.

func TestBlockedRefusesEveryHostButTheAgents(t *testing.T) {
	h := newHarness(t, allowlist(rule("agent", "api.example.com"), rule("docs", "docs.example.com")))
	h.applied("late")
	if got := h.status("docs.example.com"); got != 200 {
		t.Fatalf("allowlist, a user rule: %d", got)
	}
	h.switchedWith(wire.ModeBlocked, rule("agent", "api.example.com"))
	for _, host := range []string{"docs.example.com", "late.example.com", "elsewhere.example.com"} {
		if got := h.status(host); got != http.StatusForbidden {
			t.Fatalf("blocked, %s: %d, want 403", host, got)
		}
	}
	if got := h.status("api.example.com"); got != 200 {
		t.Fatalf("blocked, the agent's host: %d", got)
	}
	// An Allow pushed while blocked is refused; the switch after it shows it
	// was read.
	h.send(wire.AllowRule{Rule: rule("pushed", "pushed.example.com")})
	h.switchedWith(wire.ModeAllowlist, rule("agent", "api.example.com"))
	if strings.Contains(h.ruleIDs(), "pushed") || !strings.Contains(string(h.logs.bytes()), "the network mode is blocked") {
		t.Fatalf("an Allow was taken while blocked: rules %s", h.ruleIDs())
	}
	// Leaving blocked restores the rules in force before.
	for _, host := range []string{"docs.example.com", "late.example.com", "api.example.com"} {
		if got := h.status(host); got != 200 {
			t.Fatalf("after leaving blocked, %s: %d", host, got)
		}
	}
	if got := h.status("pushed.example.com"); got != http.StatusForbidden {
		t.Fatalf("the refused Allow holds: %d", got)
	}
}

// A keep-alive connection to a user rule's host is closed by the switch to
// blocked.
func TestBlockedClosesOpenConnections(t *testing.T) {
	h := newHarness(t, allowlist(rule("agent", "api.example.com"), rule("docs", "docs.example.com")))
	c, _ := h.dial("docs.example.com", 80)
	br := bufio.NewReader(c)
	if resp := roundTrip(t, c, br, get("docs.example.com")); resp.StatusCode != 200 {
		t.Fatalf("status %d", resp.StatusCode)
	}
	h.switchedWith(wire.ModeBlocked, rule("agent", "api.example.com"))
	_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
	if !isClosed(br) {
		t.Fatal("the user rule's connection stayed open while blocked")
	}
}

// The bypass list does not hold while blocked, also for the agent's own host:
// an open tunnel closes and a new one is refused.
func TestBlockedClosesAndRefusesBypass(t *testing.T) {
	start := &wire.Start{Mode: wire.ModeAllowlist, Policy: wire.Policy{
		Rules: []wire.Rule{hostWide("agent", "api.example.com")}, Bypass: []string{"*.example.com"},
	}}
	h := newHarness(t, start)
	h.inj.bypass = echoInjector
	guest, _ := h.dial("api.example.com", 443)
	echoes(t, guest, realHello(t, "api.example.com"))

	h.switchedWith(wire.ModeBlocked, hostWide("agent", "api.example.com"))
	_ = guest.SetReadDeadline(time.Now().Add(10 * time.Second))
	if _, err := io.ReadAll(guest); errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatal("the bypass tunnel stayed open after the switch to blocked")
	}
	if why := BypassRefusal(h.srv.policy(), "api.example.com"); !strings.Contains(why, ReasonBlockedMode) {
		t.Fatalf("a new bypass stream while blocked: %q", why)
	}
}

// A start in mode blocked takes the agent's rule ids from the start frame;
// one without them allows nothing (fail closed).
func TestBlockedStart(t *testing.T) {
	st := allowlist(rule("agent", "api.example.com"), rule("docs", "docs.example.com"))
	st.Mode = wire.ModeBlocked
	st.AgentRuleIDs = []string{"agent"}
	h := newHarness(t, st)
	if got := h.status("docs.example.com"); got != http.StatusForbidden {
		t.Fatalf("docs: %d", got)
	}
	if got := h.status("api.example.com"); got != 200 {
		t.Fatalf("agent: %d", got)
	}

	none := allowlist(rule("agent", "api.example.com"))
	none.Mode = wire.ModeBlocked
	h2 := newHarness(t, none)
	if got := h2.status("api.example.com"); got != http.StatusForbidden {
		t.Fatalf("a blocked start with no agent ids: %d", got)
	}
	if h2.srv.policy().Mode != policy.ModeBlocked {
		t.Fatal(h2.srv.policy().Mode)
	}
}

// A set-mode with an unknown mode is refused and the helper ends rather than
// change its mode: the daemon's push then fails, and the daemon fails closed.
func TestBlockedUnknownModeRefused(t *testing.T) {
	for _, mode := range []string{"Blocked", "closed", "none"} {
		h := newHarness(t, allowlist(rule("agent", "api.example.com")))
		frame := []byte(`{"version":1,"type":"set-mode","body":{"mode":"` + mode + `","agentRules":[]}}`)
		go func() { _ = wire.NewWriter(h.control).WriteFrame(frame) }()
		if err := h.wait(); !errors.Is(err, ErrControlFrame) {
			t.Fatalf("%s: Run: %v", mode, err)
		}
		if h.srv.policy().Mode != policy.ModeAllowlist {
			t.Fatalf("%s: the mode changed", mode)
		}
	}
}
