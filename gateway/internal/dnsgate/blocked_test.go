package dnsgate

import (
	"testing"

	"github.com/miekg/dns"
	"gitlab.com/koushamad/aviary/gateway/internal/policy"
)

// Amendment C65: in mode blocked the DNS answers only the agent's names.
func TestRestrictAnswersOnlyTheAgentsNames(t *testing.T) {
	g := unlimited()
	g.Restrict(&policy.Policy{
		Mode:         policy.ModeBlocked,
		Rules:        []policy.Rule{{ID: "agent", Host: "*.anthropic.com"}, {ID: "user", Host: "docs.example.com"}},
		AgentRuleIDs: []string{"agent"},
	})
	ok := g.Answer(query(t, "api.anthropic.com.", dns.TypeA), UDP)
	if ok.Refused || !ok.Addr.IsValid() {
		t.Fatalf("the agent's name: %+v", ok)
	}
	for _, name := range []string{"docs.example.com.", "elsewhere.example.com.", "anthropic.com."} {
		for _, qt := range []uint16{dns.TypeA, dns.TypeAAAA, dns.TypeTXT} {
			o := g.Answer(query(t, name, qt), UDP)
			m := unpack(t, o.Reply)
			if !o.Refused || o.Reason != ReasonBlockedMode || m.Rcode != dns.RcodeNameError || len(m.Answer) != 0 || o.Addr.IsValid() {
				t.Fatalf("%s type %d while blocked: %+v rcode %d", name, qt, o, m.Rcode)
			}
		}
	}
	g.Restrict(nil)
	if o := g.Answer(query(t, "docs.example.com.", dns.TypeA), UDP); o.Refused || !o.Addr.IsValid() {
		t.Fatalf("after leaving blocked: %+v", o)
	}
}

// A restriction whose mode is unknown, or that names no agent rule, answers
// no name.
func TestRestrictFailsClosed(t *testing.T) {
	for _, p := range []policy.Policy{
		{Mode: "closed", Rules: []policy.Rule{{ID: "a", Host: "api.anthropic.com"}}, AgentRuleIDs: []string{"a"}},
		{Mode: policy.ModeBlocked, Rules: []policy.Rule{{ID: "a", Host: "api.anthropic.com"}}},
	} {
		g := unlimited()
		g.Restrict(&p)
		if o := g.Answer(query(t, "api.anthropic.com.", dns.TypeA), UDP); !o.Refused {
			t.Fatalf("%+v answered %+v", p, o)
		}
	}
}
