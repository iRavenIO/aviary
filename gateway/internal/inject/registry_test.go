package inject

import (
	"errors"
	"net/http"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/policy"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// Task K2: the injector dials the Mac registry cache on 127.0.0.1 at the
// port of the start message, and only for a request Decide allowed as the
// registry forward.

func (e *env) startRegistry(mode string, port int) {
	e.t.Helper()
	st := testStart(mode)
	st.RegistryPort = port
	e.send(testConfig())
	e.send(st)
	for deadline := time.Now().Add(5 * time.Second); e.srv.st.Load() == nil; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			e.t.Fatal("injector did not start")
		}
	}
}

const registryGetRaw = "GET /v2/library/python/manifests/3.12 HTTP/1.1\r\nHost: " + policy.RegistryName + "\r\n\r\n"

func TestRegistryForwardReachesTheCache(t *testing.T) {
	mac := newMacServer(t)
	e, _ := newTLSEnv(t)
	e.startRegistry(wire.ModeOpen, mac.port())
	out := e.do(header("http", policy.RegistryName, policy.RegistryVMPort, policy.RegistryRuleID, ""), registryGetRaw)
	if status(t, out) != http.StatusFound {
		t.Fatalf("answer: %q", out)
	}
	if got := mac.seen(); len(got) != 1 || got[0] != "/v2/library/python/manifests/3.12" {
		t.Fatalf("the cache saw %v", got)
	}
	if e.up.dialCount() != 0 {
		t.Fatalf("the gateway dialled elsewhere: %d", e.up.dialCount())
	}
}

// Negative: the injector decides again and refuses when the forward is off,
// when the policy does not allow the hub, and when the header names another
// rule or port. The cache is never reached.
func TestRegistryForwardInjectorRefusals(t *testing.T) {
	mac := newMacServer(t)
	cases := map[string]struct {
		mode string
		port int
		head func(int) string
		vm   int
	}{
		"registry port 0":            {wire.ModeOpen, 0, nil, policy.RegistryVMPort},
		"allowlist without the hub":  {wire.ModeAllowlist, mac.port(), nil, policy.RegistryVMPort},
		"header names a loopback id": {wire.ModeOpen, mac.port(), policy.LoopbackRuleID, policy.RegistryVMPort},
		"the cache port in the head": {wire.ModeOpen, mac.port(), nil, -1},
	}
	for name, c := range cases {
		e, _ := newTLSEnv(t)
		e.startRegistry(c.mode, c.port)
		rule := policy.RegistryRuleID
		if c.head != nil {
			rule = c.head(mac.port())
		}
		vm := c.vm
		if vm < 0 {
			vm = mac.port()
		}
		out := e.do(header("http", policy.RegistryName, vm, rule, ""), registryGetRaw)
		if got := status(t, out); got != http.StatusForbidden && got != http.StatusBadRequest {
			t.Errorf("%s: %d %q", name, got, out)
		}
	}
	if got := mac.seen(); len(got) != 0 {
		t.Fatalf("a refused request reached the cache: %v", got)
	}
}

// Negative (review of K2, S2): a set-mode that lists the registry port as a
// loopback port is refused and the injector stops.
func TestRegistryPortRefusedAsLoopbackPort(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.startRegistry(wire.ModeOpen, 5123)
	e.send(wire.SetMode{Mode: wire.ModeAgentMcp, AgentRules: []wire.Rule{}, LoopbackPorts: []int{5123}})
	if err := e.wait(); !errors.Is(err, ErrControlFrame) {
		t.Fatalf("Run: %v", err)
	}
	if p := e.srv.st.Load().pol; p.Mode != policy.ModeOpen || len(p.LoopbackPorts) != 0 {
		t.Fatalf("the policy changed: %+v", p)
	}
}
