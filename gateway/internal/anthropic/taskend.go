package anthropic

import (
	"strings"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// maxTaskEnds is the most ends of background tasks read from one text.
const maxTaskEnds = 16

const (
	taskEndOpen  = "<task-notification>"
	taskEndClose = "</task-notification>"
)

// taskStates maps the words of the harness to those of the trace contract.
var taskStates = map[string]string{
	"completed": "done", "failed": "failed", "killed": "stopped", "stopped": "stopped",
}

// taskEnds writes one event for each background task whose end the harness tells the model in
// text. A part without a state that is known here is left out: its task has not ended.
func (c *Call) taskEnds(text []byte, at time.Time) {
	rest := string(text)
	for range maxTaskEnds {
		_, after, found := strings.Cut(rest, taskEndOpen)
		if !found {
			return
		}
		part, next, closed := strings.Cut(after, taskEndClose)
		if !closed {
			return
		}
		rest = next
		state := taskStates[strings.ToLower(tagText(part, "status"))]
		call, task := tagText(part, "tool-use-id"), tagText(part, "task-id")
		if state == "" || (call == "" && task == "") || !usableID(call) || !usableID(task) {
			continue
		}
		status := wire.EventStatusOK
		if state == "failed" {
			status = wire.EventStatusError
		}
		summary := tagText(part, "summary")
		if summary == "" {
			summary = "A background task ended: " + state
		}
		c.send(ev{kind: wire.EventKindSystem, origin: wire.EventOriginRequest, status: status, toolID: call,
			summary: summary, strs: kv("note", "task-ended", "taskId", task, "taskState", state)}, at, false)
	}
}

// tagText is the trimmed text of the first <name> in text, or "".
func tagText(text, name string) string {
	_, after, found := strings.Cut(text, "<"+name+">")
	if !found {
		return ""
	}
	value, _, closed := strings.Cut(after, "</"+name+">")
	if !closed {
		return ""
	}
	return strings.TrimSpace(value)
}

// usableID reports whether id may stand in an event: short, printable ASCII, or empty.
func usableID(id string) bool {
	if len(id) > wire.MaxToolUseIDBytes {
		return false
	}
	return !strings.ContainsFunc(id, func(r rune) bool { return r <= ' ' || r > '~' })
}
