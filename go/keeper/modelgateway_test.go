package keeper

import (
	"context"
	"errors"
	"maps"
	"net/url"
	"slices"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/run"
)

const gatewayAddress = "https://models.example.com/huginn"

// behindGateway folds a request of an agent that signs in by choice and names an address, "" for none.
func behindGateway(t *testing.T, id, slot, choice, address string, doc *run.PolicyDocument) (*agent, []run.SecretRequest, run.Terms, error) {
	t.Helper()
	set := `{"run.agent.modelGateway.ceiling":500}`
	if address != "" {
		set = `{"run.agent.modelGateway.ceiling":500,"run.agent.modelGateway.address":"` + address + `"}`
	}
	hosts := ""
	if choice == "gateway-key" && address != "" {
		if u, err := url.Parse(address); err == nil {
			hosts = `,"hosts":["` + u.Hostname() + `"]`
		}
	}
	r, _, err := run.ParseRequest([]byte(strings.TrimSuffix(agentBody(id, "terminal", set, ""), "}") + `,"secrets":[{"name":"k","use":{"slot":"` + slot + `","choice":"` + choice + `"` + hosts + `}}]}`))
	if err != nil {
		t.Fatal(err)
	}
	a, err := agentOf(r, agentsHere)
	if err != nil {
		t.Fatal(err)
	}
	a.run = "run_A"
	secrets, err := a.signIn(r.Secrets, nil, r.Settings)
	if err != nil {
		return a, nil, run.Terms{}, err
	}
	r.Secrets = secrets
	terms, err := settings{most: 60, agent: a, cluster: doc}.Fold(context.Background(), r)
	return a, secrets, terms, err
}

// The injector opens a key only for the host that its owner sealed it to, so a request names that host, and no other.
func TestAKeyOfAModelGatewayNamesItsHost(t *testing.T) {
	t.Parallel()
	for name, c := range map[string]struct {
		choice, hosts string
		taken         bool
	}{
		"its host":            {"gateway-key", `,"hosts":["models.example.com"]`, true},
		"no host":             {"gateway-key", "", false},
		"another host":        {"gateway-key", `,"hosts":["evil.example.com"]`, false},
		"a key of a provider": {"api-key", `,"hosts":["evil.example.com"]`, false},
	} {
		set := `{"run.agent.modelGateway.address":"` + gatewayAddress + `"}`
		r, _, err := run.ParseRequest([]byte(strings.TrimSuffix(agentBody("claude-code", "terminal", set, ""), "}") +
			`,"secrets":[{"name":"k","use":{"slot":"anthropic","choice":"` + c.choice + `"` + c.hosts + `}}]}`))
		if err != nil {
			t.Fatal(name, err)
		}
		a, err := agentOf(r, agentsHere)
		if err != nil {
			t.Fatal(name, err)
		}
		if _, err = a.signIn(r.Secrets, nil, r.Settings); (err == nil) != c.taken {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func TestAnAgentBehindAModelGateway(t *testing.T) {
	t.Parallel()
	for id, c := range map[string]struct{ slot, provider, path, variable, said string }{
		"claude-code": {"anthropic", "api.anthropic.com", "/huginn/v1/messages", "ANTHROPIC_AUTH_TOKEN", ""},
		"codex":       {"openai", "api.openai.com", "/huginn/v1/responses", "AVIARY_MODEL_GATEWAY_KEY", `base_url="` + gatewayAddress + `/v1"`},
	} {
		a, secrets, terms, err := behindGateway(t, id, c.slot, "gateway-key", gatewayAddress, nil)
		if err != nil {
			t.Fatal(id, err)
		}
		if u := secrets[0].Use; !slices.Equal(u.Hosts, []string{"models.example.com"}) || u.Header != "authorization" || u.Variable != c.variable {
			t.Errorf("%s: the key goes to %+v", id, u)
		}
		start, err := startMessage(terms)
		if err != nil {
			t.Fatal(err)
		}
		if !slices.Equal(start.Names, []string{"models.example.com"}) || !slices.Contains(start.Policy.Deny, c.provider) {
			t.Errorf("%s: open %q, closed %q", id, start.Names, start.Policy.Deny)
		}
		found := false
		for _, r := range start.Policy.Rules {
			g := r.ModelGateway
			if g.For != c.provider || g.Base != "/huginn" || g.Run != "run_A" || g.Ceiling != 500 || r.Schema == "" {
				t.Errorf("%s: %+v", id, r)
			}
			found = found || slices.Equal(r.Paths, []string{c.path})
		}
		if !found {
			t.Errorf("%s: no rule for %s", id, c.path)
		}
		s, err := a.start("", map[string]string{"ANTHROPIC_BASE_URL": "https://elsewhere.example.com"})
		if err != nil {
			t.Fatal(err)
		}
		if c.said != "" && !strings.Contains(strings.Join(s.Argv, " "), c.said) || id == "claude-code" && s.Environment["ANTHROPIC_BASE_URL"] != gatewayAddress {
			t.Errorf("%s starts with %q %v", id, s.Argv, slices.Sorted(maps.Keys(s.Environment)))
		}
		plan, err := planOf(secrets, a.tails(), pod.ModeAllowlist, start.Policy.Rules, start.Policy.Deny)
		if err != nil || len(plan.given) != 1 {
			t.Errorf("%s: %v", id, err)
		}
	}
}

// A key goes to the address that its owner named and to no other, also when a policy names one.
func TestTheAddressOfAModelGateway(t *testing.T) {
	t.Parallel()
	force := func(address string) *run.PolicyDocument {
		return forced("gateway", "{run: {agent: {modelGateway: {address: \""+address+"\"}}}}")
	}
	for name, c := range map[string]struct {
		choice, address string
		doc             *run.PolicyDocument
		code            run.Code
	}{
		"a key without an address":             {"gateway-key", "", nil, run.NotOffered},
		"an address and a key of the provider": {"api-key", gatewayAddress, nil, run.PolicyRefused},
		"a policy and a key of the provider":   {"api-key", "", force(gatewayAddress), run.PolicyRefused},
		"a policy with another address":        {"gateway-key", gatewayAddress, force("https://other.example.com"), run.PolicyRefused},
		"the provider as the gateway":          {"gateway-key", "https://api.anthropic.com", nil, run.NotOffered},
		"an address without https":             {"gateway-key", "http://models.example.com", nil, run.NotOffered},
		"the address that the policy names":    {"gateway-key", gatewayAddress, force(gatewayAddress), ""},
	} {
		_, _, _, err := behindGateway(t, "claude-code", "anthropic", c.choice, c.address, c.doc)
		if c.code == "" && err != nil || c.code != "" && !errors.Is(err, &run.Error{Code: c.code}) {
			t.Errorf("%s: %v", name, err)
		}
	}
}
