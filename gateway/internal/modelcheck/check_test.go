package modelcheck

import (
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
)

// rulesDir is the shipped rules folder; the tests check the real files.
const rulesDir = "../../../apps/Aviary/Resources/rules"

// marker stands for a real secret. It must never appear in any output.
const marker = "sk-ant-MARKER-7f3c9e1d0b2a"

const placeholder = "avx_ph_anthropic_0123456789abcdef"

var cred = Credentials{PlaceholderPrefix: "avx_ph_", HeaderNames: []string{"x-api-key", "authorization"}}

func loadShipped(t testing.TB) *Set {
	t.Helper()
	s, err := LoadDir(rulesDir)
	if err != nil {
		t.Fatalf("load shipped schemas: %v", err)
	}
	return s
}

func okHeader() map[string][]string {
	return map[string][]string{"X-Api-Key": {placeholder}, "Content-Type": {"application/json"}}
}

const validMessages = `{
 "model": "claude-x",
 "max_tokens": 1024,
 "stream": true,
 "system": [{"type": "text", "text": "You are helpful", "cache_control": {"type": "ephemeral"}}],
 "metadata": {"user_id": "u"},
 "stop_sequences": ["END"],
 "thinking": {"type": "enabled", "budget_tokens": 2000},
 "tool_choice": {"type": "auto"},
 "tools": [
  {"name": "Read", "description": "d", "input_schema": {"type": "object"}},
  {"type": "custom", "name": "Write", "input_schema": {"type": "object"}},
  {"type": "bash_20250124", "name": "bash"},
  {"type": "text_editor_20250728", "name": "str_replace_based_edit_tool"},
  {"type": "memory_20250818", "name": "memory"}
 ],
 "messages": [
  {"role": "user", "content": "hello"},
  {"role": "user", "content": [
    {"type": "text", "text": "look"},
    {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": "AAAA"}},
    {"type": "document", "source": {"type": "text", "media_type": "text/plain", "data": "x"}},
    {"type": "document", "source": {"type": "content", "content": [{"type": "text", "text": "y"}]}},
    {"type": "search_result", "source": "s", "title": "t", "content": [{"type": "text", "text": "z"}]}
  ]},
  {"role": "assistant", "content": [
    {"type": "thinking", "thinking": "hm", "signature": "sig"},
    {"type": "redacted_thinking", "data": "abc"},
    {"type": "tool_use", "id": "t1", "name": "Read", "input": {"file_id": "inside tool input is data", "x": [1, 2.5e3, -0]}}
  ]},
  {"role": "user", "content": [
    {"type": "tool_result", "tool_use_id": "t1", "content": [{"type": "text", "text": "ok"}, {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": "AA"}}]},
    {"type": "tool_result", "tool_use_id": "t2", "content": "plain", "is_error": true},
    {"type": "tool_result", "tool_use_id": "t3", "content": [{"type": "tool_reference", "tool_name": "mcp__aviary-browser__list_pages"}]}
  ]}
 ]
}`

const validCount = `{"model": "claude-x", "messages": [{"role": "user", "content": "hi"}], "system": "s", "tools": []}`

func TestShippedFiles(t *testing.T) {
	s := loadShipped(t)
	got := strings.Join(s.IDs(), ",")
	if got != "anthropic-count-tokens,anthropic-messages,openai-chatgpt,openai-responses" {
		t.Fatalf("ids = %s", got)
	}
	checked := map[string]string{
		"anthropic-count-tokens": "2026-12-05",
		"anthropic-messages":     "2026-12-05",
		"openai-responses":       "2026-12-24",
		"openai-chatgpt":         "2026-12-11",
	}
	for _, id := range s.IDs() {
		sc := s.Schema(id)
		if sc.CheckedOn != checked[id] || sc.Method != "POST" {
			t.Errorf("%s: checkedOn %s method %s", id, sc.CheckedOn, sc.Method)
		}
	}
	if p := s.Schema("anthropic-messages").Path; p != "/v1/messages" {
		t.Errorf("messages path %s", p)
	}
	if p := s.Schema("anthropic-count-tokens").Path; p != "/v1/messages/count_tokens" {
		t.Errorf("count path %s", p)
	}
	// The ChatGPT sign-in of Codex calls the Responses API under
	// chatgpt.com/backend-api/codex: one endpoint, nothing else on the host.
	if p := s.Schema("openai-chatgpt").Path; p != "/backend-api/codex/responses" {
		t.Errorf("chatgpt path %s", p)
	}
}

