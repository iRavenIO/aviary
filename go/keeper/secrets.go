package keeper

import (
	"crypto/rand"
	"encoding/hex"
	"slices"
	"strings"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/run"
)

// secretPlan is what the helpers and the machine get for the secrets of a run. It holds no value: a keeper never has
// one.
type secretPlan struct {
	given     []pod.GivenCredential
	rules     []pod.Rule        // the rules of the run, with the secret of its host named in each
	variables map[string]string // the placeholder of each variable
}

// planOf turns the secrets of a request and the network rules of the run into what carries them out, or refuses the
// run. A secret goes to one host, on port 443, and opens no way out: the policy must allow the host already. Each
// call makes new placeholders. tails is what the placeholder of a variable ends with. rules is not changed.
func planOf(secrets []run.SecretRequest, tails map[string]string, mode string, rules []pod.Rule, deny []string) (secretPlan, error) {
	p := secretPlan{rules: slices.Clone(rules), variables: map[string]string{}}
	if len(secrets) > 0 && mode != pod.ModeAllowlist {
		return secretPlan{}, forbiddenSecret(keyMode, "A secret needs the network, and this run has none.")
	}
	names, hosts := map[string]bool{}, map[string]bool{}
	for _, s := range secrets {
		no := func(why string) (secretPlan, error) { return secretPlan{}, refused("secrets", why) }
		prefix, err := shapeOf(s)
		if err != nil {
			return secretPlan{}, err
		}
		switch {
		case names[s.Name]:
			return no("Two secrets have one name.")
		case p.variables[s.Use.Variable] != "":
			return no("Two secrets use one variable.")
		case hosts[s.Use.Hosts[0]]:
			return no("A host has one secret.")
		}
		host := s.Use.Hosts[0]
		if slices.ContainsFunc(deny, func(d string) bool { return denies(d, host) }) {
			return secretPlan{}, forbiddenSecret(keyDeny, "The policy forbids the host "+host+" of a secret.")
		}
		if !markSecrets([]run.SecretRequest{s}, p.rules) {
			return secretPlan{}, forbiddenSecret(keyAllow, "A secret needs a network rule for the host "+host+" on port 443, and the run has none.")
		}
		var random [16]byte
		_, _ = rand.Read(random[:]) // it does not fail
		ph := "avx_ph_" + s.Name + "_" + hex.EncodeToString(random[:]) + tails[s.Use.Variable]
		names[s.Name], hosts[host], p.variables[s.Use.Variable] = true, true, ph
		p.given = append(p.given, pod.GivenCredential{Slot: s.Name, Header: s.Use.Header, Prefix: prefix, Placeholder: ph, OnMac: s.OnMac})
	}
	// What the injector would not take is refused before anything starts.
	if err := (pod.InjectorConfig{Given: p.given}).Validate(); err != nil {
		return secretPlan{}, refused("secrets", "The secrets cannot be carried out.")
	}
	return p, nil
}

// markSecrets names the secret of a host in each rule that it goes with, and says whether the last secret has one. A rule
// that a person takes away from a live run takes the secret with it.
func markSecrets(secrets []run.SecretRequest, rules []pod.Rule) (marked bool) {
	for _, s := range secrets {
		marked = false
		for i := range rules {
			if r := &rules[i]; r.Host == s.Use.Hosts[0] && (r.Port == 0 || r.Port == 443) {
				r.Credential, marked = s.Name, true
			}
		}
	}
	return marked
}

// cloneBesideSecret refuses a private clone from the host of a secret. The rule of that host carries the secret, and
// it would take the place of the login of the clone. The port does not count: a host has one of the two.
func cloneBesideSecret(r run.Request) error {
	in := r.Inputs
	if len(r.Secrets) == 0 || in == nil || in.Files == nil || in.Files.Kind != run.KindGit || in.Files.KubernetesSecret == nil {
		return nil
	}
	rules, err := cloneRules(*in.Files)
	if err != nil {
		return err
	}
	for _, s := range r.Secrets {
		if slices.Contains(s.Use.Hosts, rules[0].Host) {
			return refused("secrets", "The private repository and a secret have the same host, "+rules[0].Host+
				", and its requests can carry the login of the clone or the secret, not both.")
		}
	}
	return nil
}

// secretNotes is the record of the start about the secrets of the run: their names and where they may go. It has no
// value and no digest of one.
func (k *Keeper) secretNotes() []run.Record {
	list := []map[string]any{}
	for _, s := range k.cfg.Request.Secrets { // check() and the fold let only this shape pass
		one := map[string]any{"name": s.Name, "host": s.Use.Hosts[0], "header": s.Use.Header, "variable": s.Use.Variable}
		if s.OnMac {
			one["on_mac"] = true
		} else if s.Source == nil {
			one["sealed"] = true
		} else {
			one["secret"], one["key"] = s.Source.KubernetesSecret.Name, s.Source.KubernetesSecret.Key
		}
		list = append(list, one)
	}
	if len(list) == 0 {
		return nil
	}
	return []run.Record{{ID: "secrets", Kind: "system", Summary: "The program gets placeholders for keys",
		Attrs: map[string]any{"note": "secret", "secrets": list}}}
}

// denies says whether an entry of the deny list blocks host, as the gateway reads it: a name blocks itself and every
// name under it, and *.name those under it.
func denies(entry, host string) bool {
	base, star := strings.CutPrefix(strings.ToLower(entry), "*.")
	return !star && host == base || strings.HasSuffix(host, "."+base)
}

func forbiddenSecret(key, message string) error {
	return &run.Error{Code: run.PolicyRefused, Message: message, Details: map[string]any{"key": key}}
}
