package inject

import (
	"errors"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// changed sends set-rules and waits for its answer.
func (e *env) changed(m wire.SetRules) {
	e.t.Helper()
	before := len(e.records.Bytes())
	e.send(m)
	for deadline := time.Now().Add(10 * time.Second); len(e.records.Bytes()) <= before; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			e.t.Fatal("the rules were not answered")
		}
	}
}

func TestSetRulesTakesACredentialAwayAndGivesItBack(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	all := testStart(wire.ModeAllowlist).Policy.Rules
	all = append(all[:3:3], wire.Rule{ID: "free", Protocol: "http", Host: "free.example.test", Methods: []string{"GET"}, MaxRequestBytes: 1 << 20})
	ask := func() int {
		t.Helper()
		return status(t, e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet))
	}
	if got := ask(); got != 200 {
		t.Fatalf("before: %d", got)
	}
	e.changed(wire.SetRules{Number: 1, Mode: wire.ModeAllowlist, Rules: all[1:]})
	if got := ask(); got == 200 {
		t.Fatal("a request without its rule went out")
	}
	dials := e.up.dialCount()
	e.do(header("https", "free.example.test", 443, "free", ""), freeReq)
	if e.up.dialCount() != dials+1 {
		t.Fatal("a request to the new host did not go out")
	}
	e.changed(wire.SetRules{Number: 2, Mode: wire.ModeBlocked, Rules: all})
	if got := ask(); got == 200 {
		t.Fatal("a request went out without a network")
	}
	e.changed(wire.SetRules{Number: 3, Mode: wire.ModeAllowlist, Rules: all, Deny: []string{"free.example.test"}})
	if got := ask(); got != 200 {
		t.Fatalf("given back: %d", got)
	}
	dials = e.up.dialCount()
	if e.do(header("https", "free.example.test", 443, "free", ""), freeReq); e.up.dialCount() != dials {
		t.Fatal("a request to a denied host went out")
	}
	answers := 0
	for _, m := range e.recordList() {
		if _, is := m.(wire.RulesSet); is {
			answers++
		}
	}
	if answers != 3 {
		t.Fatalf("%d answers", answers)
	}
}

// The value of a slot stays with the host that it had at the start, whatever the keeper says.
func TestSetRulesSendsNoCredentialElsewhere(t *testing.T) {
	for name, r := range map[string]wire.Rule{
		"another host": {ID: "x", Protocol: "http", Host: "evil.example.test", Credential: apiSlot},
		"a pattern":    {ID: "x", Protocol: "http", Host: "*.example.test", Credential: apiSlot},
		"no such slot": {ID: "x", Protocol: "http", Host: apiHost, Credential: "nobody"},
	} {
		t.Run(name, func(t *testing.T) {
			e, _ := newTLSEnv(t)
			e.start(wire.ModeAllowlist)
			e.send(wire.SetRules{Number: 1, Mode: wire.ModeAllowlist, Rules: []wire.Rule{r}})
			if err := e.wait(); !errors.Is(err, ErrControlFrame) {
				t.Fatal(err)
			}
		})
	}
}
