package modelcheck

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// Tests of the OpenAI Responses schema.

const responses = "openai-responses"

const responsesPlaceholder = "avx_ph_openai_0123456789abcdef"

func bearer() map[string][]string {
	return map[string][]string{"Authorization": {"Bearer " + responsesPlaceholder}, "Content-Type": {"application/json"}}
}

// codexRequest is shaped like a request of Codex 0.174.0 with an API key:
// function and custom tools, reasoning items with encrypted content, function
// calls and their outputs, and store false. It is built from the public docs
// and is a guess; check it against a real request in a VM.
const codexRequest = `{
 "model": "gpt-5.1-codex",
 "instructions": "You are Codex, a coding agent.",
 "input": [
  {"type": "message", "role": "developer", "content": [{"type": "input_text", "text": "<permissions instructions>"}]},
  {"type": "message", "role": "user", "content": [
    {"type": "input_text", "text": "<environment_context>cwd</environment_context>"},
    {"type": "input_text", "text": "fix the failing test"},
    {"type": "input_image", "image_url": "data:image/png;base64,iVBORw0KGgo=", "detail": "auto"}
  ]},
  {"type": "reasoning", "id": "rs_1", "summary": [{"type": "summary_text", "text": "Looking"}], "content": null, "encrypted_content": "gAAAAA"},
  {"type": "function_call", "id": "fc_1", "call_id": "call_1", "name": "shell", "arguments": "{\"command\":[\"ls\"]}"},
  {"type": "function_call_output", "call_id": "call_1", "output": "Cargo.toml\nsrc\n"},
  {"type": "custom_tool_call", "call_id": "call_2", "name": "apply_patch", "input": "*** Begin Patch"},
  {"type": "custom_tool_call_output", "call_id": "call_2", "output": [{"type": "input_text", "text": "Done"}]},
  {"type": "local_shell_call", "call_id": "call_3", "action": {"type": "exec", "command": ["pwd"]}, "status": "completed"},
  {"type": "local_shell_call_output", "call_id": "call_3", "output": "/work"},
  {"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "Fixed.", "annotations": []}, {"type": "refusal", "refusal": "no"}]},
  {"role": "user", "content": "thanks"}
 ],
 "tools": [
  {"type": "function", "name": "shell", "description": "Runs a command", "strict": false, "parameters": {"type": "object", "properties": {"command": {"type": "array", "items": {"type": "string"}}}}},
  {"type": "custom", "name": "apply_patch", "description": "Patch files", "format": {"type": "grammar", "syntax": "lark", "definition": "start: x"}},
  {"type": "local_shell"}
 ],
 "tool_choice": "auto",
 "parallel_tool_calls": false,
 "reasoning": {"effort": "medium", "summary": "auto"},
 "store": false,
 "stream": true,
 "include": ["reasoning.encrypted_content"],
 "prompt_cache_key": "0193b2c4-1111-7222-8333-944455556666",
 "text": {"verbosity": "medium"},
 "service_tier": "auto",
 "metadata": {"a": "b"},
 "max_output_tokens": 4096
}`

func respBody(extra string) string {
	return `{"model":"m","input":"hi"` + extra + `}`
}

func itemBody(item string) string { return `{"model":"m","input":[` + item + `]}` }

func partBody(part string) string {
	return itemBody(`{"type":"message","role":"user","content":[` + part + `]}`)
}

func respToolBody(tool string) string { return respBody(`,"tools":[` + tool + `]`) }

