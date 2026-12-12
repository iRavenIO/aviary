package modelcheck

import (
	"encoding/json"
	"strings"
	"testing"
)

// Amendment C89: Codex in ChatGPT mode sends tools as an input item of type
// additional_tools. Only the openai-chatgpt schema allows the item, and its
// tools member goes through the check of the top-level tools.

const chatgpt = "openai-chatgpt"

func extraTools(tools string) string {
	return `{"type":"additional_tools","tools":` + tools + `}`
}

// chatgptRequest is shaped like a Codex 0.177.1 request in ChatGPT mode. The
// additional_tools shape is inferred; no real body was captured.
const chatgptRequest = `{
 "model": "gpt-5.1-codex",
 "instructions": "You are Codex, a coding agent.",
 "input": [
  {"type": "message", "role": "developer", "content": [{"type": "input_text", "text": "<permissions>"}]},
  {"type": "additional_tools", "tools": [
   {"type": "function", "name": "shell", "description": "Run a command", "strict": false,
    "parameters": {"type": "object", "properties": {"command": {"type": "array", "items": {"type": "string"}}}, "required": ["command"]}},
   {"type": "function", "name": "update_plan", "parameters": {"type": "object", "properties": {}}},
   {"type": "custom", "name": "apply_patch", "description": "Edit files", "format": {"type": "grammar", "syntax": "lark", "definition": "start: x"}}
  ]},
  {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "hello"}]}
 ],
 "tools": [],
 "tool_choice": "auto",
 "parallel_tool_calls": false,
 "store": false,
 "stream": true,
 "include": ["reasoning.encrypted_content"],
 "prompt_cache_key": "0193"
}`

func TestExtraToolsAllowed(t *testing.T) {
	s := loadShipped(t)
	for name, body := range map[string]string{
		"real-shaped request": chatgptRequest,
		"two functions and a custom": itemBody(extraTools(
			`[{"type":"function","name":"a"},{"type":"function","name":"b"},{"type":"custom","name":"c"}]`)),
		"local_shell": itemBody(extraTools(`[{"type":"local_shell"}]`)),
		"empty list":  itemBody(extraTools(`[]`)),
	} {
		if r := s.Check(chatgpt, bearer(), cred, []byte(body)); !r.Allowed {
			t.Errorf("%s: denied %+v", name, r)
		}
		sameResult(t, s.Schema(chatgpt), []byte(body))
	}
}

