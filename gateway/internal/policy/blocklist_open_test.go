package policy

import (
	"net/netip"
	"testing"
)

// Next version plan, stage D, task D1: in mode open the block list
// (run.network.deny), the blocked names and the blocked addresses hold, and
// every other host passes.

func openPolicy(deny ...string) Policy {
	return Policy{Mode: ModeOpen, Deny: deny}
}

func openGet(host string) Request {
	return Request{Scheme: "https", Host: host, Port: 443, Method: "GET", Path: "/", BodyBytes: 0}
}

func TestOpenDenyListedNameIsRefused(t *testing.T) {
	p := openPolicy("tracker.example.com", "*.ads.example.net")
	for _, host := range []string{
		"tracker.example.com",
		"TRACKER.example.com.",
		// An exact entry also covers every name under it (matchDeny).
		"cdn.tracker.example.com",
	} {
		d := Decide(p, openGet(host))
		if d.Allowed || d.Reason != ReasonDenied {
			t.Fatalf("%s in open mode: %+v, want %q", host, d, ReasonDenied)
		}
	}
}

func TestOpenWildcardDenyRefusesEverySubdomain(t *testing.T) {
	p := openPolicy("*.ads.example.net")
	for _, host := range []string{"x.ads.example.net", "a.b.c.ads.example.net"} {
		for _, scheme := range []string{"http", "https"} {
			req := openGet(host)
			req.Scheme = scheme
			if scheme == "http" {
				req.Port = 80
			}
			d := Decide(p, req)
			if d.Allowed || d.Reason != ReasonDenied {
				t.Fatalf("%s://%s in open mode: %+v", scheme, host, d)
			}
		}
	}
	// The label boundary holds, and a wildcard does not cover its base.
	for _, host := range []string{"ads.example.net", "badads.example.net"} {
		if d := Decide(p, openGet(host)); !d.Allowed || d.Reason != ReasonOpenMode {
			t.Fatalf("%s should pass in open mode: %+v", host, d)
		}
	}
}

// A rule that allows a host never lifts the block list in open mode.
func TestOpenDenyWinsOverARule(t *testing.T) {
	p := openPolicy("api.example.com")
	p.Rules = []Rule{{ID: "r", Host: "api.example.com", Methods: []string{"GET"}}}
	if d := Decide(p, openGet("api.example.com")); d.Allowed || d.Reason != ReasonDenied {
		t.Fatalf("rule beat the deny list: %+v", d)
	}
}

func TestOpenBlockedAddressIsRefused(t *testing.T) {
	p := openPolicy()
	for _, host := range []string{
		"127.0.0.1", "10.1.2.3", "192.168.0.1", "172.16.5.5", "169.254.169.254",
		"[::1]", "[fe80::1]", "[::ffff:10.0.0.1]", "0.0.0.0", "100.64.0.1",
	} {
		d := Decide(p, openGet(host))
		if d.Allowed || d.Reason != ReasonBlockedAddress {
			t.Fatalf("%s in open mode: %+v, want %q", host, d, ReasonBlockedAddress)
		}
	}
	// A public address passes in open mode; allowlist mode wants a name.
	if d := Decide(p, openGet("93.184.216.34")); !d.Allowed {
		t.Fatalf("public address in open mode: %+v", d)
	}
}

// An address on the deny list is refused even though it is public.
func TestOpenDeniedPublicAddressIsRefused(t *testing.T) {
	p := openPolicy("93.184.216.34")
	if errs := Validate(p); len(errs) != 0 {
		t.Skipf("an address is not a valid deny entry here: %v", errs)
	}
	if d := Decide(p, openGet("93.184.216.34")); d.Allowed {
		t.Fatalf("denied address passed: %+v", d)
	}
}

func TestOpenAllowPrivateDoesNotOpenDenyListedName(t *testing.T) {
	p := openPolicy("printer.lan.example")
	p.AllowPrivate = []netip.Prefix{netip.MustParsePrefix("192.168.1.0/24")}
	if d := Decide(p, openGet("printer.lan.example")); d.Allowed || d.Reason != ReasonDenied {
		t.Fatalf("%+v", d)
	}
}

func TestOpenBlockedNameIsRefused(t *testing.T) {
	for _, host := range []string{"localhost", "api.localhost"} {
		if d := Decide(openPolicy(), openGet(host)); d.Allowed || d.Reason != ReasonBlockedName {
			t.Fatalf("%s: %+v", host, d)
		}
	}
}

// A deny entry that cannot be read blocks every request, in open mode too.
func TestOpenUnreadableDenyBlocksEverything(t *testing.T) {
	if d := Decide(openPolicy("bad host"), openGet("docs.example.com")); d.Allowed || d.Reason != ReasonInvalidDeny {
		t.Fatalf("%+v", d)
	}
}

func TestOpenHostOnNoListIsAllowed(t *testing.T) {
	p := openPolicy("tracker.example.com", "*.ads.example.net")
	for _, host := range []string{"docs.example.com", "example.org", "github.com"} {
		d := Decide(p, openGet(host))
		if !d.Allowed || d.Reason != ReasonOpenMode {
			t.Fatalf("%s in open mode: %+v", host, d)
		}
	}
}

// HostMayBeAllowed, used by the live switch and the bypass list, honours the
// deny list as well.
func TestOpenDenyListHoldsForHostMayBeAllowed(t *testing.T) {
	p := openPolicy("*.ads.example.net")
	p.Rules = []Rule{{ID: "r", Host: "*.example.net"}}
	if HostMayBeAllowed(p, "https", "x.ads.example.net", 443) {
		t.Fatal("deny-listed host may be allowed")
	}
	if !HostMayBeAllowed(p, "https", "x.example.net", 443) {
		t.Fatal("control: a rule host should be allowed")
	}
}