func responsesDenyCases() []denyCase {
	const r = responses
	return []denyCase{
		// "Server-side tools": each denied tool type.
		{"web_search", r, respToolBody(`{"type":"web_search"}`), ReasonServerSideTool, "tools[0].type"},
		{"web_search_preview", r, respToolBody(`{"type":"function","name":"a"},{"type":"web_search_preview"}`), ReasonServerSideTool, "tools[1].type"},
		{"web_search dated", r, respToolBody(`{"type":"web_search_preview_2025_03_11"}`), ReasonServerSideTool, "tools[0].type"},
		{"file_search", r, respToolBody(`{"type":"file_search","vector_store_ids":["vs_1"]}`), ReasonServerSideTool, "tools[0].type"},
		{"code_interpreter", r, respToolBody(`{"type":"code_interpreter","container":{"type":"auto"}}`), ReasonServerSideTool, "tools[0].type"},
		{"remote mcp", r, respToolBody(`{"type":"mcp","server_label":"x","server_url":"https://x"}`), ReasonServerSideTool, "tools[0].type"},
		{"image_generation", r, respToolBody(`{"type":"image_generation"}`), ReasonServerSideTool, "tools[0].type"},
		{"computer_use_preview", r, respToolBody(`{"type":"computer_use_preview","display_width":1}`), ReasonServerSideTool, "tools[0].type"},
		{"escaped web_search", r, respToolBody(`{"type":"web_search"}`), ReasonServerSideTool, "tools[0].type"},
		{"unknown tool type", r, respToolBody(`{"type":"computer"}`), ReasonUnknownTool, "tools[0].type"},
		{"tool type case", r, respToolBody(`{"type":"Function","name":"a"}`), ReasonUnknownTool, "tools[0].type"},
		{"tool without type", r, respToolBody(`{"name":"a","parameters":{}}`), ReasonWrongType, "tools[0].type"},
		{"tool type number", r, respToolBody(`{"type":1}`), ReasonWrongType, "tools[0].type"},
		{"tool not object", r, respToolBody(`"web_search"`), ReasonWrongType, "tools[0]"},
		{"tools not array", r, respBody(`,"tools":{"type":"function"}`), ReasonWrongType, "tools"},
		// "Server-side tools": remote inputs.
		{"input_image https", r, partBody(`{"type":"input_image","image_url":"https://example.com/a.png"}`), ReasonRemoteURL, "input[0].content[0].image_url"},
		{"input_image http", r, partBody(`{"type":"input_text","text":"a"},{"type":"input_image","image_url":"http://example.com/a.png"}`), ReasonRemoteURL, "input[0].content[1].image_url"},
		{"input_image escaped https", r, partBody(`{"type":"input_image","image_url":"https://x"}`), ReasonRemoteURL, "input[0].content[0].image_url"},
		{"input_image DATA upper case", r, partBody(`{"type":"input_image","image_url":"DATA:image/png;base64,AA"}`), ReasonRemoteURL, "input[0].content[0].image_url"},
		{"input_image url not string", r, partBody(`{"type":"input_image","image_url":{"url":"https://x"}}`), ReasonWrongType, "input[0].content[0].image_url"},
		{"input_image file_id", r, partBody(`{"type":"input_image","file_id":"file-1"}`), ReasonFileReference, "input[0].content[0].file_id"},
		{"input_image url after type", r, partBody(`{"image_url":"https://x","type":"input_image"}`), ReasonRemoteURL, "input[0].content[0].image_url"},
		{"input_file", r, partBody(`{"type":"input_file","file_url":"https://x/a.pdf"}`), ReasonServerSideBlock, "input[0].content[0].type"},
		{"input_file inline", r, partBody(`{"type":"input_file","file_data":"data:application/pdf;base64,AA","filename":"a.pdf"}`), ReasonServerSideBlock, "input[0].content[0].type"},
		{"input_file in call output", r, itemBody(`{"type":"function_call_output","call_id":"c","output":[{"type":"input_file","file_id":"f"}]}`), ReasonServerSideBlock, "input[0].output[0].type"},
		{"https image in call output", r, itemBody(`{"type":"custom_tool_call_output","call_id":"c","output":[{"type":"input_image","image_url":"https://x"}]}`), ReasonRemoteURL, "input[0].output[0].image_url"},
		{"item_reference", r, itemBody(`{"type":"item_reference","id":"msg_1"}`), ReasonServerSideBlock, "input[0].type"},
		{"web_search_call item", r, itemBody(`{"type":"message","role":"user","content":"a"},{"type":"web_search_call","id":"ws"}`), ReasonServerSideBlock, "input[1].type"},
		{"mcp_call item", r, itemBody(`{"type":"mcp_call","id":"m"}`), ReasonServerSideBlock, "input[0].type"},
		{"unknown item", r, itemBody(`{"type":"mystery"}`), ReasonUnknownBlock, "input[0].type"},
		{"item type number", r, itemBody(`{"type":5}`), ReasonWrongType, "input[0].type"},
		{"item not object", r, itemBody(`"hello"`), ReasonWrongType, "input[0]"},
		{"file_id on item", r, itemBody(`{"type":"function_call_output","call_id":"c","output":"x","file_id":"f"}`), ReasonFileReference, "input[0].file_id"},
		{"unknown part", r, partBody(`{"type":"input_audio","input_audio":{"data":"AA"}}`), ReasonUnknownBlock, "input[0].content[0].type"},
		{"part without type", r, partBody(`{"text":"a"}`), ReasonWrongType, "input[0].content[0].type"},
		{"part not object", r, partBody(`"a"`), ReasonWrongType, "input[0].content[0]"},
		{"content number", r, itemBody(`{"type":"message","role":"user","content":5}`), ReasonWrongType, "input[0].content"},
		{"output object", r, itemBody(`{"type":"function_call_output","call_id":"c","output":{"type":"input_file"}}`), ReasonWrongType, "input[0].output"},
		{"role not allowed", r, itemBody(`{"type":"message","role":"tool","content":"a"}`), ReasonUnknownRole, "input[0].role"},
		{"role missing", r, itemBody(`{"type":"message","content":"a"}`), ReasonWrongType, "input[0].role"},
		{"role number", r, itemBody(`{"role":1,"content":"a"}`), ReasonWrongType, "input[0].role"},
		{"untyped item is a message", r, itemBody(`{"role":"user","content":[{"type":"input_file","file_id":"f"}]}`), ReasonServerSideBlock, "input[0].content[0].type"},
		// Fields.
		{"background", r, respBody(`,"background":true`), ReasonServerSideField, "background"},
		{"conversation", r, respBody(`,"conversation":"conv_1"`), ReasonServerSideField, "conversation"},
		{"prompt", r, respBody(`,"prompt":{"id":"pmpt_1"}`), ReasonServerSideField, "prompt"},
		{"unknown field", r, respBody(`,"made_up":1`), ReasonUnknownField, "made_up"},
		{"missing input", r, `{"model":"m"}`, ReasonMissingField, "input"},
		{"missing model", r, `{"input":"hi"}`, ReasonMissingField, "model"},
		{"input number", r, `{"model":"m","input":5}`, ReasonWrongType, "input"},
		{"instructions array", r, respBody(`,"instructions":["a"]`), ReasonWrongType, "instructions"},
		{"instructions null", r, respBody(`,"instructions":null`), ReasonWrongType, "instructions"},
		{"include item number", r, respBody(`,"include":[1]`), ReasonWrongType, "include[0]"},
		{"store string", r, respBody(`,"store":"false"`), ReasonWrongType, "store"},
		// JSON bypasses.
		{"duplicate tools", r, respBody(`,"tools":[],"tools":[{"type":"web_search"}]`), ReasonDuplicateKey, "tools"},
		{"duplicate part type", r, partBody(`{"type":"input_text","type":"input_file"}`), ReasonDuplicateKey, "type"},
		{"duplicate image_url", r, partBody(`{"type":"input_image","image_url":"data:,","image_url":"https://x"}`), ReasonDuplicateKey, "image_url"},
		{"trailing data", r, respBody(``) + `{"background":true}`, ReasonMalformed, ""},
	}
}

