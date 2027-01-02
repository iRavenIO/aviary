package keeper

import (
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// An agent whose sign-in stays on the Mac gets a placeholder, the run waits for no value, and the injector knows that it has none.
func TestASignInThatStaysOnTheMac(t *testing.T) {
	t.Parallel()
	of := func(name, slot, choice, channels string) (*agent, run.Request, error) {
		r, _, err := run.ParseRequest([]byte(`{"program":{"kind":"agent","agent":"` + name + `"},"interaction":"terminal","life":"session",
			"line":{"pin":"sha384:` + strings.Repeat("ab", 48) + `","channels":[` + channels + `]},
			"secrets":[{"name":"model","use":{"slot":"` + slot + `","choice":"` + choice + `"}}]}`))
		if err != nil {
			t.Fatal(err)
		}
		a, err := agentOf(r, agentsHere)
		if err != nil {
			t.Fatal(err)
		}
		r.Secrets, err = a.signIn(r.Secrets, r.Line, r.Settings)
		return a, r, err
	}
	for name, c := range map[string]struct{ slot, choice, host string }{
		"claude-code": {"anthropic", "claude-code-mac", "api.anthropic.com"}, "codex": {"openai-chatgpt", "chatgpt-mac", "chatgpt.com"},
	} {
		if _, _, err := of(name, c.slot, c.choice, `"files"`); err == nil {
			t.Errorf("%s: a line without calls to the model is enough", name)
		}
		a, r, err := of(name, c.slot, c.choice, `"model"`)
		if err != nil {
			t.Fatal(name, err)
		}
		if s := r.Secrets[0]; !s.OnMac || s.Use.Hosts[0] != c.host {
			t.Errorf("%s: %+v", name, s)
		}
		p, err := planOf(r.Secrets, a.tails(), pod.ModeAllowlist, a.rules, nil)
		if err != nil {
			t.Fatal(name, err)
		}
		if !p.given[0].OnMac || len(p.variables) != 1 {
			t.Errorf("%s: %+v", name, p)
		}
		s, err := a.start("", p.variables)
		if err != nil {
			t.Fatal(name, err)
		}
		form, err := a.formFor(s.Environment)
		if err != nil || len(form) > link.MaxForm {
			t.Fatal(name, len(form), err)
		}
		if name == "claude-code" {
			if form != a.form {
				t.Errorf("another form: %s", form)
			}
			continue
		}
		var f struct {
			Home []struct{ Path, Join, Seed string }
		}
		if err := json.Unmarshal([]byte(form), &f); err != nil || len(f.Home) != 1 || f.Home[0].Path != ".codex/auth.json" {
			t.Fatal(form, err)
		}
		var auth struct {
			Tokens map[string]string `json:"tokens"`
		}
		if err := json.Unmarshal([]byte(f.Home[0].Seed), &auth); err != nil {
			t.Fatal(err)
		}
		token := auth.Tokens["access_token"]
		parts := strings.Split(token, ".")
		if token != p.given[0].Placeholder || len(parts) != 3 {
			t.Fatalf("the token %q, the placeholder %q", token, p.given[0].Placeholder)
		}
		if claims, err := base64.RawURLEncoding.DecodeString(parts[1]); err != nil || string(claims) != `{"exp":4102444800}` {
			t.Errorf("%s, %v", claims, err)
		}
	}
}
