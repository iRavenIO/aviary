package keeper

import (
	"context"
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// agentWith folds a request of an agent under a policy of the cluster and gives the agent and its files by path.
func agentWith(t *testing.T, id, set string, cluster *run.PolicyDocument) (*agent, map[string]string, run.Terms, error) {
	t.Helper()
	r, _, err := run.ParseRequest([]byte(agentBody(id, "none", set, "x")))
	if err != nil {
		t.Fatal(err)
	}
	a, err := agentOf(r, agentsHere)
	if err != nil {
		t.Fatal(err)
	}
	terms, err := settings{most: 60, agent: a, cluster: cluster}.Fold(context.Background(), r)
	if err != nil {
		return nil, nil, terms, err
	}
	list, err := a.rootFiles("/workspace")
	if err != nil {
		t.Fatal(err)
	}
	files := map[string]string{}
	for _, f := range list {
		files[f.Path] = f.Text
	}
	if len(list) > 0 { // the link must take them
		if err := link.WriteMessage(&strings.Builder{}, link.Start{ID: link.MainExec, Argv: []string{"x"}, Dir: "/", Form: a.form, Files: list}); err != nil {
			t.Errorf("the link: %v", err)
		}
	}
	return a, files, terms, nil
}

func TestTheFilesOfAnAgent(t *testing.T) {
	t.Parallel()
	a, files, terms, err := agentWith(t, "claude-code", `{"run.agent.hookSet":"aviary-context","run.agent.fold":"rules","run.agent.subagents":true,"run.agent.mcp.allow":["github"],"run.network.mode":"blocked"}`, nil)
	if err != nil {
		t.Fatal(err)
	}
	managed := files[a.definition.Context.ManagedSettings]
	for _, part := range []string{"report-mode", "PreToolUse", `"allowedMcpServers":[{"serverName":"github"}]`, `"allowManagedMcpServersOnly":true`} {
		if !strings.Contains(managed, part) {
			t.Errorf("the settings have no %s:\n%s", part, managed)
		}
	}
	guide := files[a.definition.GuidePath]
	for _, part := range []string{"there is no network", "saved to a file", "state.md", "aviary-work"} {
		if !strings.Contains(guide, part) {
			t.Errorf("the guide has no %q", part)
		}
	}
	if len(files) != 9 {
		t.Errorf("%d files", len(files))
	}
	if m, err := startMessage(terms); err != nil || m.Fold != "rules" {
		t.Errorf("the proxy hears of the fold: %q, %v", m.Fold, err)
	}

	_, files, terms, err = agentWith(t, "claude-code", `{"run.agent.subagents":false,"run.agent.hookSet":"none"}`, nil)
	if err != nil || len(files) != 2 || strings.Contains(files[a.definition.Context.ManagedSettings], "allowedMcpServers") {
		t.Errorf("without subagents: %d files, %v", len(files), err)
	}
	if m, err := startMessage(terms); err != nil || m.Fold != "" {
		t.Errorf("a fold that nobody asked for: %q, %v", m.Fold, err)
	}
	if _, files, _, err = agentWith(t, "codex", "", nil); err != nil || len(files) != 0 {
		t.Errorf("codex: %d files, %v", len(files), err)
	}
}

func TestWhatAnAgentDoesNotHaveIsRefused(t *testing.T) {
	t.Parallel()
	for id, sets := range map[string][]string{
		"codex":       {`"run.agent.hookSet":"aviary-context"`, `"run.agent.fold":"rules"`, `"run.agent.subagents":true`, `"run.agent.mcp.allow":[]`},
		"claude-code": {`"run.agent.hookSet":"lean"`, `"run.agent.hookSet":".."`},
	} {
		for _, set := range sets {
			if _, _, _, err := agentWith(t, id, "{"+set+"}", nil); err == nil {
				t.Errorf("%s takes %s", id, set)
			}
		}
	}
	for _, set := range []string{`"run.agent.hookSet":"none"`, `"run.agent.fold":"off"`, `"run.agent.subagents":false`} {
		if _, _, _, err := agentWith(t, "codex", "{"+set+"}", nil); err != nil {
			t.Errorf("codex and %s: %v", set, err)
		}
	}
}

func TestWhatAPolicySaysStandsAboveTheProject(t *testing.T) {
	t.Parallel()
	managed := func(set string, p *run.PolicyDocument) map[string]any {
		a, files, _, err := agentWith(t, "claude-code", set, p)
		if err != nil {
			t.Fatal(err)
		}
		var out map[string]any
		if err := json.Unmarshal([]byte(files[a.definition.Context.ManagedSettings]), &out); err != nil {
			t.Fatal(err)
		}
		return out
	}
	bypass := func(m map[string]any) bool {
		return fmt.Sprint(m["permissions"]) == "map[disableAutoMode:disable disableBypassPermissionsMode:disable]"
	}
	if m := managed("", nil); fmt.Sprint(m["permissions"]) != "map[disableAutoMode:disable]" || m["model"] != nil || m["availableModels"] != nil {
		t.Errorf("without a policy: %v", m)
	}
	for name, p := range map[string]*run.PolicyDocument{
		"forced":  forced("cluster", "{run: {agent: {skipPermissions: false}}}"),
		"limited": document("cluster", "allow: {run.agent.skipPermissions: [false]}\n"),
	} {
		if !bypass(managed("", p)) {
			t.Errorf("%s: the agent can turn its questions off", name)
		}
		a, _, _, err := agentWith(t, "codex", "", p)
		if err != nil || len(a.notes()) != 1 {
			t.Errorf("%s: nothing says that codex has no such file: %v", name, err)
		}
	}
	if bypass(managed(`{"run.agent.skipPermissions":true}`, forced("cluster", "{run: {agent: {skipPermissions: true}}}"))) {
		t.Error("a run that skips the questions is held to them")
	}
	m := managed("", forced("cluster", "{run: {agent: {model: opus}}}"))
	if m["model"] != "opus" || fmt.Sprint(m["availableModels"]) != "[opus]" {
		t.Errorf("a forced model: %v, %v", m["model"], m["availableModels"])
	}
	m = managed(`{"run.agent.model":"opus"}`, document("cluster", "allow: {run.agent.model: [opus, haiku]}\n"))
	list, _ := m["availableModels"].([]any)
	if m["model"] != "opus" || len(list) != 2 || !slices.Contains(list, any("haiku")) {
		t.Errorf("limited models: %v, %v", m["model"], m["availableModels"])
	}
}

// A guest can say what it wants about its mode. The log has each change, and not without an end.
func TestTheModesOfAnAgent(t *testing.T) {
	t.Parallel()
	const prompt = "x"
	modes := append([]string{"plan", "plan", "default"}, slices.Repeat([]string{"plan", "default"}, mostModeNews)...)
	seen := make(chan struct{})
	g := &guest{onStart: func(g *guest, s link.Start) {
		for _, f := range []link.Channel{link.OutputChannel, link.ErrorChannel} {
			_ = g.open(f, link.MainExec).CloseWrite()
		}
		g.send(link.Started{ID: link.MainExec})
		reports := g.open(link.ReportsChannel, "")
		for _, m := range modes {
			if err := link.WriteMessage(reports, link.Mode{Mode: m}); err != nil {
				return
			}
		}
		<-seen
		g.mu.Lock()
		g.over = true
		g.mu.Unlock()
		g.send(link.Exited{ID: link.MainExec})
	}}
	b := newBench(t, agentBody("claude-code", "none", "", prompt), g, withAgents)
	b.until(run.Waiting)
	if _, err := b.k.Driver().PutInput(context.Background(), run.InputPrompt, 0, []byte(prompt)); err != nil {
		t.Fatal(err)
	}
	eventually(t, "the last record of a mode", func() bool { return strings.Contains(b.core.text(), "further changes are not recorded") })
	close(seen)
	b.over()
	text := b.core.text()
	if n := strings.Count(text, `"permissionMode":`); n != mostModeNews+1 {
		t.Errorf("%d records of a mode", n)
	}
}
