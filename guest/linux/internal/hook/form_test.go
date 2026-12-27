package hook

import (
	"encoding/json"
	"path/filepath"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/guest/linux/internal/agentform"
)

// fixture is the form the daemon makes from a shipped definition; a Swift test keeps it equal.
func fixture(agent string) string {
	return filepath.Join("..", "..", "..", "..", "tests", "fixtures", "agent-form", agent+".json")
}

// useForm runs the rest of the test with the form of agent, changed by change.
func useForm(t *testing.T, agent string, change func(*agentform.Form)) {
	t.Helper()
	form, err := agentform.Load(fixture(agent))
	if err != nil {
		t.Fatal(err)
	}
	if change != nil {
		change(form)
	}
	data, err := json.Marshal(form)
	if err != nil {
		t.Fatal(err)
	}
	old := FormFile
	FormFile = filepath.Join(t.TempDir(), "form.json")
	t.Cleanup(func() { FormFile = old })
	if err := agentform.Write(FormFile, data); err != nil {
		t.Fatal(err)
	}
}

// useSubagents has Aviary's own subagents in dir.
func useSubagents(t *testing.T, dir string) {
	t.Helper()
	useForm(t, "claude-code", func(f *agentform.Form) { f.Subagents = dir + "/{name}.md" })
}

// An agent with other names and another shape is one more form, not more code.
func TestAnotherAgentsPayload(t *testing.T) {
	noRules(t)
	useForm(t, "codex", func(f *agentform.Form) {
		f.Hooks.BeforeTool, f.Hooks.Tools.Shell = "tool.before", "shell"
		f.Hooks.Payload = agentform.Paths{
			Event: "type", Tool: "call.name", Input: "call.args", Mode: "session.mode", Cwd: "session.cwd",
		}
		f.Hooks.NeverAsks = "yes"
		f.Hooks.CommandRules = &agentform.CommandRules{Home: []string{".rules"}}
	})
	in := `{"type":"tool.before","call":{"name":"shell","args":{"command":"go test ./..."}},"session":{"mode":"MODE","cwd":"/"}}`
	if out := runRewrite(t, []byte(strings.Replace(in, "MODE", "yes", 1))); !strings.Contains(out, `"hookEventName":"tool.before"`) {
		t.Errorf("answered %q", out)
	}
	if out := runRewrite(t, []byte(strings.Replace(in, "MODE", "ask", 1))); out != "" {
		t.Errorf("a run that asks was answered: %q", out)
	}
}

// Rules that name no place count as rules present: the hook must not approve what it could not
// look for. A form with no `commandRules` at all gets no approval either.
func TestNoPlaceNoApproval(t *testing.T) {
	_, home := noRules(t)
	environment = func(string) string { return "" }
	for name, rules := range map[string]*agentform.CommandRules{
		"missing":       nil,
		"empty":         {},
		"empty lists":   {Home: []string{}},
		"only env":      {Env: "A_HOME"},
		"only envPaths": {EnvPaths: []string{"rules"}},
	} {
		if !hasCommandRules(rules, home) {
			t.Errorf("%s: counted as no rules present", name)
		}
	}
	// A named variable that is unset leaves the other places to decide.
	unset := &agentform.CommandRules{Home: []string{".rules"}, Env: "A_HOME", EnvPaths: []string{"rules"}}
	if hasCommandRules(unset, home) {
		t.Error("an unset variable hid that there are no rules")
	}
	in := rewriteInputFor(t, nil)
	useForm(t, "codex", func(f *agentform.Form) { f.Hooks.CommandRules = nil })
	if out := runRewrite(t, in); out != "" {
		t.Errorf("a form without rules was answered: %q", out)
	}
}

// Every hook says nothing without a form, and to a key that is written in another case.
func TestNoFormNoAnswer(t *testing.T) {
	noRules(t)
	in := rewriteInputFor(t, nil)
	if runRewrite(t, in) == "" {
		t.Fatal("no answer with the form")
	}
	if out := runRewrite(t, []byte(strings.Replace(string(in), `"tool_name"`, `"Tool_Name"`, 1))); out != "" {
		t.Errorf("another case was answered: %q", out)
	}
	FormFile = filepath.Join(t.TempDir(), "none.json")
	if out := runRewrite(t, in); out != "" {
		t.Errorf("answered without a form: %q", out)
	}
	if _, ok := permissionMode(in); ok {
		t.Error("a mode was read without a form")
	}
}

// subagentFolder is the folder useSubagents set.
func subagentFolder(t *testing.T) string {
	t.Helper()
	form, err := agentform.Load(FormFile)
	if err != nil {
		t.Fatal(err)
	}
	return filepath.Dir(form.Subagents)
}
