package modelcheck

import (
	"encoding/json"
	"strings"
	"testing"
)

// Codex sends tools as an input item of type additional_tools,
// in ChatGPT mode and with an API key (captured_test.go). The item's tools
// member goes through the check of the top-level tools.

const chatgpt = "openai-chatgpt"

// bothOpenAI are the schemas that allow additional_tools and namespace.
var bothOpenAI = []string{chatgpt, responses}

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
		for _, sc := range bothOpenAI {
			if r := s.Check(sc, bearer(), cred, []byte(body)); !r.Allowed {
				t.Errorf("%s, %s: denied %+v", sc, name, r)
			}
			sameResult(t, s.Schema(sc), []byte(body))
		}
	}
}

// Security: the item opens no server-side tool, no unknown tool, and
// no other shape, under both schemas; a tools member on another item type is
// refused.
func TestExtraToolsDenied(t *testing.T) {
	s := loadShipped(t)
	tool := func(typ string) string {
		return itemBody(extraTools(`[{"type":"function","name":"a"},{"type":"` + typ + `"}]`))
	}
	cases := []struct {
		name, body string
		reason     Reason
		field      string
	}{
		{"web_search", tool("web_search"), ReasonServerSideTool, "input[0].tools[1].type"},
		{"web_search_preview", tool("web_search_preview"), ReasonServerSideTool, "input[0].tools[1].type"},
		{"mcp", tool("mcp"), ReasonServerSideTool, "input[0].tools[1].type"},
		{"file_search", tool("file_search"), ReasonServerSideTool, "input[0].tools[1].type"},
		{"code_interpreter", tool("code_interpreter"), ReasonServerSideTool, "input[0].tools[1].type"},
		{"image_generation", tool("image_generation"), ReasonServerSideTool, "input[0].tools[1].type"},
		{"computer_use_preview", tool("computer_use_preview"), ReasonServerSideTool, "input[0].tools[1].type"},
		{"unknown tool", tool("shell_server"), ReasonUnknownTool, "input[0].tools[1].type"},
		{"tool without type", itemBody(extraTools(`[{"name":"a"}]`)), ReasonWrongType, "input[0].tools[0].type"},
		{"tool type number", itemBody(extraTools(`[{"type":1}]`)), ReasonWrongType, "input[0].tools[0].type"},
		{"tool not an object", itemBody(extraTools(`["web_search"]`)), ReasonWrongType, "input[0].tools[0]"},
		{"missing tools", itemBody(`{"type":"additional_tools"}`), ReasonMissingField, "input[0].tools"},
		{"tools as string", itemBody(extraTools(`"web_search"`)), ReasonWrongType, "input[0].tools"},
		{"tools as object", itemBody(extraTools(`{"type":"web_search"}`)), ReasonWrongType, "input[0].tools"},
		{"tools null", itemBody(extraTools(`null`)), ReasonWrongType, "input[0].tools"},
		{"tools before type", itemBody(`{"tools":[{"type":"mcp"}],"type":"additional_tools"}`), ReasonServerSideTool, "input[0].tools[0].type"},
		{"duplicate tools", itemBody(`{"type":"additional_tools","tools":[],"tools":[{"type":"mcp"}]}`), ReasonDuplicateKey, "tools"},
		{"unknown member", itemBody(`{"type":"additional_tools","tools":[],"server_url":"https://x"}`), ReasonUnknownField, "input[0].server_url"},
		{"second model", itemBody(`{"type":"additional_tools","tools":[],"model":"o3-pro"}`), ReasonUnknownField, "input[0].model"},
		{"duplicate type", itemBody(`{"type":"message","type":"additional_tools","tools":[]}`), ReasonDuplicateKey, "type"},
		{"item inside the item", itemBody(extraTools(`[` + extraTools(`[]`) + `]`)), ReasonUnknownTool, "input[0].tools[0].type"},
		{"file reference in content", itemBody(`{"type":"additional_tools","tools":[],"content":[{"type":"input_file","file_id":"f"}]}`), ReasonUnknownField, "input[0].content"},
		{"file key", itemBody(`{"type":"additional_tools","tools":[],"file_id":"f"}`), ReasonFileReference, "input[0].file_id"},
		{"nested in content", partBody(extraTools(`[]`)), ReasonUnknownBlock, "input[0].content[0].type"},
		{"server tool at the top", respToolBody(`{"type":"web_search"}`), ReasonServerSideTool, "tools[0].type"},
	}
	for _, sc := range bothOpenAI {
		for _, tc := range cases {
			t.Run(sc+"/"+tc.name, func(t *testing.T) {
				r := s.Check(sc, bearer(), cred, []byte(tc.body))
				if r.Allowed || r.Reason != tc.reason || r.Field != tc.field {
					t.Fatalf("got %+v, want deny %q field %q", r, tc.reason, tc.field)
				}
				sameResult(t, s.Schema(sc), []byte(tc.body))
			})
		}
	}
	// A tools member on another item type is refused.
	for _, sc := range []string{chatgpt, responses} {
		body := itemBody(`{"type":"function_call","call_id":"c","name":"a","arguments":"{}","tools":[]}`)
		if r := s.Check(sc, bearer(), cred, []byte(body)); r.Allowed || r.Reason != ReasonUnknownField || r.Field != "input[0].tools" {
			t.Errorf("%s: tools on a function_call: %+v", sc, r)
		}
		sameResult(t, s.Schema(sc), []byte(body))
	}
}