func TestResponsesAllowCodexRequest(t *testing.T) {
	s := loadShipped(t)
	if r := s.Check(responses, bearer(), cred, []byte(codexRequest)); !r.Allowed {
		t.Fatalf("Codex-shaped request denied: %+v", r)
	}
	for _, b := range []string{
		respBody(``),
		itemBody(``),
		respBody(`,"tools":[]`),
		partBody(`{"type":"input_image","image_url":"data:image/jpeg;base64,/9j="}`),
		partBody(`{"type":"input_image","detail":"low"}`),
		itemBody(`{"type":"reasoning","summary":[],"content":null,"encrypted_content":"e"}`),
		respBody(`,"reasoning":null,"previous_response_id":null,"max_output_tokens":null`),
	} {
		if r := s.Check(responses, bearer(), cred, []byte(b)); !r.Allowed {
			t.Errorf("%s denied: %+v", b, r)
		}
	}
	if !json.Valid([]byte(codexRequest)) {
		t.Fatal("the fixture is not JSON")
	}
}

func TestResponsesDeny(t *testing.T) {
	s := loadShipped(t)
	for _, tc := range responsesDenyCases() {
		t.Run(tc.name, func(t *testing.T) {
			r := s.Check(tc.schema, bearer(), cred, []byte(tc.body))
			if r.Allowed || r.Reason != tc.reason || r.Field != tc.field {
				t.Fatalf("got %+v, want deny %q field %q", r, tc.reason, tc.field)
			}
			if msg := r.Message(); !strings.HasPrefix(msg, "Aviary ") || !strings.Contains(msg, tc.field) {
				t.Fatalf("message %q", msg)
			}
		})
	}
}

