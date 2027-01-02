package keeper

import (
	"context"
	"encoding/json"
	"errors"
	"net/netip"
	"slices"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/run"
)

func document(id, rest string) *run.PolicyDocument {
	text := "schema: 1\nkind: Policy\nid: " + id + "\nversion: 1\n" + rest
	return &run.PolicyDocument{Document: text, SHA384: run.DigestOf([]byte(text))}
}

func forced(id, keys string) *run.PolicyDocument { return document(id, "force: "+keys+"\n") }

// folded folds the two documents over the settings of a request.
func folded(t *testing.T, cluster, client *run.PolicyDocument, set string) (run.Terms, error) {
	t.Helper()
	r, _, err := run.ParseRequest([]byte(strings.TrimSuffix(request, "}") + `,"settings":{` + set + `}}`))
	if err != nil {
		t.Fatal(err)
	}
	r.Policy = client
	return settings{most: 90, cluster: cluster}.Fold(context.Background(), r)
}

func TestTheLowestLimitOfModelCallsHolds(t *testing.T) {
	t.Parallel()
	for name, c := range map[string]struct {
		cluster *run.PolicyDocument
		set     string
		calls   int
	}{
		"nobody names one":           {nil, ``, 0},
		"the request names one":      {nil, `"run.maxModelCalls":3`, 3},
		"the cluster forces one":     {forced("cluster", "{run: {maxModelCalls: 2}}"), ``, 2},
		"the cluster has a highest":  {document("cluster", "allow: {run.maxModelCalls: {max: 5}}\n"), ``, 5},
		"a request asks for less":    {document("cluster", "allow: {run.maxModelCalls: {max: 5}}\n"), `"run.maxModelCalls":4`, 4},
		"a request asks for more":    {document("cluster", "allow: {run.maxModelCalls: {max: 5}}\n"), `"run.maxModelCalls":6`, -1},
		"a request asks for nothing": {nil, `"run.maxModelCalls":0`, -1},
	} {
		terms, err := folded(t, c.cluster, nil, c.set)
		if (err != nil) != (c.calls < 0) {
			t.Errorf("%s: %v", name, err)
			continue
		}
		if err != nil {
			continue
		}
		if m, err := startMessage(terms); err != nil || terms.MaxModelCalls != c.calls || m.MaxModelCalls != c.calls {
			t.Errorf("%s: %d, the helpers get %d, %v", name, terms.MaxModelCalls, m.MaxModelCalls, err)
		}
	}
}

func TestTheFoldOfTwoPolicies(t *testing.T) {
	t.Parallel()
	low, high := "{run: {maxMinutes: 20}}", "{run: {maxMinutes: 30}}"
	blocked, open := "{run: {network: {mode: blocked}}}", "{run: {network: {mode: allowlist}}}"
	for name, c := range map[string]struct {
		cluster, client string
		minutes         int
		mode            string
	}{
		"the cluster is stricter":           {low, high, 20, pod.ModeAllowlist},
		"the client is stricter":            {high, low, 20, pod.ModeAllowlist},
		"the client can not open a lock":    {blocked, open, 60, pod.ModeBlocked},
		"the client may close what is open": {open, blocked, 60, pod.ModeBlocked},
	} {
		terms, err := folded(t, forced("cluster", c.cluster), forced("client", c.client), ``)
		if err != nil {
			t.Errorf("%s: %v", name, err)
			continue
		}
		if *terms.MaxMinutes != c.minutes || terms.Settings[keyMode] != c.mode || len(terms.Policies) != 2 {
			t.Errorf("%s: %d %v %v", name, *terms.MaxMinutes, terms.Settings[keyMode], terms.Policies)
		}
	}
	// What the cluster forces, a request can not open either.
	if terms, err := folded(t, forced("cluster", blocked), nil, `"run.network.mode":"allowlist"`); err == nil && terms.Settings[keyMode] != pod.ModeBlocked {
		t.Errorf("a request opened a lock: %v", terms.Settings[keyMode])
	}
}

func TestTheFoldWithoutADocument(t *testing.T) {
	t.Parallel()
	terms, err := folded(t, nil, nil, ``)
	if err != nil {
		t.Fatal(err)
	}
	m, err := startMessage(terms)
	if err != nil || *terms.MaxMinutes != 60 || m.Mode != pod.ModeAllowlist || len(m.Policy.Rules)+len(m.Policy.AllowPrivate)+len(m.Policy.Bypass) != 0 || len(terms.Policies) != 0 {
		t.Errorf("the defaults are not closed: %+v %+v %v", terms, m, err)
	}
}