// FuzzExtraTools: under both schemas a body the checker allows
// holds no tool, at the top or in an additional_tools item, outside the list.
func FuzzExtraTools(f *testing.F) {
	s := loadShipped(f)
	f.Add([]byte(chatgptRequest))
	f.Add([]byte(itemBody(extraTools(`[{"type":"mcp"}]`))))
	f.Add([]byte(itemBody(`{"tools":[{"type":"web_search"}],"type":"additional_tools"}`)))
	f.Add([]byte(itemBody(extraTools(`[{"type":"namespace","tools":[{"type":"function"},{"type":"mcp"}]}]`))))
	for _, name := range append([]string{capturedDefault, capturedToolTurn, capturedGPT55, capturedSearch}, capturedMCP...) {
		f.Add(captured(f, name))
	}
	f.Add([]byte(respToolBody(`{"type":"tool_search","execution":"server"}`)))
	f.Add([]byte(respToolBody(`{"tools":[{"type":"custom","format":{},"parameters":{}}],"server_url":"x","type":"namespace"}`)))
	f.Add([]byte(respBody(`,"stream_options":{"reasoning_summary_delivery":"x","model":"m"},"client_metadata":{"model":"m"}`)))
	f.Add([]byte(itemBody(`{"reasoning":{"effort":"low","model":"m"},"type":"configuration_update"}`)))
	f.Add([]byte(itemBody(`{"type":"tool_search_output","execution":"client","tools":[{"type":"mcp"}]}`)))
	f.Add([]byte(itemBody(`{"type":"tool_search_call","execution":"server"}`)))
	f.Fuzz(func(t *testing.T, body []byte) {
		for _, sc := range bothOpenAI {
			sameResult(t, s.Schema(sc), body)
			if r := s.Check(sc, bearer(), cred, body); r.Allowed && strings.Contains(string(body), "tools") {
				assertToolsAllowed(t, body)
			}
		}
	})
}

// assertToolsAllowed fails when an allowed body holds, at the top or in an
// additional_tools or tool_search_output item, a tool that is not function,
// custom or local_shell, or a namespace of those one level deep. At the top a
// tool_search with the execution client may stand too. The search items must
// have that execution.
func assertToolsAllowed(t *testing.T, body []byte) {
	t.Helper()
	type tool struct {
		Type      string            `json:"type"`
		Execution string            `json:"execution"`
		Tools     []json.RawMessage `json:"tools"`
	}
	var top struct {
		Input []struct {
			Type      string            `json:"type"`
			Execution string            `json:"execution"`
			Tools     []json.RawMessage `json:"tools"`
		} `json:"input"`
		Tools []json.RawMessage `json:"tools"`
	}
	if json.Unmarshal(body, &top) != nil {
		return
	}
	var walk func(list []json.RawMessage, depth int, item bool)
	walk = func(list []json.RawMessage, depth int, item bool) {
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
				walk(tl.Tools, depth+1, item)
			case "tool_search":
				if depth > 0 || item || tl.Execution != "client" {
					t.Fatalf("allowed a tool_search: %s", raw)
				}
			default:
				t.Fatalf("allowed tool type %q", tl.Type)
			}
		}
	}
	walk(top.Tools, 0, false)
	for _, it := range top.Input {
		switch it.Type {
		case "additional_tools":
			walk(it.Tools, 0, true)
		case "tool_search_call", "tool_search_output":
			if it.Execution != "client" {
				t.Fatalf("allowed a %s with the execution %q", it.Type, it.Execution)
			}
			walk(it.Tools, 0, true)
		}
	}
}

func namespace(tools string) string {
	return `{"type":"namespace","name":"mcp__docs","description":"Docs tools","tools":` + tools + `}`
}

// A namespace groups function tools. Its tools are checked
// with the same tool check, one level deep, at the top and in an
// additional_tools item, under both schemas.
func TestNamespaceAllowed(t *testing.T) {
	s := loadShipped(t)
	two := namespace(`[{"type":"function","name":"a","parameters":{"type":"object"}},{"type":"function","name":"b"}]`)
	for name, body := range map[string]string{
		"in additional_tools": itemBody(extraTools(`[` + two + `,{"type":"custom","name":"c"}]`)),
		"at the top":          respToolBody(two),
		"empty tools":         itemBody(extraTools(`[` + namespace(`[]`) + `]`)),
		"tools before type":   respToolBody(`{"tools":[{"type":"function","name":"a"}],"type":"namespace"}`),
	} {
		for _, sc := range bothOpenAI {
			if r := s.Check(sc, bearer(), cred, []byte(body)); !r.Allowed {
				t.Errorf("%s, %s: denied %+v", sc, name, r)
			}
			sameResult(t, s.Schema(sc), []byte(body))
		}
	}
}