// chatgptOnlyFields are the top-level fields of Codex's request in ChatGPT
// mode that the api.openai.com schema does not list.
var chatgptOnlyFields = []string{
	"access_programs", "request_country", "prompt_cache_options",
}

// TestChatGPTSchemaFollowsResponses: the openai-chatgpt schema is the
// openai-responses schema with its own id, date and path, the fields of
// chatgptOnlyFields, the content part reasoning_text, a configuration_update
// without a member list, and without tool_search and its two items, and without the member lists of
// stream_options, client_metadata, the reasoning of a configuration_update and the tools. So a body the one refuses the
// other refuses too unless it holds one of those.
func TestChatGPTSchemaFollowsResponses(t *testing.T) {
	read := func(name string) map[string]any {
		data, err := os.ReadFile(filepath.Join(rulesDir, name))
		if err != nil {
			t.Fatal(err)
		}
		var m map[string]any
		if err := json.Unmarshal(data, &m); err != nil {
			t.Fatal(err)
		}
		for _, k := range []string{"id", "checkedOn", "path"} {
			delete(m, k)
		}
		return m
	}
	chatgpt, api := read("openai-chatgpt.request.json"), read("openai-responses.request.json")
	in := chatgpt["input"].(map[string]any)
	var parts []any
	for _, v := range in["contentParts"].([]any) {
		if v != "reasoning_text" {
			parts = append(parts, v)
		}
	}
	if len(parts) != len(in["contentParts"].([]any))-1 {
		t.Fatal("openai-chatgpt.request.json does not list the content part reasoning_text")
	}
	in["contentParts"] = parts
	fields := chatgpt["fields"].(map[string]any)
	for _, f := range chatgptOnlyFields {
		if _, ok := fields[f]; !ok {
			t.Fatalf("openai-chatgpt.request.json does not list the field %s", f)
		}
		delete(fields, f)
	}
	members := api["input"].(map[string]any)["itemMembers"].(map[string]any)
	if want := []any{"type", "reasoning"}; !reflect.DeepEqual(members["configuration_update"], want) {
		t.Fatalf("openai-responses.request.json: configuration_update may hold %v, want %v", members["configuration_update"], want)
	}
	delete(members, "configuration_update")
	// The tool search of gpt-5.5 is allowed with an API key only.
	drop := func(section map[string]any, key string, names ...any) {
		var out []any
		for _, v := range section[key].([]any) {
			if !slices.Contains(names, v) {
				out = append(out, v)
			}
		}
		if len(out) != len(section[key].([]any))-len(names) {
			t.Fatalf("openai-responses.request.json: %s does not list %v", key, names)
		}
		section[key] = out
	}
	apiIn, apiTools := api["input"].(map[string]any), api["responsesTools"].(map[string]any)
	drop(apiIn, "itemTypes", "tool_search_call", "tool_search_output")
	drop(apiIn, "flatItemTypes", "tool_search_call", "tool_search_output")
	drop(apiTools, "types", "tool_search")
	delete(members, "tool_search_call")
	delete(members, "tool_search_output")
	// The member lists taken from the captures are for the API key only.
	delete(apiTools, "toolMembers")
	delete(apiIn, "reasoningMembers")
	apiFields := api["fields"].(map[string]any)
	delete(apiFields["stream_options"].(map[string]any), "members")
	delete(apiFields["client_metadata"].(map[string]any), "deniedMembers")
	if !reflect.DeepEqual(api, chatgpt) {
		t.Fatal("openai-chatgpt.request.json differs from openai-responses.request.json beyond id, checkedOn, path, the ChatGPT-only fields, reasoning_text, the member lists and tool_search")
	}
}

