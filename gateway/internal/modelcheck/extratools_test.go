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
	f.Add([]byte(itemBody(extraTools(`[{"type":"namespace","tools":[{"type":"function"},{"type":"mcp"}]}]`))))
	sc := s.Schema(chatgpt)
	f.Fuzz(func(t *testing.T, body []byte) {
		sameResult(t, sc, body)
		if r := s.Check(chatgpt, bearer(), cred, body); r.Allowed && strings.Contains(string(body), "tools") {
			assertToolsAllowed(t, body)
		}
	})
}

// assertToolsAllowed fails when an allowed body holds, at the top or in an
// additional_tools item, a tool that is not function, custom or local_shell,
// or a namespace of those one level deep.
func assertToolsAllowed(t *testing.T, body []byte) {
	t.Helper()
	type tool struct {
		Type  string            `json:"type"`
		Tools []json.RawMessage `json:"tools"`
	}
	var top struct {
		Input []struct {
			Type  string            `json:"type"`
			Tools []json.RawMessage `json:"tools"`
		} `json:"input"`
		Tools []json.RawMessage `json:"tools"`
	}
	if json.Unmarshal(body, &top) != nil {
		return
	}
	var walk func(list []json.RawMessage, depth int)
	walk = func(list []json.RawMessage, depth int) {
		for _, raw := range list {
			var tl tool
			if json.Unmarshal(raw, &tl) != nil {
				t.Fatalf("allowed a tool that is not an object: %s", raw)
			}
			switch tl.Type {
			case "function", "custom", "local_shell":
			case "namespace":
				if depth > 0 {
					t.Fatalf("allowed a nested namespace: %s", raw)
				}
				walk(tl.Tools, depth+1)
			default:
				t.Fatalf("allowed tool type %q", tl.Type)
			}
		}
	}
	walk(top.Tools, 0)
	for _, it := range top.Input {
		if it.Type == "additional_tools" {
			walk(it.Tools, 0)
		}
	}
}

func namespace(tools string) string {
	return `{"type":"namespace","name":"mcp__docs","description":"Docs tools","tools":` + tools + `}`
}

// Amendment C89: a namespace groups function tools. Its tools are checked
// with the same tool check, one level deep, at the top and in an
// additional_tools item, under the openai-chatgpt schema only.
func TestNamespaceAllowed(t *testing.T) {
	s := loadShipped(t)
	two := namespace(`[{"type":"function","name":"a","parameters":{"type":"object"}},{"type":"function","name":"b"}]`)
	for name, body := range map[string]string{
		"in additional_tools": itemBody(extraTools(`[` + two + `,{"type":"custom","name":"c"}]`)),
		"at the top":          respToolBody(two),
		"empty tools":         itemBody(extraTools(`[` + namespace(`[]`) + `]`)),
		"tools before type":   respToolBody(`{"tools":[{"type":"function","name":"a"}],"type":"namespace"}`),
	} {
		if r := s.Check(chatgpt, bearer(), cred, []byte(body)); !r.Allowed {
			t.Errorf("%s: denied %+v", name, r)
		}
		sameResult(t, s.Schema(chatgpt), []byte(body))
	}
}

