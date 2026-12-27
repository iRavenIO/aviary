package inject

import (
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

func (e *env) mode() string { return string(e.srv.st.Load().pol.Mode) }

func (e *env) switched(mode string) {
	e.t.Helper()
	e.send(wire.SetMode{Mode: mode})
	for deadline := time.Now().Add(5 * time.Second); e.mode() != mode; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			e.t.Fatal("the mode did not change")
		}
	}
}

const freeReq = "GET / HTTP/1.1\r\nhost: free.example.test\r\n\r\n"

func TestSetModeDecidesNewRequests(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	e.applied("late")
	before := e.srv.st.Load()
	out := e.do(header("https", "free.example.test", 443, "", ""), freeReq)
	if status(t, out) == 200 || e.up.dialCount() != 0 {
		t.Fatalf("allowlist: %q, dials %d", out, e.up.dialCount())
	}
	e.switched(wire.ModeOpen)
	e.do(header("https", "free.example.test", 443, "", ""), freeReq)
	if e.up.dialCount() != 1 {
		t.Fatalf("open mode did not let the request through: dials %d", e.up.dialCount())
	}
	e.switched(wire.ModeAllowlist)
	e.do(header("https", "free.example.test", 443, "", ""), freeReq)
	if e.up.dialCount() != 1 {
		t.Fatalf("the request after the switch back was let through")
	}
	// same mode twice: nothing changes
	st := e.srv.st.Load()
	e.send(wire.SetMode{Mode: wire.ModeAllowlist})
	e.applied("mark")
	if !strings.Contains(string(e.logs.Bytes()), "no change") || e.srv.st.Load().pol.Mode != st.pol.Mode {
		t.Fatal("the same mode was not a no-op")
	}
	// start rules, slot hosts and added rules stay across the switches
	if !strings.Contains(e.ruleIDs(), "late") || !strings.Contains(e.ruleIDs(), ruleAPI) ||
		e.srv.st.Load().slotHost[apiSlot] != apiHost || len(before.pol.Rules) == 0 {
		t.Fatalf("rules %s", e.ruleIDs())
	}
}

// A credential rule works in both modes as it does at the start of a run in
// that mode, and a request for another host does not get the credential.
func TestSetModeCredentialRulesStay(t *testing.T) {
	for _, start := range []string{wire.ModeAllowlist, wire.ModeOpen} {
		e, _ := newTLSEnv(t)
		e.start(start)
		want := status(t, e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet))
		for _, mode := range []string{wire.ModeOpen, wire.ModeAllowlist, wire.ModeOpen} {
			e.switched(mode)
			if got := status(t, e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)); got != want || got != 200 {
				t.Fatalf("start %s, mode %s: %d, want %d", start, mode, got, want)
			}
		}
		if err := e.stop(); err != nil {
			t.Fatal(err)
		}
		if strings.Contains(string(e.records.Bytes()), secretMarker) || strings.Contains(string(e.logs.Bytes()), secretMarker) {
			t.Fatal("a secret leaked")
		}
	}
}

func TestSetModeMalformed(t *testing.T) {
	for _, body := range []string{`{"mode":"closed"}`, `{}`, `{"mode":"open","x":1}`} {
		e, _ := newTLSEnv(t)
		e.start(wire.ModeAllowlist)
		frame := []byte(`{"version":1,"type":"set-mode","body":` + body + `}`)
		go func() { _ = e.cw.WriteFrame(frame) }()
		if err := e.wait(); err == nil {
			t.Fatalf("%s: the run did not end", body)
		}
	}
}

func TestSetModeRacesWithRuleChanges(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	var wg sync.WaitGroup
	for i := 0; i < 3; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			id := "r" + string(rune('a'+i))
			for j := 0; j < 30; j++ {
				_ = wire.WriteMessage(e.cw, wire.SetMode{Mode: []string{wire.ModeOpen, wire.ModeAllowlist}[j%2]})
				_ = wire.WriteMessage(e.cw, wire.AllowRule{Rule: plainRule(id, id+".example.test")})
				_ = wire.WriteMessage(e.cw, wire.RemoveRule{ID: id})
			}
		}()
	}
	done := make(chan struct{})
	go func() {
		for {
			select {
			case <-done:
				return
			default:
				_ = e.srv.st.Load().pol.Mode
				_ = e.ruleIDs()
			}
		}
	}()
	wg.Wait()
	e.switched(wire.ModeAllowlist)
	close(done)
	if status(t, e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)) != 200 {
		t.Fatal("a start rule after the races")
	}
}