// Security (C89): the item opens no server-side tool, no unknown tool, and
// no other shape; it is unknown to the api.openai.com schema; a tools member
// on another item type stays ignored as before.
func TestExtraToolsDenied(t *testing.T) {
	s := loadShipped(t)
	tool := func(typ string) string {
		return itemBody(extraTools(`[{"type":"function","name":"a"},{"type":"` + typ + `"}]`))
	}
	cases := []struct {
		name, schema, body string
		reason             Reason
		field              string
	}{
		{"web_search", chatgpt, tool("web_search"), ReasonServerSideTool, "input[0].tools[1].type"},
		{"web_search_preview", chatgpt, tool("web_search_preview"), ReasonServerSideTool, "input[0].tools[1].type"},
		{"mcp", chatgpt, tool("mcp"), ReasonServerSideTool, "input[0].tools[1].type"},
		{"file_search", chatgpt, tool("file_search"), ReasonServerSideTool, "input[0].tools[1].type"},
		{"code_interpreter", chatgpt, tool("code_interpreter"), ReasonServerSideTool, "input[0].tools[1].type"},
		{"image_generation", chatgpt, tool("image_generation"), ReasonServerSideTool, "input[0].tools[1].type"},
		{"computer_use_preview", chatgpt, tool("computer_use_preview"), ReasonServerSideTool, "input[0].tools[1].type"},
		{"unknown tool", chatgpt, tool("shell_server"), ReasonUnknownTool, "input[0].tools[1].type"},
		{"tool without type", chatgpt, itemBody(extraTools(`[{"name":"a"}]`)), ReasonWrongType, "input[0].tools[0].type"},
		{"tool type number", chatgpt, itemBody(extraTools(`[{"type":1}]`)), ReasonWrongType, "input[0].tools[0].type"},
		{"tool not an object", chatgpt, itemBody(extraTools(`["web_search"]`)), ReasonWrongType, "input[0].tools[0]"},
		{"missing tools", chatgpt, itemBody(`{"type":"additional_tools"}`), ReasonMissingField, "input[0].tools"},
		{"tools as string", chatgpt, itemBody(extraTools(`"web_search"`)), ReasonWrongType, "input[0].tools"},
		{"tools as object", chatgpt, itemBody(extraTools(`{"type":"web_search"}`)), ReasonWrongType, "input[0].tools"},
		{"tools null", chatgpt, itemBody(extraTools(`null`)), ReasonWrongType, "input[0].tools"},
		{"tools before type", chatgpt, itemBody(`{"tools":[{"type":"mcp"}],"type":"additional_tools"}`), ReasonServerSideTool, "input[0].tools[0].type"},
		{"duplicate tools", chatgpt, itemBody(`{"type":"additional_tools","tools":[],"tools":[{"type":"mcp"}]}`), ReasonDuplicateKey, "tools"},
		{"file key", chatgpt, itemBody(`{"type":"additional_tools","tools":[],"file_id":"f"}`), ReasonFileReference, "input[0].file_id"},
		{"nested in content", chatgpt, partBody(extraTools(`[]`)), ReasonUnknownBlock, "input[0].content[0].type"},
		{"api.openai.com schema", responses, itemBody(extraTools(`[{"type":"function","name":"a"}]`)), ReasonUnknownBlock, "input[0].type"},
		{"server tool at the top", chatgpt, respToolBody(`{"type":"web_search"}`), ReasonServerSideTool, "tools[0].type"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			r := s.Check(tc.schema, bearer(), cred, []byte(tc.body))
			if r.Allowed || r.Reason != tc.reason || r.Field != tc.field {
				t.Fatalf("got %+v, want deny %q field %q", r, tc.reason, tc.field)
			}
			sameResult(t, s.Schema(tc.schema), []byte(tc.body))
		})
	}
	// A tools member on another item type is not read as tools (as before).
	for _, sc := range []string{chatgpt, responses} {
		body := itemBody(`{"type":"function_call","call_id":"c","name":"a","arguments":"{}","tools":[{"type":"mcp"}]}`)
		if r := s.Check(sc, bearer(), cred, []byte(body)); !r.Allowed {
			t.Errorf("%s: tools on a function_call: %+v", sc, r)
		}
		sameResult(t, s.Schema(sc), []byte(body))
	}
}

// FuzzExtraTools: under the openai-chatgpt schema a body the checker allows
// holds no tool, at the top or in an additional_tools item, outside the list.
func FuzzExtraTools(f *testing.F) {
	s := loadShipped(f)
	f.Add([]byte(chatgptRequest))
	f.Add([]byte(itemBody(extraTools(`[{"type":"mcp"}]`))))
	f.Add([]byte(itemBody(`{"tools":[{"type":"web_search"}],"type":"additional_tools"}`)))
	sc := s.Schema(chatgpt)
	f.Fuzz(func(t *testing.T, body []byte) {
		sameResult(t, sc, body)
		if r := s.Check(chatgpt, bearer(), cred, body); r.Allowed && strings.Contains(string(body), "additional_tools") {
			assertToolsAllowed(t, body)
		}
	})
}

// assertToolsAllowed fails when an allowed body holds, in an additional_tools
// item, a tool whose type is not function, custom or local_shell.
func assertToolsAllowed(t *testing.T, body []byte) {
	t.Helper()
	var top struct {
		Input []struct {
			Type  string `json:"type"`
			Tools []struct {
				Type string `json:"type"`
			} `json:"tools"`
		} `json:"input"`
	}
	if json.Unmarshal(body, &top) != nil {
		return
	}
	for _, it := range top.Input {
		if it.Type != "additional_tools" {
			continue
		}
		for _, tool := range it.Tools {
			switch tool.Type {
			case "function", "custom", "local_shell":
			default:
				t.Fatalf("allowed additional tool type %q", tool.Type)
			}
		}
	}
}