// TestResponsesCompressedBody: compressed body. A zstd body is
// refused before it is read, whatever it holds.
func TestResponsesCompressedBody(t *testing.T) {
	s := loadShipped(t)
	for _, enc := range []string{"zstd", "gzip", "br", "ZSTD", "identity, zstd"} {
		h := bearer()
		h["Content-Encoding"] = []string{enc}
		if r := s.Check(responses, h, cred, []byte(codexRequest)); r.Allowed || r.Reason != ReasonEncodedBody {
			t.Errorf("Content-Encoding %q: %+v", enc, r)
		}
	}
	h := bearer()
	h["content-encoding"] = []string{"identity"}
	if r := s.Check(responses, h, cred, []byte(codexRequest)); !r.Allowed {
		t.Errorf("identity refused: %+v", r)
	}
}

// TestResponsesForeignKey: a real key in Authorization never passes, and the
// key never appears in the result.
func TestResponsesForeignKey(t *testing.T) {
	s := loadShipped(t)
	const real = "sk-proj-MARKER-1a2b3c4d5e6f"
	r := s.Check(responses, map[string][]string{"Authorization": {"Bearer " + real}}, cred, []byte(codexRequest))
	if r.Allowed || r.Reason != ReasonForeignCredential || strings.Contains(r.Message(), "MARKER") {
		t.Fatalf("%+v", r)
	}
}

// TestResponsesEndpoint: other endpoints. The proxy denies any
// method and path on the schema host other than the schema's own
// (exchange.go). This test pins the schema's endpoint
// and that each of the other endpoints differs from it. The same cases
// through the proxy are left for a proxy test.
func TestResponsesEndpoint(t *testing.T) {
	sc := loadShipped(t).Schema(responses)
	if sc.Method != "POST" || sc.Path != "/v1/responses" {
		t.Fatalf("endpoint %s %s", sc.Method, sc.Path)
	}
	for _, other := range []struct{ method, path string }{
		{"POST", "/v1/files"},
		{"GET", "/v1/responses/x"},
		{"GET", "/v1/models"},
		{"POST", "/v1/responses/compact"},
		{"GET", "/v1/responses"},
		{"POST", "/v1/responses/"},
		{"POST", "/v1/Responses"},
	} {
		if other.method == sc.Method && other.path == sc.Path {
			t.Errorf("%s %s matches the schema's endpoint", other.method, other.path)
		}
	}
}

// TestResponsesMatchesReference compares the one-pass check with the tree
// check for the Responses bodies, every prefix of the short ones, and bodies
// with several faults, on every shipped schema.
func TestResponsesMatchesReference(t *testing.T) {
	s := loadShipped(t)
	bodies := []string{codexRequest}
	for _, tc := range responsesDenyCases() {
		bodies = append(bodies, tc.body)
	}
	bodies = append(bodies,
		partBody(`{"image_url":"https://x","file_id":"f","type":"input_file"}`),
		partBody(`{"image_url":5,"type":"input_image","file_id":"f"}`),
		itemBody(`{"content":[{"type":"input_file"}],"role":"tool","type":"message","file_id":"x"}`),
		itemBody(`{"output":[{"type":"mystery"}],"type":"function_call_output","content":[{"type":"input_file"}]}`),
		itemBody(`{"content":[{"type":"input_file"}],"type":"reasoning"}`),
		itemBody(`{"type":"message","role":"user","content":[{"type":"input_text"},{"type":"input_image","image_url":"https://x"},7]}`),
		respBody(`,"tools":[{"type":"function"},{"type":"web_search"},5,{"type":7}]`),
		respBody(`,"tools":[{"type":"`+strings.Repeat(`ab`, 100)+`"}]`),
		partBody(`{"type":"input_image","image_url":"`+strings.Repeat(`d`, 200)+`"}`),
		`{"background":true,"input":[{"type":"item_reference"}],"model":"m"}`,
		`{"input":[{"type":"item_reference"}],"model":"m","background":true}`,
	)
	for _, id := range s.IDs() {
		sc := s.Schema(id)
		for _, b := range bodies {
			sameResult(t, sc, []byte(b))
			if len(b) < 600 {
				for i := range len(b) {
					sameResult(t, sc, []byte(b[:i]))
				}
			}
		}
	}
}

