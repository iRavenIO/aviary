package proxy

import (
	"bufio"
	"errors"
	"net/http"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// changed sends set-rules and waits for its answer.
func (h *harness) changed(m wire.SetRules) {
	h.t.Helper()
	h.send(m)
	for deadline := time.Now().Add(10 * time.Second); ; time.Sleep(time.Millisecond) {
		for _, r := range h.recordList() {
			if r == (wire.RulesSet{Number: m.Number}) {
				return
			}
		}
		if time.Now().After(deadline) {
			h.t.Fatal("the rules were not answered")
		}
	}
}

func TestSetRulesOpensAndClosesAHost(t *testing.T) {
	docs, other := rule("docs", "docs.example.com"), rule("other", "other.example.com")
	h := newHarness(t, &wire.Start{Mode: wire.ModeAllowlist, Policy: wire.Policy{Rules: []wire.Rule{docs}}})
	if got := h.status("other.example.com"); got != http.StatusForbidden {
		t.Fatalf("before: %d", got)
	}
	h.changed(wire.SetRules{Number: 1, Mode: wire.ModeAllowlist, Rules: []wire.Rule{docs, other}})
	stays, _ := h.dial("docs.example.com", 80)
	staysBR := bufio.NewReader(stays)
	goes, goesID := h.dial("other.example.com", 80)
	goesBR := bufio.NewReader(goes)
	if a, b := roundTrip(t, stays, staysBR, get("docs.example.com")), roundTrip(t, goes, goesBR, get("other.example.com")); a.StatusCode != 200 || b.StatusCode != 200 {
		t.Fatalf("allowed: %d and %d", a.StatusCode, b.StatusCode)
	}

	// A start rule can go too, and a denied host is closed although a rule names it.
	h.changed(wire.SetRules{Number: 2, Mode: wire.ModeAllowlist, Rules: []wire.Rule{docs, other}, Deny: []string{"other.example.com"}})
	_ = goes.SetReadDeadline(time.Now().Add(3 * time.Second))
	if !isClosed(goesBR) {
		t.Fatal("the connection to the denied host stayed open")
	}
	if rec := h.connectionRecord(goesID); rec.Status != wire.StatusReset {
		t.Errorf("record %+v", rec)
	}
	if got := h.status("other.example.com"); got != http.StatusForbidden {
		t.Fatalf("denied: %d", got)
	}
	if resp := roundTrip(t, stays, staysBR, get("docs.example.com")); resp.StatusCode != 200 {
		t.Fatalf("the connection that is still allowed: %d", resp.StatusCode)
	}

	h.changed(wire.SetRules{Number: 3, Mode: wire.ModeBlocked, Rules: []wire.Rule{docs}})
	_ = stays.SetReadDeadline(time.Now().Add(3 * time.Second))
	if !isClosed(staysBR) {
		t.Fatal("a connection stayed open without a network")
	}
	if got := h.status("docs.example.com"); got != http.StatusForbidden {
		t.Fatalf("blocked: %d", got)
	}
}

// A run on a Mac has modes that a set-rules cannot carry, so it is not taken there.
func TestSetRulesIsNotForEveryMode(t *testing.T) {
	h := newHarness(t, &wire.Start{Mode: wire.ModeOpen})
	h.send(wire.SetRules{Number: 1, Mode: wire.ModeAllowlist})
	if err := h.wait(); !errors.Is(err, ErrControlFrame) {
		t.Fatal(err)
	}
}
