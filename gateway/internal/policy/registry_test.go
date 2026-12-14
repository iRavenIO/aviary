package policy

import (
	"strings"
	"testing"
)

const testRegistryPort = 5123

func registryReq() Request {
	return Request{Scheme: "http", Host: RegistryName, Port: RegistryVMPort, Method: "GET", Path: "/v2/library/python/manifests/3.12"}
}

func hubRule(id string) Rule {
	return Rule{ID: id, Host: RegistryUpstreamHost, Protocol: ProtocolHTTP}
}

// hubRules allows every host the cache may contact, leaving out skip.
func hubRules(skip string) []Rule {
	var out []Rule
	for _, h := range RegistryHosts() {
		if h != skip {
			out = append(out, Rule{ID: "r-" + h, Host: h, Protocol: ProtocolHTTP})
		}
	}
	return out
}

func ruleIDs(rs []Rule) []string {
	var ids []string
	for _, r := range rs {
		ids = append(ids, r.ID)
	}
	return ids
}

// Task K2: the forward is open in open mode and under an allow rule for the
// registry, and the decision carries the reserved rule id.
func TestRegistryForwardAllowed(t *testing.T) {
	for name, p := range map[string]Policy{
		"open":      {Mode: ModeOpen, RegistryPort: testRegistryPort},
		"allowlist": {Mode: ModeAllowlist, Rules: hubRules(""), RegistryPort: testRegistryPort},
		"blocked with agent rules": {Mode: ModeBlocked, Rules: hubRules(""),
			AgentRuleIDs: ruleIDs(hubRules("")), RegistryPort: testRegistryPort},
	} {
		for _, m := range []string{"GET", "HEAD"} {
			req := registryReq()
			req.Method = m
			d := Decide(p, req)
			if !d.Allowed || d.Reason != ReasonRegistry || d.RuleID != RegistryRuleID || d.Host != RegistryName || d.MaxRequestBytes != 0 {
				t.Fatalf("%s %s: %+v", name, m, d)
			}
		}
		if !HostMayBeAllowed(p, "http", RegistryName, RegistryVMPort) || !HostNamed(p, RegistryName) {
			t.Fatalf("%s: host checks closed", name)
		}
	}
}

// Negative: every way the forward must stay shut.
func TestRegistryForwardRefused(t *testing.T) {
	open := Policy{Mode: ModeOpen, RegistryPort: testRegistryPort}
	cases := map[string]struct {
		p   Policy
		req func(*Request)
	}{
		"port 0 (feature off)":          {Policy{Mode: ModeOpen}, nil},
		"allowlist without a hub rule":  {Policy{Mode: ModeAllowlist, Rules: []Rule{{ID: "gh", Host: "github.com"}}, RegistryPort: testRegistryPort}, nil},
		"wildcard rule not for the hub": {Policy{Mode: ModeAllowlist, Rules: []Rule{{ID: "w", Host: "*.docker.com"}}, RegistryPort: testRegistryPort}, nil},
		"blocked, hub is no agent rule": {Policy{Mode: ModeBlocked, Rules: []Rule{hubRule("hub")}, RegistryPort: testRegistryPort}, nil},
		"agent-mcp, hub not listed": {Policy{Mode: ModeAgentMcp, Rules: []Rule{hubRule("hub")},
			LoopbackPorts: []int{3845}, RegistryPort: testRegistryPort}, nil},
		"hub denied":           {Policy{Mode: ModeOpen, Deny: []string{RegistryUpstreamHost}, RegistryPort: testRegistryPort}, nil},
		"forward name denied":  {Policy{Mode: ModeOpen, Deny: []string{"*.aviary.internal"}, RegistryPort: testRegistryPort}, nil},
		"hub rule other path":  {Policy{Mode: ModeAllowlist, Rules: append(hubRules(RegistryUpstreamHost), Rule{ID: "hub", Host: RegistryUpstreamHost, Paths: []string{"/v2/other/**"}}), RegistryPort: testRegistryPort}, nil},
		"the helper's stats":   {open, func(r *Request) { r.Path = "/_aviary/stats" }},
		"outside the API":      {open, func(r *Request) { r.Path = "/v2x/a" }},
		"https (TLS)":          {open, func(r *Request) { r.Scheme = "https"; r.Port = 443 }},
		"other port":           {open, func(r *Request) { r.Port = testRegistryPort }},
		"CONNECT":              {open, func(r *Request) { r.Method = "CONNECT" }},
		"push (PUT)":           {open, func(r *Request) { r.Method = "PUT" }},
		"POST":                 {open, func(r *Request) { r.Method = "POST" }},
		"DELETE":               {open, func(r *Request) { r.Method = "DELETE" }},
		"PATCH":                {open, func(r *Request) { r.Method = "PATCH" }},
		"upgrade":              {open, func(r *Request) { r.WebSocket = true }},
		"a body":               {open, func(r *Request) { r.BodyBytes = 1 }},
		"traversal":            {open, func(r *Request) { r.Path = "/v2/../../etc" }},
		"escaped dot segments": {open, func(r *Request) { r.Path = "/v2/%2e%2e/x" }},
	}
	for name, c := range cases {
		req := registryReq()
		if c.req != nil {
			c.req(&req)
		}
		if d := Decide(c.p, req); d.Allowed || d.RuleID == RegistryRuleID {
			t.Errorf("%s: allowed: %+v", name, d)
		}
	}
	for _, p := range []Policy{{Mode: ModeOpen}, {Mode: ModeAllowlist, RegistryPort: testRegistryPort}} {
		if HostMayBeAllowed(p, "http", RegistryName, RegistryVMPort) || HostNamed(p, RegistryName) {
			t.Errorf("%+v: host checks open", p)
		}
	}
	if HostMayBeAllowed(open, "https", RegistryName, 443) || HostMayBeAllowed(open, "http", RegistryName, 8080) {
		t.Error("host check open for TLS or another port")
	}
}

