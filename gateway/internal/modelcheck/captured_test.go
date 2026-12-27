package modelcheck

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// Bodies captured from the pinned Codex 0.174.0 with an
// API key, in a VM, against a stand-in model with a fake key. Structure,
// types and members are as sent; long texts are shortened and ids replaced.
const (
	// The first request with the program's default model. Every model of its
	// catalog but one sends this shape.
	capturedDefault = "codex-0.174.0-default.json"
	// The request after a tool call of the same task.
	capturedToolTurn = "codex-0.174.0-tool-turn.json"
	// The first request with gpt-5.5: top-level tools, with a web_search.
	capturedGPT55 = "codex-0.174.0-gpt-5.5.json"
	// The request after a tool call with a model outside the catalog and
	// web_search="disabled": tools and a namespace at the top.
	capturedOther = "codex-0.174.0-other-model.json"
	// The request after a tool search with gpt-5.5 and web_search="disabled":
	// the call, and its output with the namespace of tools it found.
	capturedSearch = "codex-0.174.0-tool-search.json"
)

// capturedMCP are requests with the tools of an MCP server configured as
// Aviary configures aviary-browser, all but the last after a call of one of
// them. Three have a
// server that lists title, annotations, outputSchema, icons and _meta for each
// tool; Codex forwards none of these. The "browser" one has the real
// chrome-devtools-mcp of the image.
var capturedMCP = []string{
	"codex-0.174.0-mcp-default.json", "codex-0.174.0-mcp-search.json",
	"codex-0.174.0-mcp-browser.json", "codex-0.174.0-mcp-other-model.json",
}

func captured(t testing.TB, name string) []byte {
	t.Helper()
	body, err := os.ReadFile(filepath.Join("testdata", name))
	if err != nil {
		t.Fatal(err)
	}
	return body
}

// The API-key schema allows what the pinned Codex sends.
func TestCapturedCodexAllowed(t *testing.T) {
	s := loadShipped(t)
	for _, name := range []string{capturedDefault, capturedToolTurn, capturedOther} {
		body := captured(t, name)
		for _, sc := range bothOpenAI {
			if r := s.Check(sc, bearer(), cred, body); !r.Allowed {
				t.Errorf("%s, %s: denied %+v", sc, name, r)
			}
			sameResult(t, s.Schema(sc), body)
		}
	}
	for _, name := range append([]string{capturedSearch}, capturedMCP...) {
		body := captured(t, name)
		if r := s.Check(responses, bearer(), cred, body); !r.Allowed {
			t.Errorf("%s: denied %+v", name, r)
		}
		sameResult(t, s.Schema(responses), body)
	}
	body := captured(t, capturedSearch)
	if r := s.Check(chatgpt, bearer(), cred, body); r.Allowed {
		t.Errorf("%s: %s allowed", chatgpt, capturedSearch)
	}
	sameResult(t, s.Schema(chatgpt), body)
}

// Security: the web_search tool the pinned Codex sends with gpt-5.5 stays
// refused, and so does any forbidden change of the captured request.
func TestCapturedCodexDenied(t *testing.T) {
	s := loadShipped(t)
	first := string(captured(t, capturedDefault))
	change := func(old, new string) string {
		if !strings.Contains(first, old) {
			t.Fatalf("the captured request has no %s", old)
		}
		return strings.Replace(first, old, new, 1)
	}
	cases := []struct {
		name, body string
		reason     Reason
		field      string
	}{
		{"gpt-5.5 with web_search", string(captured(t, capturedGPT55)), ReasonServerSideTool, "tools[9].type"},
		{"server tool in the namespace", change(`"type": "custom"`, `"type": "mcp"`), ReasonServerSideTool, "input[0].tools[0].tools[0].type"},
		{"server tool beside the namespace", change(`"type": "namespace"`, `"type": "web_search"`), ReasonServerSideTool, "input[0].tools[0].type"},
		{"tools in stream_options", respBody(`,"stream_options":{"tools":[]}`), ReasonUnknownField, "stream_options.tools"},
		{"file reference in stream_options", respBody(`,"stream_options":{"a":{"file_id":"f"}}`), ReasonUnknownField, "stream_options.a"},
		{"unknown member", change(`"role": "developer",
   "tools"`, `"role": "developer", "server_url": "https://x",
   "tools"`), ReasonUnknownField, "input[0].server_url"},
		{"file reference", change(`"role": "developer",
   "tools"`, `"role": "developer", "file_id": "f",
   "tools"`), ReasonFileReference, "input[0].file_id"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			r := s.Check(responses, bearer(), cred, []byte(tc.body))
			if r.Allowed || r.Reason != tc.reason || r.Field != tc.field {
				t.Fatalf("got %+v, want deny %q field %q", r, tc.reason, tc.field)
			}
			sameResult(t, s.Schema(responses), []byte(tc.body))
		})
	}
}

