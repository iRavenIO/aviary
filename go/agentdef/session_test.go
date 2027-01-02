package agentdef

import (
	"os"
	"slices"
	"testing"
)

func TestTheSessionOfAFile(t *testing.T) {
	const id = "0199a213-81c0-7800-8aa1-bbab2a035a53"
	for agent, paths := range map[string]map[string]string{
		"claude-code": {
			"~/.claude/projects/-workspace/" + id + ".jsonl":             id,
			"~/.claude/projects/-workspace/" + id + "/subagents/a.jsonl": "",
			"~/.claude/projects/-workspace/--help.jsonl":                 "",
			"~/.claude/todos/" + id + ".jsonl":                           "",
			"/elsewhere/-workspace/" + id + ".jsonl":                     "",
		},
		"codex": {
			"~/.codex/sessions/2027/01/02/rollout-2027-01-02T03-04-05-" + id + ".jsonl": id,
			"~/.codex/sessions/2027/1/02/rollout-2027-01-02T03-04-05-" + id + ".jsonl":  "",
			"~/.codex/sessions/2027/01/02/rollout-" + id + ".jsonl":                     "",
		},
	} {
		data, err := os.ReadFile("../../apps/Aviary/Resources/agents/" + agent + ".json")
		if err != nil {
			t.Fatal(err)
		}
		d, err := Read(data)
		if err != nil {
			t.Fatal(err)
		}
		if !d.Resumes() {
			t.Errorf("%s goes on with no session", agent)
		}
		for path, want := range paths {
			if got, is := d.SessionOf(path); got != want || is != (want != "") {
				t.Errorf("%s: %q, want %q", path, got, want)
			}
		}
		start, err := d.Start(Choices{Alone: true, Prompt: "go on", Session: id})
		if err != nil {
			t.Fatal(err)
		}
		end := append(slices.Clone(d.Launch.ResumeArgs[:len(d.Launch.ResumeArgs)-1]), id, "--", "go on")
		if n := len(start.Argv) - len(end); n < 0 || !slices.Equal(start.Argv[n:], end) {
			t.Errorf("%s starts as %q", agent, start.Argv)
		}
		for _, bad := range []string{"--help", "a b", "../x"} {
			if _, err := d.Start(Choices{Alone: true, Prompt: "go on", Session: bad}); err == nil {
				t.Errorf("%s takes the session %q", agent, bad)
			}
		}
	}
}
