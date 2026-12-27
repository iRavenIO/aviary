package modelcheck

import (
	"strings"
	"testing"
)

// Security: a tool_search is allowed under the API-key schema only, only at
// the top, only with the execution client, and only with the members the
// pinned Codex sends (captured_test.go). With another execution the model
// host would search and load tools itself.
func TestToolSearchTool(t *testing.T) {
	s := loadShipped(t)
	const good = `{"type":"tool_search","execution":"client","description":"d","parameters":{"type":"object"}}`
	for _, body := range []string{
		respToolBody(good),
		respToolBody(`{"execution":"client","type":"tool_search"}`),
	} {
		if r := s.Check(responses, bearer(), cred, []byte(body)); !r.Allowed {
			t.Errorf("%s: denied %+v", body, r)
		}
		sameResult(t, s.Schema(responses), []byte(body))
	}
	cases := []struct {
		name, schema, body string
		reason             Reason
		field              string
	}{
		{"ChatGPT sign-in", chatgpt, respToolBody(good), ReasonUnknownTool, "tools[0].type"},
		{"no execution", responses, respToolBody(`{"type":"tool_search"}`), ReasonMissingField, "tools[0].execution"},
		{"server", responses, respToolBody(`{"type":"tool_search","execution":"server"}`), ReasonServerSideTool, "tools[0].execution"},
		{"server before type", responses, respToolBody(`{"execution":"server","type":"tool_search"}`), ReasonServerSideTool, "tools[0].execution"},
		{"another value", responses, respToolBody(`{"type":"tool_search","execution":"auto"}`), ReasonServerSideTool, "tools[0].execution"},
		{"another case", responses, respToolBody(`{"type":"tool_search","execution":"Client"}`), ReasonServerSideTool, "tools[0].execution"},
		{"longer value", responses, respToolBody(`{"type":"tool_search","execution":"client "}`), ReasonServerSideTool, "tools[0].execution"},
		{"empty", responses, respToolBody(`{"type":"tool_search","execution":""}`), ReasonServerSideTool, "tools[0].execution"},
		{"null", responses, respToolBody(`{"type":"tool_search","execution":null}`), ReasonWrongType, "tools[0].execution"},
		{"list", responses, respToolBody(`{"type":"tool_search","execution":["client"]}`), ReasonWrongType, "tools[0].execution"},
		{"execution twice", responses, respToolBody(`{"type":"tool_search","execution":"client","execution":"server"}`), ReasonDuplicateKey, "execution"},
		{"execution twice, escaped", responses, respToolBody(`{"type":"tool_search","execution":"client","\u0065xecution":"server"}`), ReasonDuplicateKey, "execution"},
		{"unknown member", responses, respToolBody(`{"type":"tool_search","execution":"client","server_url":"https://x"}`), ReasonUnknownField, "tools[0].server_url"},
		{"unknown member first", responses, respToolBody(`{"tools":[],"type":"tool_search","execution":"client"}`), ReasonUnknownField, "tools[0].tools"},
		{"longer type", responses, respToolBody(`{"type":"tool_search_preview","execution":"client"}`), ReasonUnknownTool, "tools[0].type"},
		{"in a namespace", responses, respToolBody(namespace(`[` + good + `]`)), ReasonUnknownTool, "tools[0].tools[0].type"},
		{"in additional_tools", responses, itemBody(extraTools(`[` + good + `]`)), ReasonUnknownTool, "input[0].tools[0].type"},
		{"in a namespace of additional_tools", responses, itemBody(extraTools(`[` + namespace(`[`+good+`]`) + `]`)), ReasonUnknownTool, "input[0].tools[0].tools[0].type"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) { denied(t, s, tc.schema, tc.body, tc.reason, tc.field) })
	}
	// The top is the top again after an item with tools.
	body := `{"model":"m","input":[` + extraTools(`[]`) + `],"tools":[` + good + `]}`
	if r := s.Check(responses, bearer(), cred, []byte(body)); !r.Allowed {
		t.Errorf("tool_search after an item with tools: %+v", r)
	}
}

func denied(t *testing.T, s *Set, schema, body string, reason Reason, field string) {
	t.Helper()
	r := s.Check(schema, bearer(), cred, []byte(body))
	if r.Allowed || r.Reason != reason || r.Field != field {
		t.Fatalf("got %+v, want deny %q field %q", r, reason, field)
	}
	sameResult(t, s.Schema(schema), []byte(body))
}

