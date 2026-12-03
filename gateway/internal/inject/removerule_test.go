package inject

import (
	"strings"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

func (e *env) ruleIDs() string {
	var ids []string
	for _, r := range e.srv.st.Load().pol.Rules {
		ids = append(ids, r.ID)
	}
	return strings.Join(ids, ",")
}

// applied sends a marker rule and waits for it, so that the message sent
// before it has been read.
func (e *env) applied(marker string) {
	e.t.Helper()
	e.send(wire.AllowRule{Rule: plainRule(marker, marker+".example.test")})
	deadline := time.Now().Add(5 * time.Second)
	for !strings.Contains(","+e.ruleIDs()+",", ","+marker+",") {
		if time.Now().After(deadline) {
			e.t.Fatal("the control message was not read")
		}
		time.Sleep(time.Millisecond)
	}
}

func plainRule(id, host string) wire.Rule {
	return wire.Rule{ID: id, Protocol: "http", Host: host, Methods: []string{"GET"}, MaxRequestBytes: 1 << 20}
}

func TestRemoveRuleRefusals(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	e.applied("late")
	for i, c := range []struct{ id, reason string }{
		{ruleAPI, "not one added during the run"},  // a start rule that names a credential
		{ruleOpen, "not one added during the run"}, // a start rule with none
		{"nothing", "unknown id"},
	} {
		before := e.ruleIDs()
		e.send(wire.RemoveRule{ID: c.id})
		e.applied("mark" + string(rune('a'+i)))
		if got := strings.TrimSuffix(e.ruleIDs(), ",mark"+string(rune('a'+i))); !strings.HasPrefix(got, before) {
			t.Errorf("%s: rules changed from %s to %s", c.id, before, got)
		}
		if !strings.Contains(string(e.logs.Bytes()), c.reason) {
			t.Errorf("%s: no log line with %q", c.id, c.reason)
		}
	}
	if st := e.srv.st.Load(); st.slotHost[apiSlot] != apiHost {
		t.Error("slot host changed")
	}
	out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
	if status(t, out) != 200 {
		t.Fatalf("the credential rule stopped working: %q", out)
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
}

// A rule that names a credential cannot be added, so none can be in the added
// set; the check still stands for a rule that is.
func TestRemoveRuleThatNamesACredentialIsRefused(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	e.applied("late")
	old := e.srv.st.Load()
	// Put a credential on the added rule, as no frame can.
	next := *old
	next.pol.Rules = append(next.pol.Rules[:0:0], old.pol.Rules...)
	for i := range next.pol.Rules {
		if next.pol.Rules[i].ID == "late" {
			next.pol.Rules[i].Credential = apiSlot
		}
	}
	e.srv.st.Store(&next)
	e.send(wire.RemoveRule{ID: "late"})
	e.applied("mark")
	if !strings.Contains(e.ruleIDs(), "late") || !strings.Contains(string(e.logs.Bytes()), "names a credential") {
		t.Fatalf("rules %s", e.ruleIDs())
	}
}

func TestRemoveRuleTwiceAndAddAgain(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	e.applied("late")
	e.send(wire.RemoveRule{ID: "late"})
	e.send(wire.RemoveRule{ID: "late"})
	e.applied("mark")
	if strings.Contains(e.ruleIDs(), "late") || strings.Count(string(e.logs.Bytes()), "unknown id") != 1 {
		t.Fatalf("rules %s; logs %s", e.ruleIDs(), string(e.logs.Bytes()))
	}
	e.applied("late")
	e.send(wire.RemoveRule{ID: "late"})
	e.applied("mark2")
	if strings.Contains(e.ruleIDs(), "late") {
		t.Fatal("not removed the second time")
	}
	if !strings.Contains(e.ruleIDs(), ruleAPI) || e.srv.st.Load().slotHost[apiSlot] != apiHost {
		t.Fatal("start rules were hurt")
	}
}

// After a removal the injector decides a request for the removed rule's host
// as blocked, and dials nothing.
func TestRemoveRuleBlocksNewRequests(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	e.applied("late")
	req := "GET / HTTP/1.1\r\nhost: late.example.test\r\n\r\n"
	e.do(header("https", "late.example.test", 443, "late", ""), req)
	dials := e.up.dialCount()
	if dials == 0 {
		t.Fatal("the added rule did not let the request through")
	}
	e.send(wire.RemoveRule{ID: "late"})
	e.applied("mark")
	out := e.do(header("https", "late.example.test", 443, "late", ""), req)
	if status(t, out) == 200 || e.up.dialCount() != dials {
		t.Fatalf("after the removal: %q, dials %d -> %d", out, dials, e.up.dialCount())
	}
}

func TestRemoveRuleInOpenModeChangesNothingOpen(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.start(wire.ModeOpen)
	e.send(wire.RemoveRule{ID: "late"})
	e.applied("mark")
	out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
	if status(t, out) != 200 {
		t.Fatalf("open mode: %q", out)
	}
}

func TestRemoveRuleMalformed(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	go func() {
		_ = e.cw.WriteFrame([]byte(`{"version":1,"type":"remove-rule","body":{"id":"Bad Id"}}`))
	}()
	if err := e.wait(); err == nil {
		t.Fatal("a malformed remove-rule did not end the run")
	}
}
