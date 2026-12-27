package policy

import (
	"encoding/json"
	"errors"
	"testing"
)

type gateCase struct {
	vectorCase
	Policy      *string         `json:"policy"`
	Ask         string          `json:"ask"`
	Key         string          `json:"key"`
	Value       json.RawMessage `json:"value"`
	Target      string          `json:"target"`
	PolicyPaths []string        `json:"policy_paths"`
	Host        string          `json:"host"`
	ID          string          `json:"id"`
	Feature     string          `json:"feature"`
	Kind        string          `json:"kind"`
	Effective   json.RawMessage `json:"effective"`
	Arguments   []string        `json:"arguments"`
	Values      json.RawMessage `json:"values"`
}

func (c gateCase) answer(t *testing.T) any {
	t.Helper()
	p := policyOf(t, c.Policy)
	value := func(data json.RawMessage) Value {
		if data == nil {
			return Value{}
		}
		return settingsOf(t, data)
	}
	key := func() Path {
		path, err := ParsePath(c.Key)
		if err != nil {
			t.Fatal(err)
		}
		return path
	}
	verdict := func(err error) any {
		if err == nil {
			return answerMap{"allowed": true}
		}
		var no *Refusal
		if !errors.As(err, &no) || no.Reason == "" || no.Error() == "" {
			t.Fatalf("no refusal with a reason: %v", err)
		}
		answer := answerMap{"allowed": false}
		if at := no.Path.String(); at != "" {
			answer["key"] = at
			if no.Policy != p.ID() || no.Version != p.Version() {
				t.Errorf("the refusal names the policy %s version %d", no.Policy, no.Version)
			}
		}
		return answer
	}
	switch c.Ask {
	case "set":
		return verdict(p.MaySet(key(), value(c.Value)))
	case "file":
		return verdict(p.MayWrite(value(c.Value)))
	case "write_file":
		return verdict(MayWriteFile(c.Target, c.PolicyPaths))
	case "add_rule":
		return verdict(p.MayAddRule(c.Host))
	case "remove_rule":
		return verdict(p.MayRemoveRule(c.ID))
	case "add_entry":
		return verdict(p.MayAddEntry(key(), value(c.Value)))
	case "feature":
		return p.FeatureOn(c.Feature, value(c.Effective))
	case "access_kind":
		return p.AccessKind(c.Kind, value(c.Effective))
	case "access_answers":
		return p.AccessAnswers(value(c.Effective))
	case "refused_arguments":
		return append([]string{}, p.RefusedArguments(c.Arguments)...)
	case "offered":
		return p.Offered(key(), value(c.Values).Items())
	}
	t.Fatalf("no test knows the question %s", c.Ask)
	return nil
}

func TestGateVectors(t *testing.T) {
	eachCase(t, "gate", func(t *testing.T, c gateCase) { same(t, c.answer(t), c.Answer) })
}

// TestAnUnreadPolicyOpensNothing: a program that forgot the error of Read must not go on as if there
// were no policy.
func TestAnUnreadPolicyOpensNothing(t *testing.T) {
	for name, p := range map[string]*Policy{"nil": nil, "zero": {}} {
		key := KeyPath("run", "network", "mode")
		_, foldErr := Fold(p, Input{})
		_, mergeErr := MergeLayers(Layer{Source: "a", Policy: p})
		for question, err := range map[string]error{
			"Fold": foldErr, "Merge": mergeErr,
			"MaySet": p.MaySet(key, textOf("open")), "MayWrite": p.MayWrite(mapOf()),
			"MayAddRule": p.MayAddRule("a.test"), "MayRemoveRule": p.MayRemoveRule("a"),
			"MayAddEntry": p.MayAddEntry(KeyPath("run", "ports"), textOf("8080")),
		} {
			if !errors.Is(err, ErrNoAnswer) {
				t.Errorf("%s: %s gives %v", name, question, err)
			}
		}
		if lock, ok := p.Lock(key); !ok || !lock.Locked {
			t.Errorf("%s: a key is not locked", name)
		}
		if p.FeatureOn("browser", Value{}) || p.AccessKind("host", Value{}) || len(p.AccessAnswers(Value{})) != 1 {
			t.Errorf("%s: something is open", name)
		}
		if len(p.RefusedArguments([]string{"-x"})) != 1 || !p.Exists() {
			t.Errorf("%s: it passes for no policy", name)
		}
	}
}

// TestGateIsStrictWhereTheContractIsSilent has the questions that no vector asks.
func TestGateIsStrictWhereTheContractIsSilent(t *testing.T) {
	text := `{schema: 1, kind: Policy, id: a, version: 1,
	  force: {run: {agent: {model: opus}, env: {A: "1"}}},
	  allow: {"mcp.servers.*.way": ["off"]}}`
	p := policyOf(t, &text)
	for _, no := range []struct {
		name string
		err  error
	}{
		{"arguments of a governed agent", p.MaySet(KeyPath("run", "agent", "args"), listOf([]Value{textOf("--model")}))},
		{"one more argument", p.MayAddEntry(KeyPath("run", "agent", "args"), textOf("--model"))},
		{"a variable of the agent", p.MaySet(KeyPath("run", "env", "ANTHROPIC_MODEL"), textOf("x"))},
		{"a variable in a section", p.MayWrite(settingsOf(t, []byte(`{agents: {codex: {run: {env: {OPENAI_X: y}}}}}`)))},
		{"a forced variable", p.MaySet(KeyPath("run", "env"), settingsOf(t, []byte(`{A: "2"}`)))},
		{"a value above a limit with a star", p.MaySet(KeyPath("mcp"), textOf("x"))},
		{"a null above a limit with a star", p.MaySet(KeyPath("mcp", "servers", "jira"), Value{kind: Null})},
		{"a place in a list", p.MaySet(KeyPath("run", "ports").Index(0), textOf("1"))},
		{"the file with a dot behind it", MayWriteFile("/a/Policy.yaml/.", []string{"/b/policy.yaml"})},
	} {
		if no.err == nil {
			t.Errorf("%s: allowed", no.name)
		}
	}
	if err := p.MaySet(KeyPath("run", "env"), settingsOf(t, []byte(`{B: "2"}`))); err != nil {
		t.Errorf("a variable the policy does not name: %v", err)
	}
}