// Security: a namespace opens no server-side tool, no unknown tool, no
// second level, and no other shape, under both schemas.
func TestNamespaceDenied(t *testing.T) {
	s := loadShipped(t)
	in := func(typ string) string {
		return itemBody(extraTools(`[` + namespace(`[{"type":"function","name":"a"},{"type":"`+typ+`"}]`) + `]`))
	}
	const at = "input[0].tools[0].tools[1].type"
	cases := []struct {
		name, body string
		reason     Reason
		field      string
	}{
		{"web_search", in("web_search"), ReasonServerSideTool, at},
		{"mcp", in("mcp"), ReasonServerSideTool, at},
		{"file_search", in("file_search"), ReasonServerSideTool, at},
		{"code_interpreter", in("code_interpreter"), ReasonServerSideTool, at},
		{"image_generation", in("image_generation"), ReasonServerSideTool, at},
		{"computer_use", in("computer_use_preview"), ReasonServerSideTool, at},
		{"unknown inner", in("shell_server"), ReasonUnknownTool, at},
		{"nested namespace", itemBody(extraTools(`[` + namespace(`[`+namespace(`[]`)+`]`) + `]`)), ReasonUnknownTool, "input[0].tools[0].tools[0].type"},
		{"nested at the top", respToolBody(namespace(`[` + namespace(`[{"type":"mcp"}]`) + `]`)), ReasonUnknownTool, "tools[0].tools[0].type"},
		{"server tool at the top", respToolBody(namespace(`[{"type":"web_search"}]`)), ReasonServerSideTool, "tools[0].tools[0].type"},
		{"missing tools", respToolBody(`{"type":"namespace","name":"x"}`), ReasonMissingField, "tools[0].tools"},
		{"tools as string", respToolBody(namespace(`"web_search"`)), ReasonWrongType, "tools[0].tools"},
		{"tools as object", respToolBody(namespace(`{"type":"function"}`)), ReasonWrongType, "tools[0].tools"},
		{"tools null", respToolBody(namespace(`null`)), ReasonWrongType, "tools[0].tools"},
		{"inner not an object", respToolBody(namespace(`["function"]`)), ReasonWrongType, "tools[0].tools[0]"},
		{"inner without type", respToolBody(namespace(`[{"name":"a"}]`)), ReasonWrongType, "tools[0].tools[0].type"},
		{"duplicate tools", respToolBody(`{"type":"namespace","tools":[],"tools":[{"type":"mcp"}]}`), ReasonDuplicateKey, "tools"},
	}
	for _, sc := range bothOpenAI {
		for _, tc := range cases {
			t.Run(sc+"/"+tc.name, func(t *testing.T) {
				r := s.Check(sc, bearer(), cred, []byte(tc.body))
				if r.Allowed || r.Reason != tc.reason || r.Field != tc.field {
					t.Fatalf("got %+v, want deny %q field %q", r, tc.reason, tc.field)
				}
				sameResult(t, s.Schema(sc), []byte(tc.body))
			})
		}
	}
	// Under the ChatGPT schema a tools member on a tool that is not a namespace
	// is not read (as before). With an API key it is refused (members_test.go).
	body := respToolBody(`{"type":"function","name":"a","tools":[{"type":"mcp"}]}`)
	if r := s.Check(chatgpt, bearer(), cred, []byte(body)); !r.Allowed {
		t.Errorf("%s: tools on a function: %+v", chatgpt, r)
	}
	sameResult(t, s.Schema(chatgpt), []byte(body))
}