// ---------------------------------------------------------------------
// Live mode switch

// agentRule returns the model rule of the test start frame; open returns it
// as a run in open mode has it: every method, every path, same credential.
func agentRule(open bool) wire.Rule {
	r := testStart(wire.ModeAllowlist).Policy.Rules[0]
	if open {
		r.Methods = []string{"GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"}
		r.Paths = nil
	}
	return r
}

const apiOther = "GET /other HTTP/1.1\r\nhost: " + apiHost + "\r\nauthorization: " + apiPrefix + apiPlaceholder + "\r\n\r\n"

func (e *env) switchedWith(mode string, rules ...wire.Rule) {
	e.t.Helper()
	e.send(wire.SetMode{Mode: mode, AgentRules: rules})
	for deadline := time.Now().Add(5 * time.Second); e.mode() != mode; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			e.t.Fatal("the mode did not change")
		}
	}
}

// A switch replaces the agent's rules: a path the allowlist rule does not
// list is refused after the switch, and no secret goes upstream for it.
func TestSetModeReplacesTheAgentRules(t *testing.T) {
	e, _ := newTLSEnv(t)
	start := testStart(wire.ModeOpen)
	start.Policy.Rules[0] = agentRule(true)
	e.send(testConfig())
	e.send(start)
	for deadline := time.Now().Add(5 * time.Second); e.srv.st.Load() == nil; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("no start")
		}
	}
	if got := status(t, e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiOther)); got != 200 {
		t.Fatalf("open mode, another path: %d", got)
	}
	e.switchedWith(wire.ModeAllowlist, agentRule(false))
	dials := e.up.dialCount()
	out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiOther)
	if status(t, out) == 200 || e.up.dialCount() != dials {
		t.Fatalf("after the switch, another path: %q (dials %d -> %d)", out, dials, e.up.dialCount())
	}
	post := "POST /v1/x HTTP/1.1\r\nhost: " + apiHost + "\r\ncontent-length: 0\r\nauthorization: " + apiPrefix + apiPlaceholder + "\r\n\r\n"
	if got := status(t, e.do(header("https", apiHost, 443, ruleAPI, apiSlot), post)); got != 200 {
		t.Fatalf("after the switch, a listed path: %d", got)
	}
	if got := status(t, e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)); got != 200 {
		t.Fatalf("after the switch, the listed GET: %d", got)
	}
	// the reverse lets the other path through again
	e.switchedWith(wire.ModeOpen, agentRule(true))
	if got := status(t, e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiOther)); got != 200 {
		t.Fatalf("back in open mode: %d", got)
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(e.records.Bytes()), secretMarker) || strings.Contains(string(e.logs.Bytes()), secretMarker) {
		t.Fatal("a secret leaked")
	}
}

func TestSetModeRefusesBadAgentRules(t *testing.T) {
	moved := agentRule(false)
	moved.Host = "evil.example.test"
	other := agentRule(false)
	other.Credential = gitSlot
	none := agentRule(false)
	none.Credential = ""
	cases := map[string][]wire.Rule{
		"an unknown id":                 {plainRule("nothing", "x.example.test")},
		"another host":                  {moved},
		"another credential":            {other},
		"no credential on a credential": {none},
	}
	for name, rules := range cases {
		e, _ := newTLSEnv(t)
		e.start(wire.ModeAllowlist)
		before := e.srv.st.Load()
		e.send(wire.SetMode{Mode: wire.ModeOpen, AgentRules: rules})
		if err := e.wait(); err == nil {
			t.Errorf("%s: the run did not end", name)
		}
		if e.srv.st.Load() != before {
			t.Errorf("%s: the state changed", name)
		}
	}
	// a rule added during the run is not an agent rule
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	e.applied("late")
	e.send(wire.SetMode{Mode: wire.ModeOpen, AgentRules: []wire.Rule{plainRule("late", "late.example.test")}})
	if err := e.wait(); err == nil {
		t.Error("an added rule was taken as an agent rule")
	}
}

func TestSetModeKeepsSlotHostsAndPositions(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	e.applied("late")
	e.switchedWith(wire.ModeOpen, agentRule(true))
	rules := e.srv.st.Load().pol.Rules
	if rules[0].ID != ruleAPI || len(rules[0].Paths) != 0 || e.srv.st.Load().slotHost[apiSlot] != apiHost {
		t.Fatalf("rules %+v", rules[0])
	}
	if !strings.Contains(e.ruleIDs(), "late") || rules[1].ID != ruleGit {
		t.Fatalf("rules %s", e.ruleIDs())
	}
}
