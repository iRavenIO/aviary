package main

import (
	"errors"
	"io"
	"testing"

	"github.com/miekg/dns"
	"gitlab.com/koushamad/aviary/gateway/internal/dnsgate"
	"gitlab.com/koushamad/aviary/gateway/internal/policy"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

func blockedRule(id, host string) wire.Rule {
	return wire.Rule{ID: id, Protocol: "http", Host: host, MaxRequestBytes: wire.DefaultMaxRequestBytes}
}

func aQuery(t *testing.T, name string) []byte {
	t.Helper()
	q := new(dns.Msg)
	q.SetQuestion(name, dns.TypeA)
	b, err := q.Pack()
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// runControl feeds msgs and a stop through controlLoop and returns once it
// ends.
func runControl(t *testing.T, g *dnsgate.Gate, msgs ...wire.Message) {
	t.Helper()
	runControlFrom(t, g, policy.Policy{}, msgs...)
}

// runControlFrom is runControl for a run whose start policy is start.
func runControlFrom(t *testing.T, g *dnsgate.Gate, start policy.Policy, msgs ...wire.Message) {
	t.Helper()
	pr, pw := io.Pipe()
	go func() {
		w := wire.NewWriter(pw)
		for _, m := range append(msgs, wire.Stop{}) {
			if err := wire.WriteMessage(w, m); err != nil {
				_ = pw.CloseWithError(err)
				return
			}
		}
	}()
	if err := controlLoop(wire.NewReader(pr), g, start); !errors.Is(err, errStopped) {
		t.Fatalf("control loop: %v", err)
	}
}

// Amendment C65: a start or a set-mode in mode blocked limits the DNS to the
// agent's names; a set-mode to another mode lifts it.
func TestBlockedModeLimitsTheDNS(t *testing.T) {
	start := wire.Start{Mode: wire.ModeBlocked, Policy: wire.Policy{
		Rules: []wire.Rule{blockedRule("agent", "api.anthropic.com"), blockedRule("user", "docs.example.com")},
	}, AgentRuleIDs: []string{"agent"}}
	g := dnsgate.New(nil)
	restrictNames(g, start.Mode, startPolicy(start))
	if o := g.Answer(aQuery(t, "docs.example.com."), dnsgate.UDP); !o.Refused {
		t.Fatalf("a user rule's name at a blocked start: %+v", o)
	}
	if o := g.Answer(aQuery(t, "api.anthropic.com."), dnsgate.UDP); o.Refused {
		t.Fatalf("the agent's name at a blocked start: %+v", o)
	}

	runControl(t, g, wire.SetMode{Mode: wire.ModeAllowlist, AgentRules: []wire.Rule{blockedRule("agent", "api.anthropic.com")}})
	if o := g.Answer(aQuery(t, "elsewhere.example.com."), dnsgate.UDP); o.Refused {
		t.Fatalf("after leaving blocked: %+v", o)
	}
	runControl(t, g, wire.SetMode{Mode: wire.ModeBlocked, AgentRules: []wire.Rule{blockedRule("agent", "api.anthropic.com")}})
	if o := g.Answer(aQuery(t, "elsewhere.example.com."), dnsgate.UDP); !o.Refused || o.Reason != dnsgate.ReasonBlockedMode {
		t.Fatalf("after a set-mode to blocked: %+v", o)
	}
	if o := g.Answer(aQuery(t, "api.anthropic.com."), dnsgate.UDP); o.Refused {
		t.Fatalf("the agent's name after a set-mode to blocked: %+v", o)
	}
}

// A blocked start without agent ids answers no name.
func TestBlockedStartWithoutAgentIDsAnswersNothing(t *testing.T) {
	start := wire.Start{Mode: wire.ModeBlocked, Policy: wire.Policy{Rules: []wire.Rule{blockedRule("agent", "api.anthropic.com")}}}
	g := dnsgate.New(nil)
	restrictNames(g, start.Mode, startPolicy(start))
	if o := g.Answer(aQuery(t, "api.anthropic.com."), dnsgate.UDP); !o.Refused {
		t.Fatalf("%+v", o)
	}
}
