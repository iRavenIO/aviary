package keeper

import (
	"context"
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

const agentsHere = "../../apps/Aviary/Resources/agents"

func withAgents(c *Config) { c.Agents = agentsHere }

func agentBody(id, interaction, settings, prompt string) string {
	body := map[string]any{"program": map[string]any{"kind": "agent", "agent": id}, "interaction": interaction, "life": "task"}
	if settings != "" {
		body["settings"] = json.RawMessage(settings)
	}
	if prompt != "" {
		body["inputs"] = map[string]any{"prompt": map[string]any{"bytes": len(prompt), "digest": run.DigestOf([]byte(prompt))}}
	}
	b, _ := json.Marshal(body)
	return string(b)
}

func TestAnAgentStarts(t *testing.T) {
	t.Parallel()
	const prompt = "--say\nhello"
	for name, one := range map[string]struct {
		id, interaction, settings string
		want                      []string
	}{
		"with nobody there": {"claude-code", "none", `{"run.agent.model":"opus","run.agent.skipPermissions":true,"run.agent.args":["--verbose"]}`, []string{"claude", "-p", "--dangerously-skip-permissions", "--model", "opus", "--verbose", "--", prompt}},
		"with a terminal":   {"codex", "terminal", `{"run.agent.effort":"high"}`, []string{"codex", "high", "--", prompt}},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			starts := make(chan link.Start, 1)
			g := &guest{onStart: func(g *guest, s link.Start) {
				starts <- s
				o := g.open(link.OutputChannel, link.MainExec)
				if s.Input {
					g.open(link.InputChannel, link.MainExec)
				} else {
					_ = g.open(link.ErrorChannel, link.MainExec).CloseWrite()
				}
				g.send(link.Started{ID: link.MainExec})
				_ = o.CloseWrite()
				g.mu.Lock()
				g.over = true
				g.mu.Unlock()
				g.send(link.Exited{ID: link.MainExec})
			}}
			b := newBench(t, agentBody(one.id, one.interaction, one.settings, prompt), g, withAgents)
			b.until(run.Waiting)
			if _, err := b.k.Driver().PutInput(context.Background(), run.InputPrompt, 0, []byte(prompt)); err != nil {
				t.Fatal(err)
			}
			s := <-starts
			at := 0
			for _, word := range one.want { // in this order; the definition may have more
				i := slices.IndexFunc(s.Argv[at:], func(a string) bool { return a == word || strings.HasSuffix(a, "="+word) })
				if i < 0 {
					t.Fatalf("%q is not in its place: %q", word, s.Argv)
				}
				at += i + 1
			}
			if at != len(s.Argv) || s.Argv[0] != one.want[0] {
				t.Errorf("%q", s.Argv)
			}
			if has := slices.Contains(s.Env, "TERM="+terminalName); has != (one.interaction == "terminal") || has != (s.Terminal != nil) {
				t.Errorf("the terminal: %v %q", s.Terminal, s.Env)
			}
			if (one.id == "claude-code") != strings.Contains(s.Form, `".claude.json"`) {
				t.Errorf("the form: %q", s.Form)
			}
			if got := b.k.calls.main.about.Argv; !slices.Equal(got, []string{one.id}) {
				t.Errorf("the list of programs names %q", got)
			}
			b.over()
			if strings.Contains(b.core.text(), "hello") {
				t.Error("the prompt is in the log")
			}
		})
	}
}

func TestAnAgentThatCannotStart(t *testing.T) {
	t.Parallel()
	for name, body := range map[string]string{
		"another agent":   agentBody("nobody", "terminal", "", ""),
		"a way out":       strings.Replace(agentBody("nobody", "terminal", "", ""), "nobody", "../agents/codex", 1),
		"a longer prompt": agentBody("codex", "terminal", "", strings.Repeat("a", maxAgentPrompt+1)),
	} {
		r, _, err := run.ParseRequest([]byte(body))
		if err != nil {
			continue // the contract refuses it before
		}
		if _, err := agentOf(r, agentsHere); !errors.Is(err, &run.Error{Code: run.NotOffered}) {
			t.Errorf("%s: %v", name, err)
		}
	}
	r, _, err := run.ParseRequest([]byte(agentBody("claude-code", "none", "", "x")))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := agentOf(r, ""); !errors.Is(err, &run.Error{Code: run.NotOffered}) {
		t.Errorf("a keeper without definitions: %v", err)
	}
	asRoot, _, err := run.ParseRequest([]byte(agentBody("codex", "terminal", `{"run.guest.user":"root"}`, "")))
	if err != nil {
		t.Fatal(err)
	}
	if err := (Config{Request: asRoot, Root: true, Run: run.Run{Level: "container"}}).check(); !errors.Is(err, &run.Error{Code: run.NotOffered}) {
		t.Errorf("an agent as root: %v", err)
	}
	for name, value := range map[string]string{
		"an effort it does not have": `{"run.agent.effort":"endless"}`, "a model that is an option": `{"run.agent.model":"--yes"}`,
		"a sign-in it does not have": `{"run.agent.signIn":"other"}`, "a key that nothing does yet": `{"run.agent.hookSet":"lean"}`,
	} {
		r, _, err := run.ParseRequest([]byte(agentBody("claude-code", "none", value, "x")))
		if err != nil {
			t.Errorf("%s: %v", name, err)
			continue
		}
		a, err := agentOf(r, agentsHere)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := (settings{most: 60, agent: a}).Fold(context.Background(), r); err == nil {
			t.Errorf("%s was taken", name)
		}
	}
}

