package proxy

import (
	"bufio"
	"errors"
	"net/http"
	"strings"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// ruleIDs lists the ids of the live policy.
func (h *harness) ruleIDs() string {
	var ids []string
	for _, r := range h.srv.pol.Load().Rules {
		ids = append(ids, r.ID)
	}
	return strings.Join(ids, ",")
}

// applied sends a marker rule after the message under test and waits until it
// is in the policy, so that the message before it has been read.
func (h *harness) applied(marker string) {
	h.t.Helper()
	h.send(wire.AllowRule{Rule: rule(marker, marker+".example.com")})
	deadline := time.Now().Add(5 * time.Second)
	for !strings.Contains(","+h.ruleIDs()+",", ","+marker+",") {
		if time.Now().After(deadline) {
			h.t.Fatal("the control message was not read")
		}
		time.Sleep(time.Millisecond)
	}
}

func (h *harness) status(host string) int {
	h.t.Helper()
	c, _ := h.dial(host, 80)
	return roundTrip(h.t, c, bufio.NewReader(c), "GET / HTTP/1.1\r\nHost: "+host+"\r\n\r\n").StatusCode
}

func TestRemoveRuleThenBlockedAgain(t *testing.T) {
	h := newHarness(t, allowlist(rule("docs", "docs.example.com")))
	h.applied("new")
	if got := h.status("new.example.com"); got != 200 {
		t.Fatalf("before the removal: %d", got)
	}
	h.send(wire.RemoveRule{ID: "new"})
	deadline := time.Now().Add(5 * time.Second)
	for strings.Contains(h.ruleIDs(), "new") {
		if time.Now().After(deadline) {
			t.Fatal("the rule stayed")
		}
		time.Sleep(time.Millisecond)
	}
	if got := h.status("new.example.com"); got != http.StatusForbidden {
		t.Fatalf("after the removal: %d, want 403", got)
	}
	if got := h.status("docs.example.com"); got != 200 {
		t.Fatalf("a start rule was hurt: %d", got)
	}
}

func TestRemoveRuleRefusals(t *testing.T) {
	h := newHarness(t, allowlist(rule("docs", "docs.example.com")))
	cred := rule("cred", "cred.example.com")
	cred.Credential = "anthropic"
	h.send(wire.AllowRule{Rule: cred})
	h.applied("plain")
	want := h.ruleIDs()

	n := 0
	for name, c := range map[string]struct{ id, reason string }{
		"a rule of the start frame": {"docs", "not one added during the run"},
		"an unknown id":             {"nothing", "unknown id"},
		"a rule with a credential":  {"cred", "names a credential"},
	} {
		h.send(wire.RemoveRule{ID: c.id})
		n++
		h.applied("after" + string(rune('a'+n)))
		if !strings.Contains(string(h.logs.bytes()), c.reason) {
			t.Errorf("%s: no log line with %q", name, c.reason)
		}
	}
	for _, id := range []string{"docs", "cred", "plain"} {
		if !strings.Contains(","+h.ruleIDs()+",", ","+id+",") {
			t.Errorf("rule %s was removed; had %s", id, want)
		}
	}
	if got := h.status("docs.example.com"); got != 200 {
		t.Errorf("docs: %d", got)
	}
	// None of the refusals ended the run or the proxy's service.
	if got := h.status("plain.example.com"); got != 200 {
		t.Errorf("plain: %d", got)
	}
}

func TestRemoveRuleTwiceAndAddAgain(t *testing.T) {
	h := newHarness(t, allowlist(rule("docs", "docs.example.com")))
	h.applied("new")
	h.send(wire.RemoveRule{ID: "new"})
	h.send(wire.RemoveRule{ID: "new"})
	h.applied("mark")
	if strings.Contains(h.ruleIDs(), "new") || strings.Count(string(h.logs.bytes()), "unknown id") != 1 {
		t.Fatalf("rules %s; logs %s", h.ruleIDs(), h.logs.bytes())
	}
	// The same id can be added again, and removed again.
	h.applied("new")
	if got := h.status("new.example.com"); got != 200 {
		t.Fatalf("added again: %d", got)
	}
	h.send(wire.RemoveRule{ID: "new"})
	h.applied("mark2")
	if got := h.status("new.example.com"); got != http.StatusForbidden {
		t.Fatalf("removed again: %d", got)
	}
}

func TestRemoveRuleMalformed(t *testing.T) {
	for _, body := range []string{`{"id":"Bad Id"}`, `{}`, `{"id":"a","x":1}`, `{"id":5}`} {
		h := newHarness(t, allowlist(rule("docs", "docs.example.com")))
		frame := []byte(`{"version":1,"type":"remove-rule","body":` + body + `}`)
		go func() { _ = wire.NewWriter(h.control).WriteFrame(frame) }()
		if err := h.wait(); !errors.Is(err, ErrControlFrame) {
			t.Fatalf("%s: Run: %v", body, err)
		}
	}
}

func TestRemoveRuleInOpenModeChangesNothingOpen(t *testing.T) {
	h := newHarness(t, &wire.Start{Mode: wire.ModeOpen})
	h.send(wire.RemoveRule{ID: "docs"}) // refused: unknown
	h.applied("new")
	h.send(wire.RemoveRule{ID: "new"})
	h.applied("mark")
	for _, host := range []string{"anything.example.com", "new.example.com"} {
		if got := h.status(host); got != 200 {
			t.Errorf("%s in open mode: %d", host, got)
		}
	}
}
