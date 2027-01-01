package anthropic

import (
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

func notice(task, call, status string) string {
	return "<task-notification>\n<task-id>" + task + "</task-id>\n<tool-use-id>" + call + "</tool-use-id>\n" +
		"<output-file>/tmp/" + task + "</output-file>\n<status>" + status + "</status>\n" +
		"<summary>Agent \"Build it\" " + status + "</summary>\n</task-notification>"
}

func decodeOne(t *testing.T, prompt string) []wire.Event {
	t.Helper()
	req := []byte(`{"model":"m","stream":true,"messages":[{"role":"user","content":[{"type":"text","text":` +
		jsonStr(prompt) + `}]}]}`)
	return newHarness(t).exchange(Info{}, req, 200, "text/event-stream", nil, 0)
}

func TestTheEndOfABackgroundTaskIsAnEventOfItsOwn(t *testing.T) {
	long := strings.Repeat("x", 2000)
	text := "<system-reminder>\n" + long + notice("a1", "toolu_1", "completed") + notice("a2", "toolu_2", "failed") +
		notice("a3", "toolu_3", "killed") + notice("a4", "toolu_4", "running") + notice("a5", "has space", "completed") +
		"<task-notification><task-id>a6</task-id><status>completed</status></task-notification>" +
		"<task-notification><task-id>a7</task-id><status>completed</status>"
	for _, prompt := range []string{text, strings.TrimPrefix(text, "<system-reminder>")} {
		evs := decodeOne(t, prompt)
		got := []string{}
		for _, e := range notes(evs, "task-ended") {
			if e.Kind != wire.EventKindSystem {
				t.Errorf("kind %q", e.Kind)
			}
			got = append(got, strings.Join([]string{e.ToolUseID, e.Attrs.Strings["taskId"], e.Attrs.Strings["taskState"], e.Status}, " "))
		}
		want := "toolu_1 a1 done ok|toolu_2 a2 failed error|toolu_3 a3 stopped ok| a6 done ok"
		if strings.Join(got, "|") != want {
			t.Errorf("got  %s\nwant %s", strings.Join(got, "|"), want)
		}
	}
	if evs := notes(decodeOne(t, strings.Repeat(notice("a", "b", "completed"), 40)), "task-ended"); len(evs) != maxTaskEnds {
		t.Errorf("%d ends from one text", len(evs))
	}
	if evs := notes(decodeOne(t, "a prompt about <task-notification>"), "task-ended"); len(evs) != 0 {
		t.Errorf("a prompt ended %d tasks", len(evs))
	}
}
