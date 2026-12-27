package modelcheck

import "testing"

type memberCase struct {
	name, body string
	reason     Reason
	field      string
}

// memberCases checks that the API-key schema denies each body with its reason
// and field, and that the ChatGPT schema, which has no such lists, takes it.
func memberCases(t *testing.T, good []string, cases []memberCase) {
	t.Helper()
	s := loadShipped(t)
	for _, body := range good {
		if r := s.Check(responses, bearer(), cred, []byte(body)); !r.Allowed {
			t.Errorf("%s: denied %+v", body, r)
		}
		sameResult(t, s.Schema(responses), []byte(body))
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			denied(t, s, responses, tc.body, tc.reason, tc.field)
			if r := s.Check(chatgpt, bearer(), cred, []byte(tc.body)); !r.Allowed {
				t.Errorf("%s: denied %+v; its rule did not change", chatgpt, r)
			}
			sameResult(t, s.Schema(chatgpt), []byte(tc.body))
		})
	}
}

// Security: the reasoning of a configuration_update holds the effort only, so
// no second model hides in it.
func TestConfigurationUpdateReasoning(t *testing.T) {
	cu := func(v string) string { return itemBody(`{"type":"configuration_update","reasoning":` + v + `}`) }
	memberCases(t, []string{cu(`{"effort":"high"}`), cu(`{}`)}, []memberCase{
		{"model", cu(`{"effort":"high","model":"o3-pro"}`), ReasonUnknownField, "input[0].reasoning.model"},
		{"another member", cu(`{"summary":"auto"}`), ReasonUnknownField, "input[0].reasoning.summary"},
		{"another case", cu(`{"Effort":"high"}`), ReasonUnknownField, "input[0].reasoning.Effort"},
		{"before type", itemBody(`{"reasoning":{"model":"o3-pro"},"type":"configuration_update"}`), ReasonUnknownField, "input[0].reasoning.model"},
	})
}

// Security: stream_options holds only the member Codex sends, with a scalar,
// and client_metadata names no setting of the request.
func TestMetadataMembers(t *testing.T) {
	so := func(v string) string { return respBody(`,"stream_options":` + v) }
	cm := func(v string) string { return respBody(`,"client_metadata":` + v) }
	memberCases(t, []string{
		so(`{"reasoning_summary_delivery":"sequential_cutoff"}`), so(`{}`), so(`null`),
		cm(`{"session_id":"s","x-codex-turn-metadata":"{}"}`),
		cm(`{"a":{"model":"the name of a model in a nested note"}}`),
	}, []memberCase{
		{"stream model", so(`{"model":"o3-pro"}`), ReasonUnknownField, "stream_options.model"},
		{"stream store", so(`{"reasoning_summary_delivery":"x","store":true}`), ReasonUnknownField, "stream_options.store"},
		{"stream include_usage", so(`{"include_usage":true}`), ReasonUnknownField, "stream_options.include_usage"},
		{"stream object", so(`{"reasoning_summary_delivery":{"model":"o3-pro"}}`), ReasonWrongType, "stream_options.reasoning_summary_delivery"},
		{"stream list", so(`{"reasoning_summary_delivery":["x"]}`), ReasonWrongType, "stream_options.reasoning_summary_delivery"},
		{"metadata model", cm(`{"model":"o3-pro"}`), ReasonUnknownField, "client_metadata.model"},
		{"metadata store", cm(`{"a":"b","store":true}`), ReasonUnknownField, "client_metadata.store"},
		{"metadata include", cm(`{"include":["x"]}`), ReasonUnknownField, "client_metadata.include"},
		{"metadata service_tier", cm(`{"service_tier":"priority"}`), ReasonUnknownField, "client_metadata.service_tier"},
		{"metadata another spelling", cm(`{"Service-Tier":"priority"}`), ReasonUnknownField, "client_metadata.Service-Tier"},
	})
}

// Security: a tool holds only the members its type has in the captures, at
// the top, in a namespace and in an item.
func TestToolMembers(t *testing.T) {
	in := func(tool string) string { return respToolBody(namespace(`[` + tool + `]`)) }
	item := func(tool string) string { return itemBody(extraTools(`[` + tool + `]`)) }
	memberCases(t, []string{
		respToolBody(`{"defer_loading":true,"description":"d","name":"f","parameters":{"model":"x","tools":[]},"strict":false,"type":"function"}`),
		respToolBody(`{"format":{"type":"grammar"},"description":"d","name":"c","type":"custom"}`),
		respToolBody(`{"type":"local_shell"}`),
	}, []memberCase{
		{"namespace server_url", respToolBody(`{"type":"namespace","server_url":"https://x","connector_id":"c","tools":[]}`), ReasonUnknownField, "tools[0].server_url"},
		{"namespace before type", respToolBody(`{"tools":[],"connector_id":"c","type":"namespace"}`), ReasonUnknownField, "tools[0].connector_id"},
		{"function with tools", respToolBody(`{"type":"function","name":"f","tools":[{"type":"mcp"}]}`), ReasonUnknownField, "tools[0].tools"},
		{"function with a format", respToolBody(`{"format":{},"name":"f","type":"function"}`), ReasonUnknownField, "tools[0].format"},
		{"custom with parameters", respToolBody(`{"type":"custom","name":"c","parameters":{}}`), ReasonUnknownField, "tools[0].parameters"},
		{"custom with server_url", respToolBody(`{"type":"custom","name":"c","server_url":"https://x"}`), ReasonUnknownField, "tools[0].server_url"},
		{"local_shell with environment", respToolBody(`{"type":"local_shell","environment":{}}`), ReasonUnknownField, "tools[0].environment"},
		{"in a namespace", in(`{"type":"function","name":"f","server_url":"https://x"}`), ReasonUnknownField, "tools[0].tools[0].server_url"},
		{"in an item", item(`{"type":"function","name":"f","server_url":"https://x"}`), ReasonUnknownField, "input[0].tools[0].server_url"},
	})
}