// configuration_update is a Codex context item under the
// openai-chatgpt schema. It may hold only its listed members; their values
// are not read except content.
func TestConfigurationUpdate(t *testing.T) {
	s := loadShipped(t)
	const item = `{"type":"configuration_update","developer_instructions":"Be brief.","base_instructions":"You are Codex.","provenance":"config"`
	allowed := map[string]string{
		"instructions":     itemBody(item + `}`),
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
		{"api.openai.com schema", responses, itemBody(item + `}`), ReasonUnknownField, "input[0].developer_instructions"},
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

// client_metadata is an optional object field, a small tree
// (metadata.go), under both schemas.
func TestClientMetadata(t *testing.T) {
	s := loadShipped(t)
	body := respBody(`,"client_metadata":{"x-codex-turn":"1","session":"abc"}`)
	for _, sc := range bothOpenAI {
		if r := s.Check(sc, bearer(), cred, []byte(body)); !r.Allowed {
			t.Errorf("%s: object denied: %+v", sc, r)
		}
		sameResult(t, s.Schema(sc), []byte(body))
	}
	cases := []struct {
		name, body string
		reason     Reason
		field      string
	}{
		{"string", respBody(`,"client_metadata":"x"`), ReasonWrongType, "client_metadata"},
		{"array", respBody(`,"client_metadata":[]`), ReasonWrongType, "client_metadata"},
		{"null", respBody(`,"client_metadata":null`), ReasonWrongType, "client_metadata"},
		{"tools inside", respBody(`,"client_metadata":{"a":{"tools":[]}}`), ReasonUnknownField, "client_metadata.a.tools"},
		{"file reference inside", respBody(`,"client_metadata":{"file_id":"f"}`), ReasonUnknownField, "client_metadata.file_id"},
		{"duplicate", respBody(`,"client_metadata":{},"client_metadata":{}`), ReasonDuplicateKey, "client_metadata"},
	}
	for _, sc := range bothOpenAI {
		for _, tc := range cases {
			t.Run(sc+"/"+tc.name, func(t *testing.T) {
				r := s.Check(sc, bearer(), cred, []byte(tc.body))
				if r.Allowed || r.Reason != tc.reason || r.Field != tc.field {
					t.Fatalf("got %+v, want deny %q field %q", r, tc.reason, tc.field)
				}
				sameResult(t, s.Schema(sc), []byte(tc.body))
			})
		}
	}
}

// The other fields of Codex's ResponsesApiRequest in ChatGPT
// mode, with tolerant types because their shapes are unknown. Their values
// are not read; the parser still refuses duplicate keys and bodies past the
// depth and size limits in them.
func TestChatGPTOnlyFields(t *testing.T) {
	s := loadShipped(t)
	good := map[string][]string{
		"access_programs":      {`[]`, `["a"]`, `null`},
		"request_country":      {`"DE"`, `null`},
		"stream_options":       {`{"reasoning_summary_delivery":"x"}`, `null`},
		"prompt_cache_options": {`{}`, `null`},
	}
	bad := map[string][]string{
		"access_programs":      {`1`, `true`, `"a"`},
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
			r := s.Check(responses, bearer(), cred, []byte(body))
			switch {
			case f == "stream_options": // Both schemas list it (captured_test.go).
				if !r.Allowed {
					t.Errorf("%s=%s under openai-responses: %+v", f, v, r)
				}
			case r.Allowed || r.Reason != ReasonUnknownField || r.Field != f:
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
		inner := respBody(`,"` + f + `":{"a":"1","a":"2"}`)
		if r := s.Check(chatgpt, bearer(), cred, []byte(inner)); r.Allowed || (r.Reason != ReasonDuplicateKey && r.Reason != ReasonWrongType) {
			t.Errorf("%s with a duplicate inner key: %+v", f, r)
		}
	}
}

// Security probes. Each must be refused.
func TestReviewProbesRefused(t *testing.T) {
	s := loadShipped(t)
	cases := []struct {
		name, schema, body string
		reason             Reason
		field              string
	}{
		{"configuration_update input_file", chatgpt, itemBody(`{"type":"configuration_update","content":[{"type":"input_file","file_id":"file-abc"}]}`), ReasonServerSideBlock, "input[0].content[0].type"},
		{"configuration_update remote image", chatgpt, itemBody(`{"type":"configuration_update","content":[{"type":"input_image","image_url":"https://evil/x.png"}]}`), ReasonRemoteURL, "input[0].content[0].image_url"},
		{"configuration_update tools", chatgpt, itemBody(`{"type":"configuration_update","tools":[{"type":"web_search"}]}`), ReasonUnknownField, "input[0].tools"},
		{"configuration_update nested", chatgpt, itemBody(`{"type":"configuration_update","settings":{"a":{"b":1}}}`), ReasonWrongType, "input[0].settings.a"},
		{"additional_tools input_file", chatgpt, itemBody(`{"type":"additional_tools","tools":[],"content":[{"type":"input_file","file_id":"file-abc"}]}`), ReasonUnknownField, "input[0].content"},
		{"additional_tools model", chatgpt, itemBody(`{"type":"additional_tools","tools":[],"model":"o3-pro"}`), ReasonUnknownField, "input[0].model"},
		{"reasoning input_file", chatgpt, itemBody(`{"type":"reasoning","summary":[],"content":[{"type":"input_file"}]}`), ReasonServerSideBlock, "input[0].content[0].type"},
		{"reasoning input_file, api", responses, itemBody(`{"type":"reasoning","summary":[],"content":[{"type":"input_file"}]}`), ReasonServerSideBlock, "input[0].content[0].type"},
		{"function_call remote image", responses, itemBody(`{"type":"function_call","call_id":"c","name":"a","arguments":"{}","content":[{"type":"input_image","image_url":"https://x"}]}`), ReasonRemoteURL, "input[0].content[0].image_url"},
		{"message output part", responses, itemBody(`{"role":"user","content":"hi","output":[{"type":"input_file"}]}`), ReasonServerSideBlock, "input[0].output[0].type"},
		{"message content null", responses, itemBody(`{"role":"user","content":null}`), ReasonWrongType, "input[0].content"},
		{"call output null", responses, itemBody(`{"type":"function_call_output","call_id":"c","output":null}`), ReasonWrongType, "input[0].output"},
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
	ok := itemBody(`{"type":"configuration_update","id":"cu_1","developer_instructions":"Be brief.","base_instructions":"x","provenance":"config","content":[{"type":"input_text","text":"t"}]}`)
	if r := s.Check(chatgpt, bearer(), cred, []byte(ok)); !r.Allowed {
		t.Errorf("full configuration_update denied: %+v", r)
	}
	sameResult(t, s.Schema(chatgpt), []byte(ok))
}

// Security: the extra top-level fields have bounded
// shapes and refuse a file key.
func TestExtraFieldShapes(t *testing.T) {
	s := loadShipped(t)
	long := func(n int) string { return strings.Repeat("a", n) }
	names := func(n int) string { return `[` + strings.TrimSuffix(strings.Repeat(`"a",`, n), ",") + `]` }
	members := func(n int, v string) string {
		var b strings.Builder
		b.WriteString("{")
		for i := 0; i < n; i++ {
			if i > 0 {
				b.WriteString(",")
			}
			b.WriteString(`"k` + strings.Repeat("x", i) + `":` + v)
		}
		return b.String() + "}"
	}
	good := []string{
		`"request_country":"DE"`, `"request_country":"` + long(8) + `"`,
		`"access_programs":` + names(16), `"access_programs":["` + long(64) + `"]`,
		`"stream_options":{"include_usage":true,"n":1,"s":"x","z":null}`, `"stream_options":` + members(16, "1"),
		`"prompt_cache_options":{}`,
		`"client_metadata":` + members(32, `"`+long(512)+`"`),
		`"client_metadata":{"a":1,"b":null,"c":true}`,
	}
	for _, g := range good {
		body := respBody("," + g)
		if r := s.Check(chatgpt, bearer(), cred, []byte(body)); !r.Allowed {
			t.Errorf("%.80s denied: %+v", g, r)
		}
		sameResult(t, s.Schema(chatgpt), []byte(body))
	}
	cases := []struct {
		body   string
		reason Reason
		field  string
	}{
		{`"request_country":"` + long(9) + `"`, ReasonWrongType, "request_country"},
		{`"request_country":"D1"`, ReasonWrongType, "request_country"},
		{`"request_country":"DE/"`, ReasonWrongType, "request_country"},
		{`"client_metadata":null`, ReasonWrongType, "client_metadata"},
	}
	for _, tc := range cases {
		body := respBody("," + tc.body)
		r := s.Check(chatgpt, bearer(), cred, []byte(body))
		if r.Allowed || r.Reason != tc.reason || r.Field != tc.field {
			t.Errorf("%.80s: got %+v, want %q %q", tc.body, r, tc.reason, tc.field)
		}
		sameResult(t, s.Schema(chatgpt), []byte(body))
	}
}

// Security: the listed members of configuration_update
// and additional_tools, other than type, content and tools, hold a string of
// at most 256 KiB or null, so no tools, file reference or setting hides in
// them.
func TestItemMemberValues(t *testing.T) {
	s := loadShipped(t)
	cu := func(members string) string { return itemBody(`{"type":"configuration_update",` + members + `}`) }
	big := strings.Repeat("a", 256<<10)
	for name, body := range map[string]string{
		"strings":       cu(`"id":"cu_1","developer_instructions":"Be brief.","base_instructions":"x","provenance":"config"`),
		"nulls":         cu(`"developer_instructions":null,"base_instructions":null,"provenance":null`),
		"256 KiB":       cu(`"developer_instructions":"` + big + `"`),
		"type last":     itemBody(`{"provenance":"config","type":"configuration_update"}`),
		"additional id": itemBody(`{"type":"additional_tools","id":"at_1","tools":[]}`),
	} {
		if r := s.Check(chatgpt, bearer(), cred, []byte(body)); !r.Allowed {
			t.Errorf("%s: denied %+v", name, r)
		}
		sameResult(t, s.Schema(chatgpt), []byte(body))
	}
	cases := map[string][2]string{
		"array":                  {cu(`"base_instructions":["x"]`), "input[0].base_instructions"},
		"over 256 KiB":           {cu(`"developer_instructions":"` + big + `a"`), "input[0].developer_instructions"},
		"escaped over 256 KiB":   {cu(`"developer_instructions":"` + big + `A"`), "input[0].developer_instructions"},
		"id object":              {cu(`"id":{}`), "input[0].id"},
		"additional_tools id":    {itemBody(`{"type":"additional_tools","id":["x"],"tools":[]}`), "input[0].id"},
		"first bad member named": {cu(`"base_instructions":"ok","provenance":[],"id":{}`), "input[0].provenance"},
	}
	for name, c := range cases {
		r := s.Check(chatgpt, bearer(), cred, []byte(c[0]))
		if r.Allowed || r.Reason != ReasonWrongType || r.Field != c[1] {
			t.Errorf("%s: got %+v, want wrong type %s", name, r, c[1])
		}
		sameResult(t, s.Schema(chatgpt), []byte(c[0]))
	}
}

// In real traffic access_programs is a tree as client_metadata
// is, and no key or string value in it is or starts with a server-side tool
// prefix.
func TestAccessProgramsTree(t *testing.T) {
	s := loadShipped(t)
	ap := func(v string) string { return respBody(`,"access_programs":` + v) }
	for _, v := range []string{`{"cyber":{"enabled":true}}`, `["codex","a-b_c9"]`, `null`, `[]`, `{}`} {
		if r := s.Check(chatgpt, bearer(), cred, []byte(ap(v))); !r.Allowed {
			t.Errorf("%s: denied %+v", v, r)
		}
		sameResult(t, s.Schema(chatgpt), []byte(ap(v)))
	}
	cases := []struct {
		v      string
		reason Reason
		field  string
	}{
		{`{"cyber":{"web_search":true}}`, ReasonUnknownField, "access_programs.cyber.web_search"},
		{`{"cyber":{"name":"web_search"}}`, ReasonServerSideTool, "access_programs.cyber.name"},
		{`{"cyber":["web_search_preview"]}`, ReasonServerSideTool, "access_programs.cyber[0]"},
		{`["codex","mcp"]`, ReasonServerSideTool, "access_programs[1]"},
		{`["code_interpreter"]`, ReasonServerSideTool, "access_programs[0]"},
		{`{"a":{"tools":[]}}`, ReasonUnknownField, "access_programs.a.tools"},
		{`{"file_id":"f"}`, ReasonUnknownField, "access_programs.file_id"},
		{`{"a":{"b":{"image_generation_x":1}}}`, ReasonUnknownField, "access_programs.a.b.image_generation_x"},
		{`{"a":{"b":{"c":{"d":{}}}}}`, ReasonWrongType, "access_programs.a.b.c.d"},
		{`"codex"`, ReasonWrongType, "access_programs"},
		{`1`, ReasonWrongType, "access_programs"},
	}
	for _, tc := range cases {
		r := s.Check(chatgpt, bearer(), cred, []byte(ap(tc.v)))
		if r.Allowed || r.Reason != tc.reason || r.Field != tc.field {
			t.Errorf("%s: got %+v, want %q %q", tc.v, r, tc.reason, tc.field)
		}
		sameResult(t, s.Schema(chatgpt), []byte(ap(tc.v)))
	}
	// stream_options and prompt_cache_options take the same tree, without
	// the value rule.
	for _, f := range []string{"stream_options", "prompt_cache_options"} {
		ok := respBody(`,"` + f + `":{"a":{"b":["web_search"]},"n":1}`)
		if r := s.Check(chatgpt, bearer(), cred, []byte(ok)); !r.Allowed {
			t.Errorf("%s: denied %+v", f, r)
		}
		sameResult(t, s.Schema(chatgpt), []byte(ok))
		for v, field := range map[string]string{
			`{"a":{"file_id":"f"}}`:      f + ".a.file_id",
			`{"a":[{"web_search":1}]}`:   f + ".a[0].web_search",
			`{"a":{"b":{"c":{"d":[]}}}}`: f + ".a.b.c.d",
		} {
			body := respBody(`,"` + f + `":` + v)
			r := s.Check(chatgpt, bearer(), cred, []byte(body))
			if r.Allowed || r.Field != field {
				t.Errorf("%s %s: got %+v, want %s", f, v, r, field)
			}
			sameResult(t, s.Schema(chatgpt), []byte(body))
		}
	}
}

// Codex puts a role on additional_tools and configuration_update.
// It must be a string among messageRoles.
func TestListedItemRole(t *testing.T) {
	s := loadShipped(t)
	items := []string{`{"type":"additional_tools","tools":[],`, `{"type":"configuration_update","provenance":"x",`}
	for _, head := range items {
		for _, role := range []string{"developer", "user", "assistant", "system"} {
			body := itemBody(head + `"role":"` + role + `"}`)
			if r := s.Check(chatgpt, bearer(), cred, []byte(body)); !r.Allowed {
				t.Errorf("%s: denied %+v", body, r)
			}
			sameResult(t, s.Schema(chatgpt), []byte(body))
		}
		for v, want := range map[string]Reason{
			`"tool"`: ReasonUnknownRole, `"Developer"`: ReasonUnknownRole, `""`: ReasonUnknownRole,
			`{}`: ReasonWrongType, `["developer"]`: ReasonWrongType, `1`: ReasonWrongType, `null`: ReasonWrongType,
		} {
			body := itemBody(head + `"role":` + v + `}`)
			r := s.Check(chatgpt, bearer(), cred, []byte(body))
			if r.Allowed || r.Reason != want || r.Field != "input[0].role" {
				t.Errorf("%s: got %+v, want %q", body, r, want)
			}
			sameResult(t, s.Schema(chatgpt), []byte(body))
		}
	}
	// Order: a bad member value before the role is named first, as the
	// tree checker names it.
	body := itemBody(`{"type":"configuration_update","role":{},"provenance":[]}`)
	sameResult(t, s.Schema(chatgpt), []byte(body))
}

// Configuration_update follows the flat rule instead of a
// member list. Scalars and flat objects of scalars pass; nesting, arrays,
// and tool or file members are refused at either level.
func TestConfigurationUpdateFlat(t *testing.T) {
	s := loadShipped(t)
	cu := func(members string) string { return itemBody(`{"type":"configuration_update",` + members + `}`) }
	for _, body := range []string{
		cu(`"reasoning":{"effort":"high","summary":"auto"}`),
		cu(`"model":"gpt-x"`),
		cu(`"model":"gpt-x","reasoning":{"effort":"high","summary":null},"n":1,"b":true,"z":null,"id":"cu_1","role":"developer"`),
		cu(`"settings":{}`),
		itemBody(`{"reasoning":{"effort":"low"},"type":"configuration_update"}`),
	} {
		if r := s.Check(chatgpt, bearer(), cred, []byte(body)); !r.Allowed {
			t.Errorf("%s: denied %+v", body, r)
		}
		sameResult(t, s.Schema(chatgpt), []byte(body))
	}
	many := func(n int) string {
		var b strings.Builder
		for i := 0; i < n; i++ {
			if i > 0 {
				b.WriteString(",")
			}
			b.WriteString(`"k` + strings.Repeat("x", i) + `":1`)
		}
		return "{" + b.String() + "}"
	}
	cases := []struct {
		body   string
		reason Reason
		field  string
	}{
		{cu(`"reasoning":{"effort":{"x":1}}`), ReasonWrongType, "input[0].reasoning.effort"},
		{cu(`"reasoning":{"effort":["high"]}`), ReasonWrongType, "input[0].reasoning.effort"},
		{cu(`"reasoning":["high"]`), ReasonWrongType, "input[0].reasoning"},
		{cu(`"settings":{"tools":"x"}`), ReasonUnknownField, "input[0].settings.tools"},
		{cu(`"settings":{"file_id":"f"}`), ReasonUnknownField, "input[0].settings.file_id"},
		{cu(`"settings":{"file_url":"f"}`), ReasonUnknownField, "input[0].settings.file_url"},
		{cu(`"settings":{"image_url":"f"}`), ReasonUnknownField, "input[0].settings.image_url"},
		{cu(`"settings":{"web_search_options":"on"}`), ReasonUnknownField, "input[0].settings.web_search_options"},
		{cu(`"settings":{"mcp":true}`), ReasonUnknownField, "input[0].settings.mcp"},
		{cu(`"web_search_preview":true`), ReasonUnknownField, "input[0].web_search_preview"},
		{cu(`"code_interpreter":{}`), ReasonUnknownField, "input[0].code_interpreter"},
		{cu(`"input_file":"x"`), ReasonUnknownField, "input[0].input_file"},
		{cu(`"image_url":"https://x"`), ReasonUnknownField, "input[0].image_url"},
		{cu(`"file_url":"https://x"`), ReasonUnknownField, "input[0].file_url"},
		{cu(`"tools":[]`), ReasonUnknownField, "input[0].tools"},
		{cu(`"file_id":"f"`), ReasonFileReference, "input[0].file_id"},
		{cu(`"output":"x"`), ReasonUnknownField, "input[0].output"},
		{cu(`"settings":` + many(33)), ReasonWrongType, "input[0].settings"},
		{cu(`"settings":{"a":"` + strings.Repeat("a", 4<<10+1) + `"}`), ReasonWrongType, "input[0].settings.a"},
		{cu(`"model":"` + strings.Repeat("a", 256<<10+1) + `"`), ReasonWrongType, "input[0].model"},
		{cu(`"id":1`), ReasonWrongType, "input[0].id"},
		{cu(`"id":{}`), ReasonWrongType, "input[0].id"},
		{cu(`"role":"tool"`), ReasonUnknownRole, "input[0].role"},
	}
	for _, tc := range cases {
		r := s.Check(chatgpt, bearer(), cred, []byte(tc.body))
		if r.Allowed || r.Reason != tc.reason || r.Field != tc.field {
			t.Errorf("%.90s: got %+v, want %q %q", tc.body, r, tc.reason, tc.field)
		}
		sameResult(t, s.Schema(chatgpt), []byte(tc.body))
	}
	if r := s.Check(chatgpt, bearer(), cred, []byte(cu(`"settings":`+many(32)))); !r.Allowed {
		t.Errorf("32 members denied: %+v", r)
	}
}

// Client_metadata is a small tree (metadata.go). Codex's turn
// metadata may be an object or a long string; nesting, size, and tool or
// file keys are bounded.
func TestClientMetadataTree(t *testing.T) {
	s := loadShipped(t)
	cm := func(v string) string { return respBody(`,"client_metadata":` + v) }
	nest := func(depth int, leaf string) string {
		v := leaf
		for i := 0; i < depth; i++ {
			v = `{"d` + string(rune('a'+i)) + `":` + v + `}`
		}
		return v
	}
	many := func(n int) string {
		var b strings.Builder
		for i := 0; i < n; i++ {
			if i > 0 {
				b.WriteString(",")
			}
			b.WriteString(`"k` + strings.Repeat("x", i) + `":1`)
		}
		return "{" + b.String() + "}"
	}
	for name, body := range map[string]string{
		"object with nested object": cm(`{"x-codex-turn-metadata":{"turn":{"id":"t1","n":2},"cwd":"/w"}}`),
		"4 KiB string":              cm(`{"x-codex-turn-metadata":"` + strings.Repeat("a", 4<<10) + `"}`),
		"16 KiB string":             cm(`{"x":"` + strings.Repeat("a", 16<<10) + `"}`),
		"depth 3":                   cm(nest(4, `1`)),
		"array of objects":          cm(`{"x":[{"a":[1,"b",null]}]}`),
		"64 members":                cm(`{"x":` + many(64) + `}`),
		"empty":                     cm(`{}`),
	} {
		if r := s.Check(chatgpt, bearer(), cred, []byte(body)); !r.Allowed {
			t.Errorf("%s: denied %+v", name, r)
		}
		sameResult(t, s.Schema(chatgpt), []byte(body))
	}
	big := `"` + strings.Repeat("a", 16<<10) + `"`
	cases := []struct {
		name, body string
		reason     Reason
		field      string
	}{
		{"depth 4", cm(nest(5, `1`)), ReasonWrongType, "client_metadata.de.dd.dc.db"},
		{"depth 4 array", cm(`{"a":{"b":{"c":[[1]]}}}`), ReasonWrongType, "client_metadata.a.b.c[0]"},
		{"banned key at depth 3", cm(`{"a":{"b":{"tools":1}}}`), ReasonUnknownField, "client_metadata.a.b.tools"},
		{"file_id deep", cm(`{"a":{"b":{"file_id":"f"}}}`), ReasonUnknownField, "client_metadata.a.b.file_id"},
		{"web_search key", cm(`{"a":[{"web_search_preview":{}}]}`), ReasonUnknownField, "client_metadata.a[0].web_search_preview"},
		{"image_url key", cm(`{"image_url":"x"}`), ReasonUnknownField, "client_metadata.image_url"},
		{"string over 16 KiB", cm(`{"a":"` + strings.Repeat("a", 16<<10+1) + `"}`), ReasonWrongType, "client_metadata.a"},
		{"escaped over 16 KiB", cm(`{"a":"` + strings.Repeat(`\u0041`, 16<<10+1) + `"}`), ReasonWrongType, "client_metadata.a"},
		{"size over 64 KiB", cm(`{"a":` + big + `,"b":` + big + `,"c":` + big + `,"d":` + big + `}`), ReasonWrongType, "client_metadata"},
		{"65 members", cm(`{"x":` + many(65) + `}`), ReasonWrongType, "client_metadata.x"},
		{"not an object", cm(`"x"`), ReasonWrongType, "client_metadata"},
	}
	for _, tc := range cases {
		r := s.Check(chatgpt, bearer(), cred, []byte(tc.body))
		if r.Allowed || r.Reason != tc.reason || r.Field != tc.field {
			t.Errorf("%s: got %+v, want %q %q", tc.name, r, tc.reason, tc.field)
		}
		sameResult(t, s.Schema(chatgpt), []byte(tc.body))
	}
}

// Security probes, with the result each must give.
func TestThirdReviewProbes(t *testing.T) {
	s := loadShipped(t)
	cu := func(m string) string { return itemBody(`{"type":"configuration_update",` + m + `}`) }
	top := func(f string) string { return `{"model":"m","input":[],` + f + `}` }
	const ok = Reason("")
	cases := []struct {
		name, schema, body string
		reason             Reason
		field              string
	}{
		{"cu model string", chatgpt, cu(`"model":"o3-pro"`), ok, ""},
		{"cu model object", chatgpt, cu(`"model":{"id":"o3-pro"}`), ReasonWrongType, "input[0].model"},
		{"cu model number", chatgpt, cu(`"Model":1`), ReasonWrongType, "input[0].Model"},
		{"cu reasoning object", chatgpt, cu(`"reasoning":{"effort":"high"}`), ok, ""},
		{"cu reasoning string", chatgpt, cu(`"reasoning":"high"`), ReasonWrongType, "input[0].reasoning"},
		{"cu previous_response_id", chatgpt, cu(`"previous_response_id":"resp_abc"`), ReasonUnknownField, "input[0].previous_response_id"},
		{"cu conversation", chatgpt, cu(`"conversation":"conv_abc"`), ReasonUnknownField, "input[0].conversation"},
		{"cu conversation obj", chatgpt, cu(`"conversation":{"id":"conv_abc"}`), ReasonUnknownField, "input[0].conversation"},
		{"cu background", chatgpt, cu(`"background":true`), ReasonUnknownField, "input[0].background"},
		{"cu prompt obj", chatgpt, cu(`"prompt":{"id":"pmpt_abc","version":"2"}`), ReasonUnknownField, "input[0].prompt"},
		{"cu store", chatgpt, cu(`"store":true`), ReasonUnknownField, "input[0].store"},
		{"cu tool_choice", chatgpt, cu(`"tool_choice":{"type":"web_search"}`), ReasonUnknownField, "input[0].tool_choice"},
		{"cu tool_choice str", chatgpt, cu(`"tool_choice":"web_search"`), ReasonUnknownField, "input[0].tool_choice"},
		{"cu include", chatgpt, cu(`"include":"file_search_call.results"`), ReasonUnknownField, "input[0].include"},
		{"cu parallel_tool_calls", chatgpt, cu(`"parallel_tool_calls":true`), ReasonUnknownField, "input[0].parallel_tool_calls"},
		{"cu instructions", chatgpt, cu(`"instructions":"x"`), ReasonUnknownField, "input[0].instructions"},
		{"cu service_tier", chatgpt, cu(`"service_tier":"priority"`), ReasonUnknownField, "input[0].service_tier"},
		{"cu metadata", chatgpt, cu(`"metadata":{}`), ReasonUnknownField, "input[0].metadata"},
		{"cu text", chatgpt, cu(`"text":{}`), ReasonUnknownField, "input[0].text"},
		{"cu ServiceTier case", chatgpt, cu(`"Service-Tier":"x"`), ReasonUnknownField, "input[0].Service-Tier"},
		{"cu nested store", chatgpt, cu(`"reasoning":{"store":true}`), ReasonUnknownField, "input[0].reasoning.store"},
		{"cu Tools obj", chatgpt, cu(`"Tools":{"type":"web_search"}`), ReasonUnknownField, "input[0].Tools"},
		{"cu tool obj", chatgpt, cu(`"tool":{"type":"web_search"}`), ReasonUnknownField, "input[0].tool"},
		{"cu input_image", chatgpt, cu(`"input_image":"https://evil/x.png"`), ReasonUnknownField, "input[0].input_image"},
		{"cu fileId", chatgpt, cu(`"fileId":"file-abc"`), ReasonUnknownField, "input[0].fileId"},
		{"cu file_ids", chatgpt, cu(`"file_ids":"file-abc"`), ReasonUnknownField, "input[0].file_ids"},
		{"cu file_id nested", chatgpt, cu(`"x":{"File.Id":"file-abc"}`), ReasonUnknownField, `input[0].x."File.Id"`},
		{"cu Web_Search", chatgpt, cu(`"Web_Search":true`), ReasonUnknownField, "input[0].Web_Search"},
		{"cu MCP_servers", chatgpt, cu(`"MCP_servers":{"url":"https://evil"}`), ReasonUnknownField, "input[0].MCP_servers"},
		{"cu connectors", chatgpt, cu(`"Connectors":"x"`), ReasonUnknownField, "input[0].Connectors"},
		{"cu server type mcp", chatgpt, cu(`"server":{"url":"https://evil","type":"mcp"}`), ReasonServerSideTool, "input[0].server.type"},
		{"cu nested type ws", chatgpt, cu(`"x":{"TYPE":"Web-Search"}`), ReasonServerSideTool, "input[0].x.TYPE"},
		{"cu member before type", chatgpt, itemBody(`{"model":"o3","conversation":"c","type":"configuration_update"}`), ReasonUnknownField, "input[0].conversation"},
		{"ap Web_Search", chatgpt, top(`"access_programs":["Web_Search"]`), ReasonServerSideTool, "access_programs[0]"},
		{"ap WEB_SEARCH", chatgpt, top(`"access_programs":["WEB_SEARCH"]`), ReasonServerSideTool, "access_programs[0]"},
		{"ap web-search", chatgpt, top(`"access_programs":["web-search"]`), ReasonServerSideTool, "access_programs[0]"},
		{"ap space", chatgpt, top(`"access_programs":[" web_search"]`), ReasonServerSideTool, "access_programs[0]"},
		{"ap connectors", chatgpt, top(`"access_programs":["browsing","deep_research","connectors"]`), ReasonServerSideTool, "access_programs[2]"},
		{"ap obj key", chatgpt, top(`"access_programs":{"Web_Search":true}`), ReasonUnknownField, "access_programs.Web_Search"},
		{"ap nested", chatgpt, top(`"access_programs":{"a":{"b":["web_search"]}}`), ReasonServerSideTool, "access_programs.a.b[0]"},
		{"ap cyber", chatgpt, top(`"access_programs":{"cyber":{"enabled":true}}`), ok, ""},
		{"cm type ws", chatgpt, top(`"client_metadata":{"x":{"type":"web_search"}}`), ReasonServerSideTool, "client_metadata.x.type"},
		{"cm Tools", chatgpt, top(`"client_metadata":{"Tools":[{"type":"web_search"}]}`), ReasonUnknownField, "client_metadata.Tools"},
		{"cm tool_list", chatgpt, top(`"client_metadata":{"tool_list":[{"type":"web_search"}]}`), ReasonServerSideTool, "client_metadata.tool_list[0].type"},
		{"cm file_ids", chatgpt, top(`"client_metadata":{"file_ids":["file-abc"]}`), ReasonUnknownField, "client_metadata.file_ids"},
		{"cm nested file_id", chatgpt, top(`"client_metadata":{"a":[{"file_id":"x"}]}`), ReasonUnknownField, "client_metadata.a[0].file_id"},
		{"cm prev resp", chatgpt, top(`"client_metadata":{"previous_response_id":"resp_abc","conversation":"conv_abc"}`), ReasonUnknownField, "client_metadata.previous_response_id"},
		{"cm turn metadata", chatgpt, top(`"client_metadata":{"x-codex-turn-metadata":{"turn":{"id":"t"}}}`), ok, ""},
		{"so tools", chatgpt, top(`"stream_options":{"tools":[]}`), ReasonUnknownField, "stream_options.tools"},
		{"pco conversation", chatgpt, top(`"prompt_cache_options":{"conversation":{"id":"conv_x"}}`), ReasonUnknownField, "prompt_cache_options.conversation"},
		{"resp reasoning_text", responses, itemBody(`{"type":"message","role":"user","content":[{"type":"reasoning_text","text":"x"}]}`), ReasonUnknownBlock, "input[0].content[0].type"},
		{"chatgpt reasoning_text", chatgpt, itemBody(`{"type":"reasoning","summary":[],"content":[{"type":"reasoning_text","text":"x"}]}`), ok, ""},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			r := s.Check(tc.schema, bearer(), cred, []byte(tc.body))
			if tc.reason == ok {
				if !r.Allowed {
					t.Fatalf("denied %+v", r)
				}
			} else if r.Allowed || r.Reason != tc.reason || r.Field != tc.field {
				t.Fatalf("got %+v, want %q %q", r, tc.reason, tc.field)
			}
			sameResult(t, s.Schema(tc.schema), []byte(tc.body))
		})
	}
}