func TestAllowValid(t *testing.T) {
	s := loadShipped(t)
	if r := s.Check("anthropic-messages", okHeader(), cred, []byte(validMessages)); !r.Allowed {
		t.Fatalf("valid messages body denied: %+v", r)
	}
	h := map[string][]string{"authorization": {"Bearer " + placeholder}}
	if r := s.Check("anthropic-count-tokens", h, cred, []byte(validCount)); !r.Allowed {
		t.Fatalf("valid count body denied: %+v", r)
	}
	if r := s.Check("anthropic-messages", nil, cred, []byte(`{"model":"m","max_tokens":1,"messages":[]}`)); !r.Allowed {
		t.Fatalf("minimal body denied: %+v", r)
	}
	// The fields Claude Code 2.1 sends beside the first set.
	sent := msgBody(`,"context_management":{"edits":[{"type":"clear_tool_uses_20250919"}]},"temperature":1,"top_k":5,"top_p":0.9`)
	if r := s.Check("anthropic-messages", nil, cred, []byte(sent)); !r.Allowed {
		t.Fatalf("body with context_management denied: %+v", r)
	}
	count := `{"model":"m","messages":[],"context_management":{"edits":[]}}`
	if r := s.Check("anthropic-count-tokens", h, cred, []byte(count)); !r.Allowed {
		t.Fatalf("count body with context_management denied: %+v", r)
	}
	if r := s.Check("anthropic-messages", nil, cred, []byte(msgBody(`,"temperature":"hot"`))); r.Allowed {
		t.Fatalf("a temperature that is not a number was allowed")
	}
}

type denyCase struct {
	name   string
	schema string
	body   string
	reason Reason
	field  string
}

func msgBody(extra string) string {
	return `{"model":"m","max_tokens":1,"messages":[{"role":"user","content":"hi"}]` + extra + `}`
}

func blockBody(block string) string {
	return `{"model":"m","max_tokens":1,"messages":[{"role":"user","content":[` + block + `]}]}`
}

func toolBody(tool string) string { return msgBody(`,"tools":[` + tool + `]`) }

