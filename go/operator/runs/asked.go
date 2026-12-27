package runs

import (
	"encoding/json"
	"net/url"
	"path"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
)

// The settings of a request that this operator looks at itself. The keeper checks all of them.
const (
	keyAllow = "run.network.allow"
	keyMode  = "run.network.mode"
	keyUser  = "run.guest.user"
)

// textOf gives the text of a setting, or nothing.
func textOf(s v1alpha1.RunSpec, key string) (out string) {
	_ = json.Unmarshal(s.Settings[key].Raw, &out) // what is no text is not the word that is looked for
	return out
}

// asksForRoot says whether a run wants to be root in its machine: by its setting, or by a command that begins with a
// program for it. A program that tries it later gets the error of the kernel.
func asksForRoot(s v1alpha1.RunSpec) bool {
	if textOf(s, keyUser) == "root" {
		return true
	}
	return len(s.Program.Argv) > 0 && slices.Contains([]string{"sudo", "su", "doas"}, path.Base(string(s.Program.Argv[0])))
}

// needed are the exceptions that this run would use: those whose name is on its list of hosts, and the one of the
// repository that it clones. A pattern counts when it can mean the name, so too many are found and never too few.
func needed(s v1alpha1.RunSpec, open []v1alpha1.GuardException) (out []v1alpha1.GuardException, err error) {
	var list []string
	if textOf(s, keyMode) != "blocked" {
		var rules []json.RawMessage
		_ = json.Unmarshal(s.Settings[keyAllow].Raw, &rules) // the keeper refuses what is no list
		for _, raw := range rules {
			var pattern string
			if json.Unmarshal(raw, &pattern) != nil {
				var rule struct{ ID, Host string }
				if json.Unmarshal(raw, &rule) != nil || rule.Host == "" {
					// What is found so far stays: the network rules come from it at each pass.
					err = refuse("start_failed", "The rule %q of %s has no host.", cut(rule.ID, 64), keyAllow)
					continue
				}
				pattern = rule.Host
			}
			list = append(list, pattern)
		}
	}
	var clone *url.URL
	if s.Inputs != nil && s.Inputs.Files != nil && s.Inputs.Files.URL != "" {
		clone, _ = url.Parse(s.Inputs.Files.URL)
	}
	plain := func(host string) string { return strings.TrimRight(strings.ToLower(strings.TrimSpace(host)), ".") }
	for _, e := range open {
		host := string(e.Host)
		listed := slices.ContainsFunc(list, func(pattern string) bool {
			name, _, _ := strings.Cut(plain(pattern), ":") // a port does not matter here
			all := strings.ReplaceAll(regexp.QuoteMeta(plain(name)), `\*`, ".*")
			hit, err := regexp.MatchString("^(?:"+all+")$", host)
			return err != nil || hit
		})
		if clone != nil && plain(clone.Hostname()) == host {
			port := clone.Port()
			listed = listed || port == strconv.Itoa(int(e.Port)) || port == "" && e.Port == 443
		}
		if listed {
			out = append(out, e)
		}
	}
	return out, err
}
