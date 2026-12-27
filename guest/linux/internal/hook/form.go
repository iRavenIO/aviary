package hook

import (
	"encoding/json"
	"strings"

	"github.com/iRavenIO/aviary/guest/linux/internal/agentform"
)

// FormFile is where a hook reads what it must know of the agent. It is a variable so a test can
// point it at another file.
var FormFile = agentform.File

// hookCall is one hook input, read by the paths of the agent's form.
type hookCall struct {
	event, tool, mode, cwd, session, subagentID, subagentType string

	input, output json.RawMessage
}

// readCall reads the form and the input by it. It is false without a form and for an input of
// another shape: the hook then says nothing, and the agent goes on as if there were no hook. A key
// counts only as it is written, so "Tool_Name" is not "tool_name".
func readCall(data []byte) (*agentform.Form, hookCall, bool) {
	var c hookCall
	form, err := agentform.Load(FormFile)
	if err != nil || form.Hooks == nil {
		return nil, c, false
	}
	var root map[string]json.RawMessage
	if json.Unmarshal(data, &root) != nil || root == nil {
		return nil, c, false
	}
	p := form.Hooks.Payload
	for _, value := range []struct {
		path string
		into *string
	}{
		{p.Event, &c.event}, {p.Tool, &c.tool}, {p.Mode, &c.mode}, {p.Cwd, &c.cwd},
		{p.Session, &c.session}, {p.SubagentID, &c.subagentID}, {p.SubagentType, &c.subagentType},
	} {
		if raw := at(root, value.path); raw != nil && json.Unmarshal(raw, value.into) != nil {
			return nil, c, false
		}
	}
	c.input, c.output = at(root, p.Input), at(root, p.Output)
	return form, c, true
}

// at is the value at path, nil when there is none.
func at(root map[string]json.RawMessage, path string) json.RawMessage {
	if path == "" {
		return nil
	}
	first, rest, more := strings.Cut(path, ".")
	raw := root[first]
	if !more || raw == nil {
		return raw
	}
	var inner map[string]json.RawMessage
	if json.Unmarshal(raw, &inner) != nil {
		return nil
	}
	return at(inner, rest)
}

// isTool reports whether the call is of the tool the agent calls name.
func (c hookCall) isTool(name string) bool { return name != "" && c.tool == name }

// isServerTool reports whether the call is of a tool of an MCP server.
func (c hookCall) isServerTool(form *agentform.Form) bool {
	prefix := form.Hooks.Tools.Servers
	return prefix != "" && strings.HasPrefix(c.tool, prefix)
}

// isAt reports whether the call came at the moment the agent calls name. An input with no moment in
// it counts when unnamed is true.
func (c hookCall) isAt(name string, unnamed bool) bool {
	if c.event == "" {
		return unnamed
	}
	return c.event == name
}