func TestTheSignInOfAnAgent(t *testing.T) {
	t.Parallel()
	of := func(id, secrets string) (*agent, []run.SecretRequest, error) {
		r, _, err := run.ParseRequest([]byte(strings.TrimSuffix(agentBody(id, "terminal", "", ""), "}") + `,"secrets":[` + secrets + `]}`))
		if err != nil {
			t.Fatal(err)
		}
		a, err := agentOf(r, agentsHere)
		if err != nil {
			t.Fatal(err)
		}
		out, err := a.signIn(r.Secrets, r.Line, r.Settings)
		if err == nil && r.Secrets[0].Use.Slot == "" {
			t.Error("the request was changed")
		}
		return a, out, err
	}
	a, got, err := of("codex", `{"name":"a","use":{"slot":"openai","choice":"api-key"}}`)
	if err != nil {
		t.Fatal(err)
	}
	if u := got[0].Use; !slices.Equal(u.Hosts, []string{"api.openai.com"}) || u.Header != "authorization" || u.Format != "Bearer {secret}" || u.Variable != "OPENAI_API_KEY" || u.Slot != "" {
		t.Errorf("%+v", u)
	}
	if err := a.take(map[string]any{}, nil); err != nil {
		t.Fatal(err)
	}
	if s, err := a.start("", nil); err != nil || !slices.Contains(s.Argv, `model_provider="aviary"`) {
		t.Errorf("without the arguments of the sign-in: %q %v", s.Argv, err)
	}
	if err := a.take(map[string]any{keyAgentSignIn: "chatgpt-mac"}, nil); err == nil {
		t.Error("two ways to sign in were taken")
	}
	for name, one := range map[string][2]string{
		"a slot it does not have": {"codex", `{"name":"a","use":{"slot":"anthropic","choice":"api-key"}}`},
		"the sign-in of a Mac":    {"claude-code", `{"name":"a","use":{"slot":"anthropic","choice":"claude-code-mac"}}`},
		"two sign-ins":            {"claude-code", `{"name":"a","use":{"slot":"anthropic","choice":"api-key"}},{"name":"b","use":{"slot":"anthropic","choice":"subscription"}}`},
	} {
		if _, _, err := of(one[0], one[1]); !errors.Is(err, &run.Error{Code: run.NotOffered}) {
			t.Errorf("%s: %v", name, err)
		}
	}
}

// An agent reaches its model with the rules of a Mac, also when nobody listed the host, and only as far as a policy lets it.
func TestTheRulesOfTheSignIn(t *testing.T) {
	t.Parallel()
	of := func(set string, doc *run.PolicyDocument, live bool) (pod.Start, error) {
		r, _, err := run.ParseRequest([]byte(`{"program":{"kind":"agent","agent":"claude-code"},"interaction":"terminal","life":"session","settings":{` + set + `},
			"secrets":[{"name":"model","use":{"slot":"anthropic","choice":"api-key"}}]}`))
		if err != nil {
			t.Fatal(err)
		}
		a, err := agentOf(r, agentsHere)
		if err != nil {
			t.Fatal(err)
		}
		if r.Secrets, err = a.signIn(r.Secrets, r.Line, r.Settings); err != nil {
			t.Fatal(err)
		}
		terms, _, err := settings{most: 60, agent: a, cluster: doc}.fold(r, live)
		if err != nil {
			return pod.Start{}, err
		}
		start, err := startMessage(terms)
		if err != nil {
			return start, err
		}
		p, err := planOf(r.Secrets, nil, start.Mode, start.Policy.Rules, start.Policy.Deny)
		start.Policy.Rules = p.rules
		return start, err
	}
	s, err := of(`"run.network.allow":["docs.example.com"]`, nil, false)
	if err != nil {
		t.Fatal(err)
	}
	if err := s.Validate(); err != nil {
		t.Error(err)
	}
	forms, models := "", 0
	for _, r := range s.Policy.Rules {
		if r.Host == "api.anthropic.com" {
			models++
			forms += r.Schema + " "
			if r.Credential != "model" || len(r.Paths) != 1 || len(r.Methods) != 1 {
				t.Errorf("%+v", r)
			}
		}
	}
	if models < 2 || !strings.Contains(forms, "anthropic-messages ") || len(s.Policy.Rules) != models+1 {
		t.Errorf("%+v", s.Policy.Rules)
	}
	for name, c := range map[string]struct {
		settings string
		doc      *run.PolicyDocument
	}{
		"a policy has other hosts": {"", document("house", "allow: {run.network.allow: {hosts: [docs.example.com]}}\n")},
		"a policy closes the host": {"", forced("house", "{run: {network: {deny: [api.anthropic.com]}}}")},
		"the rule's own id":        {`"run.network.allow":[{"id":"anthropic-messages","host":"example.com"}]`, nil},
	} {
		if s, err := of(c.settings, c.doc, false); err == nil {
			t.Errorf("%s: %+v", name, s.Policy)
		}
	}
	if s, err := of(`"run.network.allow":[]`, nil, true); err != nil || len(s.Policy.Rules) != models {
		t.Errorf("an empty list closes the model: %+v %v", s.Policy.Rules, err)
	}
}