// FuzzResponses feeds arbitrary bodies to the Responses check. It must not
// panic, must agree with the tree check, and must allow only JSON objects
// that hold no denied tool or remote input the fuzzer could easily build.
func FuzzResponses(f *testing.F) {
	s := loadShipped(f)
	f.Add([]byte(codexRequest))
	f.Add(captured(f, capturedToolTurn))
	for _, tc := range responsesDenyCases() {
		f.Add([]byte(tc.body))
	}
	sc := s.Schema(responses)
	f.Fuzz(func(t *testing.T, body []byte) {
		sameResult(t, sc, body)
		r := s.Check(responses, bearer(), cred, body)
		if !r.Allowed {
			return
		}
		if !json.Valid(body) || !strings.HasPrefix(strings.TrimLeft(string(body), " \t\r\n"), "{") {
			t.Fatalf("allowed a body that is not a JSON object: %q", body)
		}
		assertToolsAllowed(t, body)
	})
}

func TestResponsesLoadRefusesBadFiles(t *testing.T) {
	b, err := os.ReadFile(filepath.Join(rulesDir, responses+SchemaFileSuffix))
	if err != nil {
		t.Fatal(err)
	}
	src := string(b)
	const name = responses + SchemaFileSuffix
	if _, err := loadOne(name, src); err != nil {
		t.Fatalf("shipped file: %v", err)
	}
	repl := func(old, new string) string {
		if !strings.Contains(src, old) {
			t.Fatalf("fixture text %q not in the shipped file", old)
		}
		return strings.Replace(src, old, new, 1)
	}
	cases := map[string]string{
		"item allowed and denied": repl(`"item_reference",`, `"item_reference", "reasoning",`),
		"part allowed and denied": repl(`"deniedContentParts": ["input_file"]`, `"deniedContentParts": ["input_file", "input_text"]`),
		"tool type under denied":  repl(`"types": ["function",`, `"types": ["web_search_x", "function",`),
		"unknown input key":       repl(`"fileKeys":`, `"extra": ["a"], "fileKeys":`),
		"unknown tools key":       repl(`"deniedPrefixes":`, `"extra": ["a"], "deniedPrefixes":`),
		"no input section": repl(`"input": {
    "itemTypes"`, `"x": {
    "itemTypes"`),
		"no responsesTools section":     repl(`"responsesTools": {`, `"x": {`),
		"input section without check":   repl(`"required": true, "check": "input" }`, `"required": true }`),
		"tools section without check":   repl(`"check": "responses-tools" }`, `"items": "object" }`),
		"Anthropic section unused":      repl(`"deniedFields":`, `"systemBlocks": ["text"], "deniedFields":`),
		"no image schemes":              repl(`"imageURLSchemes": ["data"]`, `"imageURLSchemes": []`),
		"no tool types":                 repl(`"types": ["function", "custom", "local_shell", "namespace", "tool_search"]`, `"types": []`),
		"tool type without a list":      repl(`"local_shell": ["type"],`, ``),
		"list without a tool type":      repl(`"local_shell", "namespace", "tool_search"]`, `"namespace", "tool_search"]`),
		"tool_search without execution": repl(`["type", "execution", "description", "parameters"]`, `["type", "description", "parameters"]`),
		"namespace without tools":       repl(`"description", "tools"]`, `"description"]`),
		"tool list without type":        repl(`"local_shell": ["type"]`, `"local_shell": ["name"]`),
		"tool_search without lists":     repl(`"toolMembers": {`, `"x": {`),
		"members without the tree check": repl(`"check": "metadata-tree",
      "members"`, `"members"`),
		"input check twice": repl(`"check": "instructions"`, `"check": "input"`),
	}
	for n, content := range cases {
		t.Run(n, func(t *testing.T) {
			if _, err := loadOne(name, content); err == nil {
				t.Fatal("loaded")
			}
		})
	}
}