func denyCases() []denyCase {
	const m = "anthropic-messages"
	const c = "anthropic-count-tokens"
	cases := []denyCase{
		// Fields.
		{"container", m, msgBody(`,"container":"c1"`), ReasonServerSideField, "container"},
		{"container count", c, `{"model":"m","messages":[],"container":{"id":"c"}}`, ReasonServerSideField, "container"},
		{"unknown field", m, msgBody(`,"made_up_field":[]`), ReasonUnknownField, "made_up_field"},
		{"mcp servers", m, msgBody(`,"mcp_servers":[]`), ReasonServerSideField, "mcp_servers"},
		{"mcp servers count", c, `{"model":"m","messages":[],"mcp_servers":[]}`, ReasonServerSideField, "mcp_servers"},
		{"unknown field count", c, `{"model":"m","messages":[],"max_tokens":5}`, ReasonUnknownField, "max_tokens"},
		{"case differs", m, msgBody(`,"Tools":[{"type":"web_search_20250305"}]`), ReasonUnknownField, "Tools"},
		{"missing max_tokens", m, `{"model":"m","messages":[]}`, ReasonMissingField, "max_tokens"},
		{"missing model", c, `{"messages":[]}`, ReasonMissingField, "model"},
		{"max_tokens string", m, `{"model":"m","max_tokens":"1","messages":[]}`, ReasonWrongType, "max_tokens"},
		{"stream string", m, msgBody(`,"stream":"true"`), ReasonWrongType, "stream"},
		{"stop item", m, msgBody(`,"stop_sequences":["a",1]`), ReasonWrongType, "stop_sequences[1]"},
		{"body array", m, `[]`, ReasonWrongType, "body"},
		// Content blocks.
		{"server_tool_use", m, blockBody(`{"type":"server_tool_use","id":"x","name":"web_search","input":{}}`), ReasonServerSideBlock, "messages[0].content[0].type"},
		{"unknown block", m, blockBody(`{"type":"text"},{"type":"mystery"}`), ReasonUnknownBlock, "messages[0].content[1].type"},
		{"block no type", m, blockBody(`{"text":"x"}`), ReasonWrongType, "messages[0].content[0].type"},
		{"block type case", m, blockBody(`{"type":"Text","text":"x"}`), ReasonUnknownBlock, "messages[0].content[0].type"},
		{"block string", m, blockBody(`"text"`), ReasonWrongType, "messages[0].content[0]"},
		{"tool_reference at the top", m, blockBody(`{"type":"tool_reference","tool_name":"x"},{"type":"mystery_reference"}`), ReasonUnknownBlock, "messages[0].content[1].type"},
		{"nested in tool_result", m, blockBody(`{"type":"tool_result","tool_use_id":"t","content":[{"type":"text","text":"a"},{"type":"web_fetch_tool_result","content":{}}]}`), ReasonServerSideBlock, "messages[0].content[0].content[1].type"},
		{"deep nested", m, blockBody(`{"type":"tool_result","tool_use_id":"t","content":[{"type":"tool_result","content":[{"type":"search_result","content":[{"type":"container_upload","file_id":"f"}]}]}]}`), ReasonServerSideBlock, "messages[0].content[0].content[0].content[0].content[0].type"},
		{"nested in document content", m, blockBody(`{"type":"document","source":{"type":"content","content":[{"type":"code_execution_tool_result"}]}}`), ReasonServerSideBlock, "messages[0].content[0].source.content[0].type"},
		// File references.
		{"image file", m, blockBody(`{"type":"image","source":{"type":"file","file_id":"file_1"}}`), ReasonFileReference, "messages[0].content[0].source.type"},
		{"image url", m, blockBody(`{"type":"image","source":{"type":"url","url":"https://x"}}`), ReasonFileReference, "messages[0].content[0].source.type"},
		{"document file", m, blockBody(`{"type":"document","source":{"type":"file","file_id":"f"}}`), ReasonFileReference, "messages[0].content[0].source.type"},
		{"document url", m, blockBody(`{"type":"document","source":{"type":"url","url":"https://x"}}`), ReasonFileReference, "messages[0].content[0].source.type"},
		{"file_id in block", m, blockBody(`{"type":"text","text":"a","file_id":"f"}`), ReasonFileReference, "messages[0].content[0].file_id"},
		{"file_id in base64 source", m, blockBody(`{"type":"image","source":{"type":"base64","data":"A","file_id":"f"}}`), ReasonFileReference, "messages[0].content[0].source.file_id"},
		{"file in tool_result", m, blockBody(`{"type":"tool_result","content":[{"type":"image","source":{"type":"file","file_id":"f"}}]}`), ReasonFileReference, "messages[0].content[0].content[0].source.type"},
		// System.
		{"system image", m, msgBody(`,"system":[{"type":"image","source":{"type":"base64","data":"A"}}]`), ReasonUnknownBlock, "system[0].type"},
		{"system server block", m, msgBody(`,"system":[{"type":"server_tool_use"}]`), ReasonServerSideBlock, "system[0].type"},
		{"system number", m, msgBody(`,"system":5`), ReasonWrongType, "system"},
		{"system file_id", c, `{"model":"m","messages":[],"system":[{"type":"text","text":"a","file_id":"f"}]}`, ReasonFileReference, "system[0].file_id"},
		// Tools.
		{"code_execution", m, toolBody(`{"type":"code_execution_20250825","name":"code_execution"}`), ReasonServerSideTool, "tools[0].type"},
		{"web_search", m, toolBody(`{"name":"a"},{"type":"web_search_20250305","name":"web_search"}`), ReasonServerSideTool, "tools[1].type"},
		{"web_fetch", m, toolBody(`{"type":"web_fetch_20250910","name":"web_fetch"}`), ReasonServerSideTool, "tools[0].type"},
		{"tool_search", c, `{"model":"m","messages":[],"tools":[{"type":"tool_search_tool_regex_20251119","name":"t"}]}`, ReasonServerSideTool, "tools[0].type"},
		{"unknown typed tool", m, toolBody(`{"type":"computer_20250124","name":"computer"}`), ReasonUnknownTool, "tools[0].type"},
		{"allowed prefix no date", m, toolBody(`{"type":"bash_","name":"bash"}`), ReasonUnknownTool, "tools[0].type"},
		{"allowed prefix bad date", m, toolBody(`{"type":"bash_2025012x","name":"bash"}`), ReasonUnknownTool, "tools[0].type"},
		{"allowed prefix suffix", m, toolBody(`{"type":"bash_20250124_web_search","name":"bash"}`), ReasonUnknownTool, "tools[0].type"},
		{"tool type case", m, toolBody(`{"type":"Custom","name":"x"}`), ReasonUnknownTool, "tools[0].type"},
		{"tool type null", m, toolBody(`{"type":null,"name":"x"}`), ReasonWrongType, "tools[0].type"},
		{"tool not object", m, toolBody(`"web_search"`), ReasonWrongType, "tools[0]"},
		// Bypasses through JSON.
		{"duplicate key", m, msgBody(`,"tools":[],"tools":[{"type":"web_search_20250305"}]`), ReasonDuplicateKey, "tools"},
		{"duplicate by escape", m, msgBody(`,"tools":[],"tools":[{"type":"web_search_20250305"}]`), ReasonDuplicateKey, "tools"},
		{"escaped key is checked", m, msgBody(`,"tools":[{"type":"web_search_20250305"}]`), ReasonServerSideTool, "tools[0].type"},
		{"escaped container", m, msgBody(`,"container":"x"`), ReasonServerSideField, "container"},
		{"duplicate in block", m, blockBody(`{"type":"text","type":"server_tool_use"}`), ReasonDuplicateKey, "type"},
		{"escaped block type", m, blockBody(`{"type":"server_tool_use"}`), ReasonServerSideBlock, "messages[0].content[0].type"},
		{"trailing data", m, msgBody(``) + `{"container":"x"}`, ReasonMalformed, ""},
		{"trailing garbage", m, msgBody(``) + ` x`, ReasonMalformed, ""},
		{"two values", m, msgBody(``) + "\n" + msgBody(``), ReasonMalformed, ""},
		{"lone high surrogate", m, msgBody(`,"metadata":{"a":"\ud800"}`), ReasonMalformed, ""},
		{"lone low surrogate key", m, msgBody(`,"\udc00tools":1`), ReasonMalformed, ""},
		{"NUL in key", m, msgBody(`,"tools\u0000":[]`), ReasonMalformed, ""},
		{"raw control char", m, msgBody(`,"metadata":{"a":"x` + "\x01" + `"}`), ReasonMalformed, ""},
		{"bad escape", m, msgBody(`,"metadata":{"a":"\x"}`), ReasonMalformed, ""},
		{"leading zero", m, `{"model":"m","max_tokens":01,"messages":[]}`, ReasonMalformed, ""},
		{"NaN", m, `{"model":"m","max_tokens":NaN,"messages":[]}`, ReasonMalformed, ""},
		{"trailing comma", m, `{"model":"m","max_tokens":1,"messages":[],}`, ReasonMalformed, ""},
		{"single quotes", m, `{'model':"m"}`, ReasonMalformed, ""},
		{"comment", m, `{"model":"m" /* c */,"max_tokens":1,"messages":[]}`, ReasonMalformed, ""},
		{"BOM", m, "\xef\xbb\xbf" + msgBody(``), ReasonMalformed, ""},
		{"empty", m, ``, ReasonMalformed, ""},
		{"truncated", m, `{"model":"m","max_tokens":1,"messages":[`, ReasonMalformed, ""},
		{"invalid UTF-8", m, msgBody(`,"metadata":{"a":"` + "\xff\xfe" + `"}`), ReasonMalformed, ""},
		{"overlong UTF-8", m, msgBody(`,"metadata":{"a":"` + "\xc0\xaf" + `"}`), ReasonMalformed, ""},
		{"huge depth", m, msgBody(`,"metadata":` + strings.Repeat("[", 100000) + strings.Repeat("]", 100000)), ReasonMalformed, ""},
		{"depth just over", m, msgBody(`,"metadata":` + strings.Repeat(`{"a":`, MaxDepth) + "1" + strings.Repeat("}", MaxDepth)), ReasonMalformed, ""},
	}
	return cases
}