func TestTheFoldRefusesWhatItCanNotRead(t *testing.T) {
	t.Parallel()
	good := forced("cluster", "{run: {maxMinutes: 20}}")
	wrong := *good
	wrong.SHA384 = run.DigestOf([]byte("other"))
	for name, doc := range map[string]*run.PolicyDocument{
		"an unknown key":    forced("cluster", "{run: {noSuchKey: 1}}"),
		"an unknown member": document("cluster", "other: 1\n"),
		"a broken document": document("cluster", "force: [\n"),
		"not a policy":      {Document: "x", SHA384: run.DigestOf([]byte("x"))},
		"an empty document": {Document: "", SHA384: run.DigestOf(nil)},
		"a wrong digest":    &wrong,
	} {
		for _, both := range [][2]*run.PolicyDocument{{doc, nil}, {nil, doc}} {
			if _, err := folded(t, both[0], both[1], ``); !errors.Is(err, &run.Error{Code: run.PolicyRefused}) {
				t.Errorf("%s: %v", name, err)
			}
		}
	}
	_, err := folded(t, forced("cluster", "{run: {agent: {model: a}}}"), forced("client", "{run: {agent: {model: b}}}"), ``)
	if !errors.Is(err, &run.Error{Code: run.PolicyConflict}) {
		t.Errorf("two layers that contradict: %v", err)
	}
}

// What the caller's own server closes holds here as well, and the request opens none of it again. A country is a rule that
// this place does not carry out: such a run is refused and never runs without the rule.
func TestTheFirewallOfTheCallersServer(t *testing.T) {
	t.Parallel()
	theirs := forced("acme", "{run: {network: {deny: [closed.example.com], blockAddresses: [198.51.100.0/24]}}}")
	terms, err := folded(t, nil, theirs, `"run.network.deny":[],"run.network.blockAddresses":[],"run.network.allow":["closed.example.com"]`)
	if err != nil {
		t.Fatal(err)
	}
	if deny, _ := terms.Settings[keyDeny].([]string); !slices.Contains(deny, "closed.example.com") {
		t.Errorf("the host is open: %v", terms.Settings)
	}
	if ranges, _ := terms.Settings[keyBlock].([]netip.Prefix); !slices.Contains(ranges, netip.MustParsePrefix("198.51.100.0/24")) {
		t.Errorf("the addresses are open: %v", terms.Settings)
	}
	_, err = folded(t, nil, forced("acme", "{run: {network: {blockCountries: [RU]}}}"), ``)
	if err == nil || !strings.Contains(err.Error(), "blockCountries") {
		t.Errorf("a country that nobody closes: %v", err)
	}
}

func TestExceptionsThatAreNone(t *testing.T) {
	t.Parallel()
	closed := []netip.Prefix{netip.MustParsePrefix("10.43.0.1/32")}
	good := Exception{Host: "db.team.svc", Port: 5432, Reason: "the database"}
	if err := checkExceptions([]Exception{good}, closed); err != nil {
		t.Error(err)
	}
	if checkExceptions([]Exception{good}, nil) == nil {
		t.Error("an exception without what stays closed")
	}
	for name, change := range map[string]func(*Exception){
		"a pattern":         func(e *Exception) { e.Host = "*.team.svc" },
		"an address":        func(e *Exception) { e.Host = "10.43.7.7" },
		"one label":         func(e *Exception) { e.Host = "db" },
		"the API server":    func(e *Exception) { e.Host = "kubernetes.default.svc" },
		"a kubelet":         func(e *Exception) { e.Port = 10250 },
		"its other port":    func(e *Exception) { e.Port = 10255 },
		"no port":           func(e *Exception) { e.Port = 0 },
		"no reason":         func(e *Exception) { e.Reason = "" },
		"a reason too long": func(e *Exception) { e.Reason = strings.Repeat("r", 257) },
	} {
		e := good
		change(&e)
		if checkExceptions([]Exception{e}, closed) == nil {
			t.Error(name)
		}
	}
	if checkExceptions(slices.Repeat([]Exception{good}, pod.MaxExceptions+1), closed) == nil {
		t.Error("too many")
	}
}

