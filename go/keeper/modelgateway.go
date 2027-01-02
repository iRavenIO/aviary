package keeper

import (
	"net/url"
	"slices"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/run"
)

// through gives the rules of a provider for a model gateway in its place. What the provider has for its own tools alone, such as
// the settings of an account, no gateway has.
func (a *agent) through(address string, rules []pod.Rule) ([]pod.Rule, error) {
	if address == "" {
		return nil, refused("secrets", "A key of a model gateway needs its address in the same request, in "+keyAgentGateway+".")
	}
	u, err := url.Parse(address)
	if err != nil || u.Scheme != "https" || u.Port() != "" {
		return nil, refused("settings", keyAgentGateway+": it is no address with https on port 443.")
	}
	if slices.Contains(a.providers(), u.Hostname()) {
		return nil, refused("settings", keyAgentGateway+": it is the provider itself. Sign in with a key of the provider.")
	}
	var out []pod.Rule
	for _, r := range rules {
		if r.Schema == "" {
			continue
		}
		r.ModelGateway = pod.ModelGateway{For: r.Host, Base: u.Path, Run: a.run}
		r.Host, r.Paths = u.Hostname(), slices.Clone(r.Paths)
		for i, p := range r.Paths {
			r.Paths[i] = u.Path + p
		}
		out = append(out, r)
	}
	if len(out) == 0 {
		return nil, refused("secrets", "The calls of this agent cannot go through a model gateway.")
	}
	return out, nil
}

// providers are the hosts at which the agent can sign in by its definition.
func (a *agent) providers() (out []string) {
	for _, slot := range a.definition.Credentials {
		out = append(out, slot.Hosts...)
	}
	return out
}

// gatewayOnly holds the settings against the way in which the run signs in. With a model gateway, by the run's own word or a policy's,
// the providers are closed, and the ceiling of the run goes along with each call.
func (a *agent) gatewayOnly(settings map[string]any) error {
	address, _ := settings[keyAgentGateway].(string)
	if address == "" && a.choices.Gateway == "" {
		return nil
	}
	if address != a.choices.Gateway {
		return &run.Error{Code: run.PolicyRefused, Message: "This run must send its model calls to the gateway " + address + ". Name this address, and sign in with a key for it.",
			Details: map[string]any{"key": keyAgentGateway}}
	}
	most, _ := settings[keyAgentCeiling].(int64)
	a.rules = slices.Clone(a.rules)
	for i := range a.rules {
		a.rules[i].ModelGateway.Ceiling = most
	}
	deny, _ := settings[keyDeny].([]string)
	deny = slices.Clone(deny)
	for _, host := range a.providers() {
		if !slices.Contains(deny, host) {
			deny = append(deny, host)
		}
	}
	settings[keyDeny] = deny
	return nil
}
