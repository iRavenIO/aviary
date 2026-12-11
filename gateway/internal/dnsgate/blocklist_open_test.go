package dnsgate

import (
	"testing"

	"github.com/miekg/dns"
	"gitlab.com/koushamad/aviary/gateway/internal/policy"
)

// Next version plan, stage D, task D1: the DNS gate and the block list in
// mode open.

func openDenyPolicy() *policy.Policy {
	return &policy.Policy{Mode: policy.ModeOpen, Deny: []string{"tracker.example.com", "*.ads.example.net"}}
}

// What the gate does today, pinned so a change is seen: a deny-listed name
// gets a pool address in mode open, with or without an open restriction,
// and the policy refuses the request made to it.
func TestOpenDenyListedNameGetsPoolAddressAndPolicyRefuses(t *testing.T) {
	p := openDenyPolicy()
	for _, restrict := range []bool{false, true} {
		g := unlimited()
		if restrict {
			g.Restrict(p)
		}
		for _, name := range []string{"tracker.example.com.", "x.ads.example.net."} {
			o := g.Answer(query(t, name, dns.TypeA), UDP)
			if o.Refused || !InPool(o.Addr) {
				t.Fatalf("restrict %v, %s: %+v", restrict, name, o)
			}
			d := policy.Decide(*p, policy.Request{Scheme: "https", Host: o.Name, Port: 443, Method: "GET", Path: "/"})
			if d.Allowed || d.Reason != policy.ReasonDenied {
				t.Fatalf("%s: the name resolved and the policy let it through: %+v", name, d)
			}
		}
	}
}

// The names the gate itself refuses keep NXDOMAIN in mode open.
func TestOpenBlockedNamesGetNXDOMAIN(t *testing.T) {
	g := unlimited()
	g.Restrict(openDenyPolicy())
	for _, name := range []string{"localhost.", "api.localhost.", "10.0.0.1.", "_srv.example.com."} {
		o := g.Answer(query(t, name, dns.TypeA), UDP)
		m := unpack(t, o.Reply)
		if !o.Refused || m.Rcode != dns.RcodeNameError || o.Addr.IsValid() {
			t.Fatalf("%s: %+v rcode %d", name, o, m.Rcode)
		}
	}
}

// A name on no list resolves to a pool address in mode open.
func TestOpenUnlistedNameResolves(t *testing.T) {
	g := unlimited()
	g.Restrict(openDenyPolicy())
	o := g.Answer(query(t, "docs.example.com.", dns.TypeA), UDP)
	if o.Refused || !InPool(o.Addr) {
		t.Fatalf("%+v", o)
	}
}
