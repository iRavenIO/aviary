package keeper

import (
	"net/url"
	"slices"
	"strconv"
	"strings"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/run"
)

// Limits of the rules that a keeper makes itself.
const (
	cloneBytes = 16 << 20 // a fetch of many branches names each of them
	ruleBytes  = 1 << 20  // the largest request of a rule, as in schemas/rule.schema.json
)

func refused(member, reason string) *run.Error {
	return &run.Error{Code: run.NotOffered, Message: reason, Details: map[string]any{"member": member, "reason": reason}}
}

// startMessage turns the terms of a run into what the helpers get.
func startMessage(t run.Terms) (pod.Start, error) {
	mode, _ := t.Settings[keyMode].(string)
	rules, _ := t.Settings[keyAllow].([]pod.Rule)
	deny, _ := t.Settings[keyDeny].([]string)
	m := pod.Start{Mode: mode, Names: []string{}, Policy: pod.Policy{Rules: append([]pod.Rule{}, rules...), Deny: append([]string{}, deny...), AllowPrivate: []string{}, Bypass: []string{}}, MaxModelCalls: t.MaxModelCalls}
	m.Fold, _ = t.Settings[keyAgentFold].(string)
	for _, r := range rules {
		m.Names = append(m.Names, r.Host)
	}
	slices.Sort(m.Names)
	m.Names = slices.Compact(m.Names)
	if err := m.Validate(); err != nil {
		// The error names the place in the message, never the caller's text.
		return pod.Start{}, refused("settings", "The network settings cannot be carried out.")
	}
	return m, nil
}

// cloneRules allow what a clone of this one repository needs, and no push. The run's own rules need not name the host;
// one that is denied stays denied.
func cloneRules(in run.FilesInput) ([]pod.Rule, error) {
	bad := func() ([]pod.Rule, error) {
		return nil, &run.Error{Code: run.InvalidRequest, Message: "The address of the repository cannot be used.", Details: map[string]any{"member": "inputs.files.url"}}
	}
	u, err := url.Parse(in.URL)
	if err != nil || u.Scheme != "https" || u.User != nil || u.Host == "" || u.RawQuery != "" || u.Fragment != "" ||
		strings.ContainsAny(u.Host+u.EscapedPath(), "*%") || strings.Trim(u.Path, "/") == "" {
		return bad() // a star is a pattern in a rule
	}
	port := 443
	if u.Port() != "" {
		if port, err = strconv.Atoi(u.Port()); err != nil {
			return bad()
		}
	}
	path := strings.TrimRight(u.Path, "/")
	rules := []pod.Rule{
		{ID: "files-git-refs", Methods: []string{"GET"}, Paths: []string{path + "/info/refs"}},
		{ID: "files-git-fetch", Methods: []string{"POST"}, Paths: []string{path + "/git-upload-pack"}},
	}
	for i := range rules {
		r := &rules[i]
		r.Name, r.Protocol, r.Host, r.Port, r.MaxRequestBytes = "The clone of the run", "http", strings.ToLower(u.Hostname()), port, cloneBytes
		if r.Validate() != nil {
			return bad()
		}
	}
	return rules, nil
}