// Negative: no rule can match the forward's name or pass for the forward,
// even a rule for the name itself in allowlist mode.
func TestRegistryNameNoRuleMatches(t *testing.T) {
	p := Policy{Mode: ModeAllowlist, Rules: []Rule{
		{ID: "r", Host: RegistryName, Methods: []string{"GET", "PUT"}},
		{ID: "w", Host: "*.aviary.internal"},
	}}
	if d := Decide(p, registryReq()); d.Allowed {
		t.Fatalf("a rule opened the forward name: %+v", d)
	}
	p.RegistryPort = testRegistryPort
	if d := Decide(p, registryReq()); d.Allowed {
		t.Fatalf("a rule for the name stood in for the hub: %+v", d)
	}
	errs := Validate(p)
	if len(errs) != 2 {
		t.Fatalf("Validate: %v, want both rules refused", errs)
	}
	for _, e := range errs {
		if !strings.Contains(e.Error(), RegistryName) {
			t.Fatalf("Validate: %v", e)
		}
	}
}

// Negative: the reserved rule id and a registry port out of range.
func TestRegistryValidate(t *testing.T) {
	for _, id := range []string{RegistryRuleID, RegistryRuleID + "-x", LoopbackRuleID(4000)} {
		if !IsReservedRuleID(id) {
			t.Errorf("%q not reserved", id)
		}
		if len(Validate(Policy{Mode: ModeOpen, Rules: []Rule{{ID: id, Host: "a.example.com"}}})) == 0 {
			t.Errorf("rule id %q validated", id)
		}
	}
	if IsReservedRuleID("mac-reg") {
		t.Error("a part of the prefix is reserved")
	}
	for _, port := range []int{-1, 80, 1023, 65536} {
		if len(Validate(Policy{Mode: ModeOpen, RegistryPort: port})) == 0 {
			t.Errorf("registry port %d validated", port)
		}
	}
	for _, port := range []int{0, 1024, 65535} {
		if errs := Validate(Policy{Mode: ModeOpen, RegistryPort: port}); len(errs) != 0 {
			t.Errorf("registry port %d: %v", port, errs)
		}
	}
	for raw, want := range map[string]bool{
		RegistryName: true, "REGISTRY.aviary.internal": true, "*.aviary.internal": true,
		LoopbackName: false, "registry.aviary.internal.evil.test": false, "*.internal": true,
	} {
		if NamesReservedHost(raw) != want {
			t.Errorf("NamesReservedHost(%q) != %v", raw, want)
		}
	}
	if !IsRegistryName("Registry.Aviary.Internal") || IsRegistryName(LoopbackName) {
		t.Error("IsRegistryName")
	}
}

// Negative (review of K2, B2): the forward is shut when the policy leaves out
// any one host the cache may contact, or always-blocks it, in every mode.
func TestRegistryForwardNeedsEveryPinnedHost(t *testing.T) {
	for _, h := range RegistryHosts() {
		for name, p := range map[string]Policy{
			"allowlist without it": {Mode: ModeAllowlist, Rules: hubRules(h), RegistryPort: testRegistryPort},
			"blocked without it": {Mode: ModeBlocked, Rules: hubRules(""), AgentRuleIDs: ruleIDs(hubRules(h)),
				RegistryPort: testRegistryPort},
			"open, always-blocked":      {Mode: ModeOpen, Deny: []string{h}, RegistryPort: testRegistryPort},
			"allowlist, always-blocked": {Mode: ModeAllowlist, Rules: hubRules(""), Deny: []string{h}, RegistryPort: testRegistryPort},
		} {
			if d := Decide(p, registryReq()); d.Allowed {
				t.Errorf("%s %s: allowed", h, name)
			} else if !strings.Contains(d.Detail, h) && d.Reason != ReasonDenied {
				t.Errorf("%s %s: %+v", h, name, d)
			}
		}
	}
	if d := Decide(Policy{Mode: ModeOpen, Deny: []string{"*.docker.com"}, RegistryPort: testRegistryPort}, registryReq()); d.Allowed {
		t.Error("a wildcard always-blocked entry over the blob hosts did not shut the forward")
	}
}

// Negative (review of K2, S2): the registry port is never reached as a
// loopback-forward port, and a policy that lists it is invalid.
func TestRegistryPortIsNoLoopbackPort(t *testing.T) {
	p := Policy{Mode: ModeAgentMcp, LoopbackPorts: []int{testRegistryPort}, RegistryPort: testRegistryPort}
	req := Request{Scheme: "http", Host: LoopbackName, Port: testRegistryPort, Method: "GET", Path: "/v2/"}
	if d := Decide(p, req); d.Allowed {
		t.Fatalf("the loopback forward reached the cache: %+v", d)
	}
	if len(Validate(p)) == 0 {
		t.Fatal("a loopback port equal to the registry port validated")
	}
	p.RegistryPort = testRegistryPort + 1
	if d := Decide(p, req); !d.Allowed {
		t.Fatalf("another port: %+v", d)
	}
}