func TestDeny(t *testing.T) {
	s := loadShipped(t)
	for _, tc := range denyCases() {
		t.Run(tc.name, func(t *testing.T) {
			r := s.Check(tc.schema, okHeader(), cred, []byte(tc.body))
			if r.Allowed || r.Reason != tc.reason || r.Field != tc.field {
				t.Fatalf("got %+v, want deny %q field %q", r, tc.reason, tc.field)
			}
			msg := r.Message()
			if !strings.HasPrefix(msg, "Aviary ") || !strings.Contains(msg, string(tc.reason)) {
				t.Fatalf("message %q", msg)
			}
			if tc.field != "" && !strings.Contains(msg, tc.field) {
				t.Fatalf("message %q does not name %q", msg, tc.field)
			}
		})
	}
}

// TestDepthAtLimitAllowed shows the depth limit is the only thing that
// refuses "depth just over".
func TestDepthAtLimitAllowed(t *testing.T) {
	s := loadShipped(t)
	d := MaxDepth - 1 // the body object is one level
	body := msgBody(`,"metadata":` + strings.Repeat(`{"a":`, d) + "1" + strings.Repeat("}", d))
	if r := s.Check("anthropic-messages", okHeader(), cred, []byte(body)); !r.Allowed {
		t.Fatalf("depth %d denied: %+v", d, r)
	}
}