// Never an exception: whatever a file or a document says, these stay closed.
func TestWhatNoExceptionOpens(t *testing.T) {
	t.Parallel()
	g := &gateway{
		closed:     []netip.Prefix{netip.MustParsePrefix("10.43.0.1/32"), netip.MustParsePrefix("10.9.0.4/32")},
		ownAddress: netip.MustParseAddr("10.42.0.5"), coreHost: "core.aviary-system.svc",
		resolve: func(_ context.Context, host string) ([]netip.Addr, error) {
			if host != "core.aviary-system.svc" {
				return nil, errors.New("another name")
			}
			return []netip.Addr{netip.MustParseAddr("::ffff:10.43.9.9")}, nil
		},
	}
	got, err := g.stayClosed(context.Background(), []netip.Prefix{netip.MustParsePrefix("10.50.0.0/16")})
	if err != nil {
		t.Fatal(err)
	}
	inside := func(a string) bool {
		return slices.ContainsFunc(got, func(p string) bool { return netip.MustParsePrefix(p).Contains(netip.MustParseAddr(a)) })
	}
	for what, address := range map[string]string{
		"the API server": "10.43.0.1", "a node": "10.9.0.4", "the core": "10.43.9.9", "the keeper": "10.42.0.5",
		"a blocked address": "10.50.1.1", "link-local": "169.254.1.1", "the metadata": "169.254.169.254",
		"link-local IPv6": "fe80::1", "the metadata over IPv6": "fd00:ec2::254", "loopback": "127.0.0.1",
	} {
		if !inside(address) {
			t.Errorf("%s can be opened: %s is not in %v", what, address, got)
		}
	}
	if inside("10.43.7.7") {
		t.Error("an ordinary service is closed")
	}
	g.resolve = func(context.Context, string) ([]netip.Addr, error) { return nil, errors.New("no answer") }
	if _, err := g.stayClosed(context.Background(), nil); err == nil {
		t.Error("exceptions without the address of the core")
	}
}

// The exceptions, what stays closed and the blocked addresses of a policy reach the injector, and the log says both.
func TestTheGuardsReachTheGateway(t *testing.T) {
	t.Parallel()
	b := newBench(t, request, &guest{onStart: stays}, func(c *Config) {
		c.ClusterPolicy = forced("cluster", "{run: {network: {blockAddresses: [198.51.100.0/24]}}}")
		c.Exceptions = []Exception{{Host: "db.team.svc", Port: 5432, Reason: "the database"}}
		c.Closed = []netip.Prefix{netip.MustParsePrefix("10.43.0.1/32")}
		c.CoreHost, c.SharedNode = "10.43.9.9", true
	})
	b.until(run.Running)
	e := b.h.ends["injector"]
	e.mu.Lock()
	config := e.got[0].Body
	var blocks []any
	for _, m := range e.got {
		if m.Type == "block-ranges" {
			blocks = append(blocks, m.Body["ranges"].([]any)...)
		}
	}
	e.mu.Unlock()
	if text := marshalled(config); !strings.Contains(text, `"db.team.svc"`) || !strings.Contains(text, "198.51.100.0/24") || !strings.Contains(text, "10.43.9.9/32") || !strings.Contains(text, "10.43.0.1/32") {
		t.Errorf("the injector is told %s", text)
	}
	if !strings.Contains(marshalled(blocks), "198.51.100.0") {
		t.Errorf("the blocked addresses are not in %v", blocks)
	}
	b.cancel()
	b.over()
	log := b.core.text()
	for _, want := range []string{`"exceptions"`, `"db.team.svc"`, `"shared-node"`} {
		if !strings.Contains(log, want) {
			t.Errorf("the log has no %s", want)
		}
	}
	b.core.mu.Lock()
	defer b.core.mu.Unlock()
	if !slices.ContainsFunc(b.core.items, func(i intake.Item) bool {
		return i.Kind == intake.ItemStart && i.Start.Policy != nil && i.Start.Policy.Source == "cluster"
	}) {
		t.Error("the start marker does not name the policy of the cluster")
	}
}

func TestTheNodeRule(t *testing.T) {
	t.Parallel()
	for name, c := range map[string]struct {
		level, own, machine string
		shared, refused     bool
	}{
		"a vm on the same node":      {"vm", "10.0.0.1", "10.0.0.1", false, false},
		"no level named":             {"", "10.0.0.1", "10.0.0.1", false, false},
		"a container elsewhere":      {"container", "10.0.0.1", "10.0.0.2", false, false},
		"a container beside":         {"container", "10.0.0.1", "10.0.0.1", false, true},
		"a sandbox beside":           {"sandbox", "10.0.0.1", "10.0.0.1", false, true},
		"allowed to share":           {"container", "10.0.0.1", "10.0.0.1", true, false},
		"the machine's node unknown": {"container", "10.0.0.1", "", false, true},
		"the keeper's node unknown":  {"container", "", "10.0.0.2", false, true},
	} {
		err := sharedNodeRule(c.level, c.shared, c.own, func() string { return c.machine })()
		if (err != nil) != c.refused || err != nil && !errors.Is(err, &run.Error{Code: run.PolicyRefused}) {
			t.Errorf("%s: %v", name, err)
		}
	}
	// The keeper uses it: a machine on its node does not start.
	b := newBench(t, request, &guest{onStart: stays}, func(c *Config) { c.OwnNode = "192.0.2.10" })
	b.over()
	if b.run.State != run.Failed || b.run.Failure == nil || b.run.Failure.Code != run.PolicyRefused {
		t.Errorf("%s %+v", b.run.State, b.run.Failure)
	}
}

func marshalled(v any) string {
	b, _ := json.Marshal(v)
	return string(b)
}