// Security: the two items of a tool search turn. The tools the output carries
// go through the check of the top-level tools.
func TestToolSearchItems(t *testing.T) {
	s := loadShipped(t)
	call := func(rest string) string {
		return itemBody(`{"type":"tool_search_call","call_id":"c","status":"completed"` + rest + `}`)
	}
	output := func(rest string) string {
		return itemBody(`{"type":"tool_search_output","call_id":"c","status":"completed"` + rest + `}`)
	}
	found := func(tools string) string { return output(`,"execution":"client","tools":` + tools) }
	for _, body := range []string{
		call(`,"execution":"client","arguments":{"query":"agent","limit":8}`),
		itemBody(`{"execution":"client","type":"tool_search_call"}`),
		found(`[]`),
		found(`[{"type":"function","name":"a","defer_loading":true}]`),
		found(`[` + namespace(`[{"type":"function","name":"a"}]`) + `]`),
		itemBody(`{"tools":[],"execution":"client","type":"tool_search_output"}`),
	} {
		if r := s.Check(responses, bearer(), cred, []byte(body)); !r.Allowed {
			t.Errorf("%s: denied %+v", body, r)
		}
		sameResult(t, s.Schema(responses), []byte(body))
	}
	cases := []struct {
		name, schema, body string
		reason             Reason
		field              string
	}{
		{"call with a ChatGPT sign-in", chatgpt, call(`,"execution":"client"`), ReasonUnknownBlock, "input[0].type"},
		{"output with a ChatGPT sign-in", chatgpt, found(`[]`), ReasonUnknownBlock, "input[0].type"},
		{"call without execution", responses, call(``), ReasonMissingField, "input[0].execution"},
		{"output without execution", responses, output(`,"tools":[]`), ReasonMissingField, "input[0].execution"},
		{"call on the server", responses, call(`,"execution":"server"`), ReasonServerSideBlock, "input[0].execution"},
		{"output of the server", responses, output(`,"execution":"server","tools":[]`), ReasonServerSideBlock, "input[0].execution"},
		{"execution null", responses, call(`,"execution":null`), ReasonWrongType, "input[0].execution"},
		{"execution object", responses, call(`,"execution":{"type":"client"}`), ReasonWrongType, "input[0].execution"},
		{"execution twice", responses, output(`,"execution":"client","tools":[],"execution":"server"`), ReasonDuplicateKey, "execution"},
		{"unknown member of the call", responses, call(`,"execution":"client","model":"o3-pro"`), ReasonUnknownField, "input[0].model"},
		{"unknown member of the output", responses, output(`,"execution":"client","tools":[],"server_url":"https://x"`), ReasonUnknownField, "input[0].server_url"},
		{"content", responses, output(`,"execution":"client","tools":[],"content":[{"type":"input_file","file_id":"f"}]`), ReasonUnknownField, "input[0].content"},
		{"tools on the call", responses, call(`,"execution":"client","tools":[]`), ReasonUnknownField, "input[0].tools"},
		{"file reference", responses, found(`[],"file_id":"f"`), ReasonFileReference, "input[0].file_id"},
		{"file reference in the arguments", responses, call(`,"execution":"client","arguments":{"file_id":"f"}`), ReasonUnknownField, "input[0].arguments.file_id"},
		{"tools in the arguments", responses, call(`,"execution":"client","arguments":{"tools":"x"}`), ReasonUnknownField, "input[0].arguments.tools"},
		{"nested arguments", responses, call(`,"execution":"client","arguments":{"a":{"b":1}}`), ReasonWrongType, "input[0].arguments.a"},
		{"no tools", responses, output(`,"execution":"client"`), ReasonMissingField, "input[0].tools"},
		{"tools null", responses, found(`null`), ReasonWrongType, "input[0].tools"},
		{"tools twice", responses, found(`[],"tools":[{"type":"mcp"}]`), ReasonDuplicateKey, "tools"},
		{"tools before type", responses, itemBody(`{"tools":[{"type":"mcp"}],"execution":"client","type":"tool_search_output"}`), ReasonServerSideTool, "input[0].tools[0].type"},
		{"a tool_search found", responses, found(`[{"type":"tool_search","execution":"client"}]`), ReasonUnknownTool, "input[0].tools[0].type"},
		{"an item found", responses, found(`[` + extraTools(`[]`) + `]`), ReasonUnknownTool, "input[0].tools[0].type"},
		{"a namespace in a namespace", responses, found(`[` + namespace(`[`+namespace(`[]`)+`]`) + `]`), ReasonUnknownTool, "input[0].tools[0].tools[0].type"},
		{"item reference", responses, itemBody(`{"type":"item_reference","id":"tso_1"}`), ReasonServerSideBlock, "input[0].type"},
	}
	for _, typ := range []string{"web_search", "web_search_preview", "mcp", "file_search", "code_interpreter", "image_generation", "computer_use_preview"} {
		tool := `{"type":"function","name":"a"},{"type":"` + typ + `"}`
		cases = append(cases, struct {
			name, schema, body string
			reason             Reason
			field              string
		}{typ, responses, found(`[` + tool + `]`), ReasonServerSideTool, "input[0].tools[1].type"},
			struct {
				name, schema, body string
				reason             Reason
				field              string
			}{typ + " in a namespace", responses, found(`[` + namespace(`[`+tool+`]`) + `]`), ReasonServerSideTool, "input[0].tools[0].tools[1].type"})
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) { denied(t, s, tc.schema, tc.body, tc.reason, tc.field) })
	}
	list := `[` + strings.TrimSuffix(strings.Repeat(`{"type":"local_shell"},`, MaxArrayItems+1), ",") + `]`
	if r := s.Check(responses, bearer(), cred, []byte(found(list))); r.Allowed {
		t.Error("an output with too many tools: allowed")
	}
}