// TestStdlibReadsDuplicateKeys records why duplicate keys are refused:
// encoding/json keeps the last one and matches keys without regard to case,
// so a checker built on it would see a different body than a later parser.
func TestStdlibReadsDuplicateKeys(t *testing.T) {
	var v struct {
		Tools []map[string]any `json:"tools"`
	}
	if err := json.Unmarshal([]byte(`{"tools":[],"Tools":[{"type":"web_search_20250305"}]}`), &v); err != nil {
		t.Fatal(err)
	}
	if len(v.Tools) != 1 {
		t.Fatalf("encoding/json behaviour changed: %v", v.Tools)
	}
}

func TestBodyLimits(t *testing.T) {
	s := loadShipped(t)
	sc := s.Schema("anthropic-messages")
	big := make([]byte, MaxBodyBytes+1)
	if r := sc.CheckBody(big); r.Reason != ReasonTooLarge {
		t.Fatalf("oversized body: %+v", r)
	}
	items := strings.TrimSuffix(strings.Repeat("0,", MaxArrayItems+1), ",")
	if r := sc.CheckBody([]byte(msgBody(`,"metadata":[` + items + `]`))); r.Reason != ReasonMalformed {
		t.Fatalf("long array: %+v", r)
	}
	var b strings.Builder
	b.WriteString(`{`)
	for i := 0; i <= MaxObjectMembers; i++ {
		if i > 0 {
			b.WriteString(",")
		}
		b.WriteString(`"k` + strconv.Itoa(i) + `":0`)
	}
	b.WriteString(`}`)
	if r := sc.CheckBody([]byte(msgBody(`,"metadata":` + b.String()))); r.Reason != ReasonMalformed {
		t.Fatalf("wide object: %+v", r)
	}
}

func TestUnknownSchema(t *testing.T) {
	s := loadShipped(t)
	for _, id := range []string{"", "anthropic", "Anthropic-Messages", "anthropic-messages "} {
		if r := s.Check(id, okHeader(), cred, []byte(validCount)); r.Allowed || r.Reason != ReasonUnknownSchema {
			t.Fatalf("%q: %+v", id, r)
		}
	}
	var nilSet *Set
	if r := nilSet.Check("anthropic-messages", nil, cred, []byte(validCount)); r.Allowed {
		t.Fatal("nil set allowed")
	}
}

func TestFieldNameIsSafe(t *testing.T) {
	s := loadShipped(t)
	long := strings.Repeat("x", 500)
	r := s.Check("anthropic-messages", okHeader(), cred, []byte(msgBody(`,"`+long+`":1`)))
	if r.Reason != ReasonUnknownField || len(r.Field) > MaxFieldNameBytes+2 {
		t.Fatalf("long name: %+v", r)
	}
	r = s.Check("anthropic-messages", okHeader(), cred, []byte(msgBody(`,"a\nb\"cé":1`)))
	if r.Field != `"a\nb\"c\u00e9"` {
		t.Fatalf("quoted name: %q", r.Field)
	}
	if strings.ContainsAny(r.Message(), "\n\r") {
		t.Fatalf("message holds a line break: %q", r.Message())
	}
}

func TestConcurrentCheck(t *testing.T) {
	s := loadShipped(t)
	cases := denyCases()
	var wg sync.WaitGroup
	for g := 0; g < 8; g++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := 0; i < 20; i++ {
				if r := s.Check("anthropic-messages", okHeader(), cred, []byte(validMessages)); !r.Allowed {
					t.Errorf("valid denied: %+v", r)
					return
				}
				tc := cases[(g+i)%len(cases)]
				if r := s.Check(tc.schema, okHeader(), cred, []byte(tc.body)); r.Allowed {
					t.Errorf("%s allowed", tc.name)
					return
				}
			}
		}()
	}
	wg.Wait()
}