// Security: under the API-key schema configuration_update holds a type and a
// flat reasoning object and nothing else, so it names no second model.
func TestConfigurationUpdateAPIKey(t *testing.T) {
	s := loadShipped(t)
	cu := func(members string) string { return itemBody(`{"type":"configuration_update"` + members + `}`) }
	for _, body := range []string{
		cu(`,"reasoning":{"effort":"low"}`), cu(`,"reasoning":null`),
		itemBody(`{"reasoning":{"effort":"low"},"type":"configuration_update"}`),
	} {
		if r := s.Check(responses, bearer(), cred, []byte(body)); !r.Allowed {
			t.Errorf("%s: denied %+v", body, r)
		}
		sameResult(t, s.Schema(responses), []byte(body))
	}
	cases := []struct {
		body   string
		reason Reason
		field  string
	}{
		{cu(`,"model":"o3-pro"`), ReasonUnknownField, "input[0].model"},
		{itemBody(`{"model":"o3-pro","type":"configuration_update"}`), ReasonUnknownField, "input[0].model"},
		{cu(`,"tools":[{"type":"web_search"}]`), ReasonUnknownField, "input[0].tools"},
		{cu(`,"file_id":"f"`), ReasonFileReference, "input[0].file_id"},
		{cu(`,"content":"x"`), ReasonUnknownField, "input[0].content"},
		{cu(`,"output":"x"`), ReasonUnknownField, "input[0].output"},
		{cu(`,"role":"developer"`), ReasonUnknownField, "input[0].role"},
		{cu(`,"reasoning":"high"`), ReasonWrongType, "input[0].reasoning"},
		{cu(`,"reasoning":{"effort":{"x":1}}`), ReasonWrongType, "input[0].reasoning.effort"},
		{cu(`,"reasoning":{"tools":"x"}`), ReasonUnknownField, "input[0].reasoning.tools"},
		{cu(`,"reasoning":{"type":"web_search"}`), ReasonUnknownField, "input[0].reasoning.type"},
		{cu(`,"reasoning":{"effort":"` + strings.Repeat("a", maxFlatValueBytes+1) + `"}`), ReasonWrongType, "input[0].reasoning.effort"},
		{cu(`,"reasoning":{},"reasoning":{}`), ReasonDuplicateKey, "reasoning"},
	}
	for _, tc := range cases {
		r := s.Check(responses, bearer(), cred, []byte(tc.body))
		if r.Allowed || r.Reason != tc.reason || r.Field != tc.field {
			t.Errorf("%.90s: got %+v, want %q %q", tc.body, r, tc.reason, tc.field)
		}
		sameResult(t, s.Schema(responses), []byte(tc.body))
	}
}

// Security: the tools list of the item has the limits of every list and the
// whole body, in the item and in a namespace.
func TestExtraToolsLimits(t *testing.T) {
	s := loadShipped(t)
	list := func(n int) string {
		return `[` + strings.TrimSuffix(strings.Repeat(`{"type":"local_shell"},`, n), ",") + `]`
	}
	big := `[{"type":"function","name":"` + strings.Repeat("a", MaxBodyBytes) + `"}]`
	for _, sc := range bothOpenAI {
		if r := s.Check(sc, bearer(), cred, []byte(itemBody(extraTools(list(MaxArrayItems))))); !r.Allowed {
			t.Errorf("%s: a list at the limit: %+v", sc, r)
		}
		for name, body := range map[string]string{
			"in the item":    itemBody(extraTools(list(MaxArrayItems + 1))),
			"in a namespace": itemBody(extraTools(`[` + namespace(list(MaxArrayItems+1)) + `]`)),
			"body size":      itemBody(extraTools(big)),
		} {
			if r := s.Check(sc, bearer(), cred, []byte(body)); r.Allowed {
				t.Errorf("%s, %s: allowed", sc, name)
			}
		}
	}
}
