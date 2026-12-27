package keeper

import (
	"context"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/run"
)

const cluster = `"source":{"kubernetes_secret":{"name":"keys","key":"value"}}`

func secretJSON(name, host, variable, more string) string {
	return `{"name":"` + name + `","use":{"hosts":["` + host + `"],"header":"x-api-key","variable":"` + variable + `"` + more + `},` + cluster + `}`
}

func withSecrets(settings string, secrets ...string) string {
	return strings.TrimSuffix(request, "}") + `,"secrets":[` + strings.Join(secrets, ",") + `],"settings":{` + settings + `}}`
}

func fold(t *testing.T, body string) (run.Terms, run.Request, error) {
	t.Helper()
	req, _, err := run.ParseRequest([]byte(body))
	if err != nil {
		t.Fatal(err)
	}
	terms, err := settings{most: 60}.Fold(context.Background(), req)
	return terms, req, err
}

func TestARunIsRefusedForTheShapeOfItsSecrets(t *testing.T) {
	const allow = `"run.network.allow":["api.example.com","b.example.com"]`
	a := secretJSON("a", "api.example.com", "A", "")
	for name, c := range map[string]struct{ body, says string }{
		"no rule for the host":  {withSecrets(`"run.network.allow":["b.example.com"]`, a), "api.example.com"},
		"no rule at all":        {withSecrets("", a), "api.example.com"},
		"a rule with a star":    {withSecrets(`"run.network.allow":["*.example.com"]`, a), "api.example.com"},
		"another port":          {withSecrets(`"run.network.allow":["api.example.com:8443"]`, a), "api.example.com"},
		"a denied host":         {withSecrets(allow+`,"run.network.deny":["api.example.com"]`, a), "forbids"},
		"a denied domain":       {withSecrets(allow+`,"run.network.deny":["example.com"]`, a), "forbids"},
		"a denied pattern":      {withSecrets(allow+`,"run.network.deny":["*.example.com"]`, a), "forbids"},
		"no network":            {withSecrets(allow+`,"run.network.mode":"blocked"`, a), "network"},
		"a second host":         {withSecrets(allow, strings.Replace(a, `"api.example.com"`, `"api.example.com","b.example.com"`, 1)), "one host"},
		"an address":            {withSecrets(`"run.network.allow":["192.0.2.1"]`, secretJSON("a", "192.0.2.1", "A", "")), "cannot"},
		"two for one host":      {withSecrets(allow, a, secretJSON("b", "api.example.com", "B", "")), "one secret"},
		"two with one name":     {withSecrets(allow, a, secretJSON("a", "b.example.com", "B", "")), "name"},
		"two in one variable":   {withSecrets(allow, a, secretJSON("b", "b.example.com", "A", "")), "variable"},
		"no variable":           {withSecrets(allow, strings.Replace(a, `,"variable":"A"`, "", 1)), "variable"},
		"a slot":                {withSecrets(allow, `{"name":"a","use":{"slot":"model","choice":"key"},`+cluster+`}`), "slot"},
		"text behind the value": {withSecrets(allow, secretJSON("a", "api.example.com", "A", `,"format":"{secret} x"`)), "format"},
		"a long prefix":         {withSecrets(allow, secretJSON("a", "api.example.com", "A", `,"format":"`+strings.Repeat("p", 40)+`{secret}"`)), "cannot"},
		"a sealed one":          {withSecrets(allow, strings.Replace(a, ","+cluster, "", 1)), "secret set"},
	} {
		_, _, err := fold(t, c.body)
		if err == nil || !strings.Contains(err.Error()+detail(err), c.says) {
			t.Errorf("%s: %v %s", name, err, detail(err))
		}
	}
}

func detail(err error) string {
	if e, is := err.(*run.Error); is {
		r, _ := e.Details["reason"].(string)
		return r
	}
	return ""
}

func TestThePlanOfASecret(t *testing.T) {
	rules := `"run.network.allow":[{"id":"model","host":"api.example.com","methods":["POST"],"paths":["/v1"]},` +
		`{"id":"port","host":"api.example.com","port":443},{"id":"other","host":"api.example.com","port":8443},` +
		`{"id":"star","host":"*.example.com"},{"id":"b","host":"b.example.com"}]`
	terms, req, err := fold(t, withSecrets(rules, secretJSON("a", "api.example.com", "KEY", `,"format":"Bearer {secret}"`)))
	if err != nil {
		t.Fatal(err)
	}
	start, err := startMessage(terms)
	if err != nil {
		t.Fatal(err)
	}
	p, err := planOf(req.Secrets, start.Mode, start.Policy.Rules, start.Policy.Deny)
	if err != nil {
		t.Fatal(err)
	}
	var marked []string
	for _, r := range p.rules {
		if r.Credential != "" {
			marked = append(marked, r.ID+"="+r.Credential)
		}
	}
	if slices.Sort(marked); !slices.Equal(marked, []string{"model=a", "port=a"}) {
		t.Errorf("marked %v", marked)
	}
	if slices.ContainsFunc(start.Policy.Rules, func(r pod.Rule) bool { return r.Credential != "" }) {
		t.Error("the rules of the caller were changed")
	}
	if len(p.given) != 1 || p.given[0].Slot != "a" || p.given[0].Header != "x-api-key" || p.given[0].Prefix != "Bearer " {
		t.Fatalf("%+v", p.given)
	}
	ph := p.given[0].Placeholder
	if !regexp.MustCompile(`^avx_ph_a_[0-9a-f]{32}$`).MatchString(ph) || len(p.variables) != 1 || p.variables["KEY"] != ph {
		t.Errorf("%q %v", ph, p.variables)
	}
	if again, _ := planOf(req.Secrets, start.Mode, start.Policy.Rules, start.Policy.Deny); again.given[0].Placeholder == ph {
		t.Error("two runs would get one placeholder")
	}
	// Without secrets nothing is changed.
	if p, err := planOf(nil, start.Mode, start.Policy.Rules, start.Policy.Deny); err != nil || len(p.given) > 0 || len(p.variables) > 0 {
		t.Error(p, err)
	}
}

func TestAPrivateCloneFromTheHostOfASecretIsRefused(t *testing.T) {
	const allow = `"run.network.allow":["git.example.com","api.example.com"]`
	with := func(url, login, secretHost string) error {
		body := withSecrets(allow, secretJSON("a", secretHost, "A", ""))
		body = strings.TrimSuffix(body, "}") + `,"inputs":{"files":{"kind":"git","url":"` + url + `"` + login + `}}}`
		_, _, err := fold(t, body)
		return err
	}
	const login = `,"kubernetes_secret":{"name":"git","key":"token"}`
	for _, url := range []string{"https://git.example.com/a/b.git", "https://GIT.example.com:8443/a/b.git"} {
		if err := with(url, login, "git.example.com"); err == nil || !strings.Contains(detail(err), "same host, git.example.com") {
			t.Errorf("%s: %v %s", url, err, detail(err))
		}
	}
	if err := with("https://git.example.com/a/b.git", login, "api.example.com"); err != nil {
		t.Errorf("another host: %v %s", err, detail(err))
	}
	if err := with("https://git.example.com/a/b.git", "", "git.example.com"); err != nil {
		t.Errorf("a public clone: %v %s", err, detail(err))
	}
}