// Security (C89): a namespace opens no server-side tool, no unknown tool, no
// second level, and no other shape; it is unknown to the api.openai.com
// schema.
func TestNamespaceDenied(t *testing.T) {
	s := loadShipped(t)
	in := func(typ string) string {
		return itemBody(extraTools(`[` + namespace(`[{"type":"function","name":"a"},{"type":"`+typ+`"}]`) + `]`))
	}
	const at = "input[0].tools[0].tools[1].type"
	cases := []struct {
		name, schema, body string
		reason             Reason
		field              string
	}{
		{"web_search", chatgpt, in("web_search"), ReasonServerSideTool, at},
		{"mcp", chatgpt, in("mcp"), ReasonServerSideTool, at},
		{"file_search", chatgpt, in("file_search"), ReasonServerSideTool, at},
		{"code_interpreter", chatgpt, in("code_interpreter"), ReasonServerSideTool, at},
		{"image_generation", chatgpt, in("image_generation"), ReasonServerSideTool, at},
		{"computer_use", chatgpt, in("computer_use_preview"), ReasonServerSideTool, at},
		{"unknown inner", chatgpt, in("shell_server"), ReasonUnknownTool, at},
		{"nested namespace", chatgpt, itemBody(extraTools(`[` + namespace(`[`+namespace(`[]`)+`]`) + `]`)), ReasonUnknownTool, "input[0].tools[0].tools[0].type"},
		{"nested at the top", chatgpt, respToolBody(namespace(`[` + namespace(`[{"type":"mcp"}]`) + `]`)), ReasonUnknownTool, "tools[0].tools[0].type"},
		{"server tool at the top", chatgpt, respToolBody(namespace(`[{"type":"web_search"}]`)), ReasonServerSideTool, "tools[0].tools[0].type"},
		{"missing tools", chatgpt, respToolBody(`{"type":"namespace","name":"x"}`), ReasonMissingField, "tools[0].tools"},
		{"tools as string", chatgpt, respToolBody(namespace(`"web_search"`)), ReasonWrongType, "tools[0].tools"},
		{"tools as object", chatgpt, respToolBody(namespace(`{"type":"function"}`)), ReasonWrongType, "tools[0].tools"},
		{"tools null", chatgpt, respToolBody(namespace(`null`)), ReasonWrongType, "tools[0].tools"},
		{"inner not an object", chatgpt, respToolBody(namespace(`["function"]`)), ReasonWrongType, "tools[0].tools[0]"},
		{"inner without type", chatgpt, respToolBody(namespace(`[{"name":"a"}]`)), ReasonWrongType, "tools[0].tools[0].type"},
		{"duplicate tools", chatgpt, respToolBody(`{"type":"namespace","tools":[],"tools":[{"type":"mcp"}]}`), ReasonDuplicateKey, "tools"},
		{"api.openai.com schema", responses, respToolBody(namespace(`[]`)), ReasonUnknownTool, "tools[0].type"},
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
	// A tools member on a tool that is not a namespace is not read (as before).
	body := respToolBody(`{"type":"function","name":"a","tools":[{"type":"mcp"}]}`)
	for _, sc := range []string{chatgpt, responses} {
		if r := s.Check(sc, bearer(), cred, []byte(body)); !r.Allowed {
			t.Errorf("%s: tools on a function: %+v", sc, r)
		}
		sameResult(t, s.Schema(sc), []byte(body))
	}
}

// Amendment C89: configuration_update is a plain Codex context item under the
// openai-chatgpt schema. Its members are not read; the generic item checks
// (file keys, duplicate keys, limits) still apply.
func TestConfigurationUpdate(t *testing.T) {
	s := loadShipped(t)
	const item = `{"type":"configuration_update","developer_instructions":"Be brief.","base_instructions":"You are Codex.","provenance":{"source":"config"}`
	allowed := map[string]string{
		"instructions":     itemBody(item + `}`),
		"tools ignored":    itemBody(item + `,"tools":[{"type":"mcp"}]}`),
		"between messages": `{"model":"m","input":[{"type":"message","role":"developer","content":"d"},` + item + `},{"role":"user","content":"hi"}]}`,
	}
	for name, body := range allowed {
		if r := s.Check(chatgpt, bearer(), cred, []byte(body)); !r.Allowed {
			t.Errorf("%s: denied %+v", name, r)
		}
		sameResult(t, s.Schema(chatgpt), []byte(body))
	}
	cases := []struct {
		name, schema, body string
		reason             Reason
		field              string
	}{
		{"file_id", chatgpt, itemBody(item + `,"file_id":"file-1"}`), ReasonFileReference, "input[0].file_id"},
		{"duplicate key", chatgpt, itemBody(item + `,"provenance":1}`), ReasonDuplicateKey, "provenance"},
		{"item_reference still denied", chatgpt, itemBody(`{"type":"item_reference","id":"x"}`), ReasonServerSideBlock, "input[0].type"},
		{"api.openai.com schema", responses, itemBody(item + `}`), ReasonUnknownBlock, "input[0].type"},
		{"as a content part", chatgpt, partBody(`{"type":"configuration_update"}`), ReasonUnknownBlock, "input[0].content[0].type"},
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
}

// Amendment C89: client_metadata is an optional object field under the
// openai-chatgpt schema only, declared as metadata is.
func TestClientMetadata(t *testing.T) {
	s := loadShipped(t)
	body := respBody(`,"client_metadata":{"x-codex-turn":"1","nested":{"a":[1]}}`)
	if r := s.Check(chatgpt, bearer(), cred, []byte(body)); !r.Allowed {
		t.Errorf("object denied: %+v", r)
	}
	sameResult(t, s.Schema(chatgpt), []byte(body))
	cases := []struct {
		name, schema, body string
		reason             Reason
		field              string
	}{
		{"string", chatgpt, respBody(`,"client_metadata":"x"`), ReasonWrongType, "client_metadata"},
		{"array", chatgpt, respBody(`,"client_metadata":[]`), ReasonWrongType, "client_metadata"},
		{"null", chatgpt, respBody(`,"client_metadata":null`), ReasonWrongType, "client_metadata"},
		{"duplicate", chatgpt, respBody(`,"client_metadata":{},"client_metadata":{}`), ReasonDuplicateKey, "client_metadata"},
		{"api.openai.com schema", responses, respBody(`,"client_metadata":{}`), ReasonUnknownField, "client_metadata"},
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
}

// Amendment C89: the other fields of Codex's ResponsesApiRequest in ChatGPT
// mode, with tolerant types because their shapes are unknown. Their values
// are not read; the parser still refuses duplicate keys and bodies past the
// depth and size limits in them.
func TestChatGPTOnlyFields(t *testing.T) {
	s := loadShipped(t)
	good := map[string][]string{
		"access_programs":      {`[]`, `["a"]`, `{}`, `"a"`, `null`},
		"request_country":      {`"DE"`, `null`},
		"stream_options":       {`{"include_usage":true}`, `null`},
		"prompt_cache_options": {`{}`, `null`},
	}
	bad := map[string][]string{
		"access_programs":      {`1`, `true`},
		"request_country":      {`1`, `true`, `{}`, `[]`},
		"stream_options":       {`1`, `true`, `"x"`, `[]`},
		"prompt_cache_options": {`1`, `false`, `"x"`, `[]`},
	}
	for f, values := range good {
		for _, v := range values {
			body := respBody(`,"` + f + `":` + v)
			if r := s.Check(chatgpt, bearer(), cred, []byte(body)); !r.Allowed {
				t.Errorf("%s=%s denied: %+v", f, v, r)
			}
			sameResult(t, s.Schema(chatgpt), []byte(body))
			if r := s.Check(responses, bearer(), cred, []byte(body)); r.Allowed || r.Reason != ReasonUnknownField || r.Field != f {
				t.Errorf("%s under openai-responses: %+v", f, r)
			}
		}
		for _, v := range bad[f] {
			body := respBody(`,"` + f + `":` + v)
			if r := s.Check(chatgpt, bearer(), cred, []byte(body)); r.Allowed || r.Reason != ReasonWrongType || r.Field != f {
				t.Errorf("%s=%s: %+v", f, v, r)
			}
			sameResult(t, s.Schema(chatgpt), []byte(body))
		}
		dup := respBody(`,"` + f + `":null,"` + f + `":null`)
		if r := s.Check(chatgpt, bearer(), cred, []byte(dup)); r.Allowed || r.Reason != ReasonDuplicateKey {
			t.Errorf("%s twice: %+v", f, r)
		}
		inner := respBody(`,"` + f + `":{"a":1,"a":2}`)
		if r := s.Check(chatgpt, bearer(), cred, []byte(inner)); r.Allowed || r.Reason != ReasonDuplicateKey {
			t.Errorf("%s with a duplicate inner key: %+v", f, r)
		}
	}
}
