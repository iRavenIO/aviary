package proxy

import (
	"bytes"
	"os"
	"strings"
	"testing"

	"gitlab.com/koushamad/aviary/gateway/internal/openai"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// The openai-chatgpt set (spike SF-1): Codex signed in with a ChatGPT
// subscription posts Responses API bodies to chatgpt.com under
// /backend-api/codex. The shipped request schema checks them, the Responses
// decoder reads them, the account id header passes, and no other endpoint of
// the host is open.
const (
	chatgptPath = "/backend-api/codex/responses"
	// The placeholder has the JWT shape of RunCodexSignInFile.accessPlaceholder:
	// "<minted>.<base64url payload>.<signature>" (amendment C88).
	chatgptPlaceholder = "avx_ph_openai-chatgpt-chatgpt-mac_0123456789abcdef.eyJleHAiOjQxMDI0NDQ4MDB9.YXZpYXJ5LXVuc2lnbmVk"
	chatgptAccount     = "acct-0000-1111-2222-333344445555"
)

func openaiTestdata(t *testing.T, name string) []byte {
	t.Helper()
	b, err := os.ReadFile("../openai/testdata/" + name)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func chatgptHarness(t *testing.T) *harness {
	t.Helper()
	r := schemaRule("openai-chatgpt", "chatgpt.com", openai.ChatGPTSchema, "POST", chatgptPath)
	r.Credential = "openai-chatgpt"
	r.MaxRequestBytes = openai.MaxRequestBytes
	return newHarness(t, allowlist(r))
}

const chatgptHead = "Authorization: Bearer " + chatgptPlaceholder + "\r\nChatgpt-Account-Id: " + chatgptAccount + "\r\n"

func TestChatGPTCallIsCheckedAndDecoded(t *testing.T) {
	h := chatgptHarness(t)
	sse := openaiTestdata(t, "turn1_response.sse")
	h.script(chunkedAnswer("Content-Type: text/event-stream\r\n", splitEvents(sse)...))
	resp, body, _ := h.call("chatgpt.com", post("chatgpt.com", chatgptPath, chatgptHead, openaiTestdata(t, "turn1_request.json")))
	if resp.StatusCode != 200 || !bytes.Equal(body, sse) {
		t.Fatalf("status %d, body %q", resp.StatusCode, body)
	}
	reqs := h.inj.requests()
	if len(reqs) != 1 {
		t.Fatalf("%d requests reached the injector", len(reqs))
	}
	got := reqs[0]
	if got.head.RuleID != "openai-chatgpt" || got.head.Slot != "openai-chatgpt" || got.head.Host != "chatgpt.com" {
		t.Errorf("injector header %+v", got.head)
	}
	// The JWT-shaped placeholder passes the model API check (C88) and reaches
	// the injector unchanged, which puts the secret in its place.
	if v := got.req.Header.Values("Authorization"); len(v) != 1 || v[0] != "Bearer "+chatgptPlaceholder {
		t.Errorf("authorization %q", v)
	}
	if v := got.req.Header.Get("Chatgpt-Account-Id"); v != chatgptAccount {
		t.Errorf("account id header %q", v)
	}
	if len(h.events()) == 0 {
		t.Error("the Responses decoder gave no event for the ChatGPT call")
	}
	xs := exchangeByPath(h, chatgptPath)
	if len(xs) != 1 || xs[0].Decision != wire.DecisionAllowed {
		t.Fatalf("exchanges %+v", xs)
	}
}

// Another path of chatgpt.com and the token renewal of auth.openai.com are
// blocked by the proxy: nothing reaches the injector.
func TestChatGPTOtherEndpointsBlocked(t *testing.T) {
	for name, c := range map[string][2]string{
		"other backend path": {"chatgpt.com", "/backend-api/conversation"},
		"compact endpoint":   {"chatgpt.com", chatgptPath + "/compact"},
		"OpenAI API path":    {"chatgpt.com", "/v1/responses"},
		"token renewal":      {"auth.openai.com", "/oauth/token"},
	} {
		t.Run(name, func(t *testing.T) {
			h := chatgptHarness(t)
			resp, _, _ := h.call(c[0], post(c[0], c[1], chatgptHead, openaiTestdata(t, "turn1_request.json")))
			if resp.StatusCode != 403 {
				t.Fatalf("status %d, want 403", resp.StatusCode)
			}
			if n := len(h.inj.requests()); n != 0 {
				t.Fatalf("%d requests reached the injector", n)
			}
			if xs := exchangeByPath(h, c[1]); len(xs) != 1 || xs[0].Decision != wire.DecisionBlocked {
				t.Fatalf("exchanges %+v", xs)
			}
		})
	}
}

// A body that the Responses schema refuses is refused on the ChatGPT
// endpoint too.
func TestChatGPTBodyIsChecked(t *testing.T) {
	h := chatgptHarness(t)
	bad := []byte(`{"model":"gpt-x","input":"hi","background":true}`)
	resp, body, _ := h.call("chatgpt.com", post("chatgpt.com", chatgptPath, chatgptHead, bad))
	if resp.StatusCode != 403 || !strings.Contains(string(body), "background") {
		t.Fatalf("status %d, body %q", resp.StatusCode, body)
	}
	if n := len(h.inj.requests()); n != 0 {
		t.Fatalf("%d requests reached the injector", n)
	}
}

// Amendment C88: Codex reads the model list before its first call. The rule
// is GET only, with no schema and no body, so the proxy sends it to the
// injector with the slot, and no decoder reads it as a Responses call.
const (
	chatgptModels   = "/backend-api/codex/models"
	chatgptAccounts = "/backend-api/wham/accounts/check"
)

func chatgptModelsHarness(t *testing.T) *harness {
	t.Helper()
	r := schemaRule("openai-chatgpt", "chatgpt.com", openai.ChatGPTSchema, "POST", chatgptPath)
	r.Credential = "openai-chatgpt"
	r.MaxRequestBytes = openai.MaxRequestBytes
	m := rule("openai-chatgpt-models", "chatgpt.com")
	m.Port, m.Methods, m.Paths, m.Credential, m.MaxRequestBytes = 443, []string{"GET"}, []string{chatgptModels}, "openai-chatgpt", 0
	a := m
	a.ID, a.Name, a.Paths = "openai-chatgpt-accounts", "openai-chatgpt-accounts", []string{chatgptAccounts}
	return newHarness(t, allowlist(r, m, a))
}

func chatgptGet(path string) string {
	return "GET " + path + " HTTP/1.1\r\nHost: chatgpt.com\r\n" + chatgptHead + "\r\n"
}

func TestChatGPTModelListIsForwardedNotDecoded(t *testing.T) {
	h := chatgptModelsHarness(t)
	list := []byte(`{"models":[]}`)
	h.script(rawAnswer("200 OK", "Content-Type: application/json\r\n", list))
	resp, body, _ := h.call("chatgpt.com", chatgptGet(chatgptModels+"?client_version=0.177.1"))
	if resp.StatusCode != 200 || !bytes.Equal(body, list) {
		t.Fatalf("status %d, body %q", resp.StatusCode, body)
	}
	reqs := h.inj.requests()
	if len(reqs) != 1 {
		t.Fatalf("%d requests reached the injector", len(reqs))
	}
	if got := reqs[0].head; got.RuleID != "openai-chatgpt-models" || got.Slot != "openai-chatgpt" || got.Host != "chatgpt.com" {
		t.Errorf("injector header %+v", got)
	}
	if n := len(h.events()); n != 0 {
		t.Errorf("the model list was decoded: %d events", n)
	}
}

// The account check is forwarded with the slot and not decoded.
func TestChatGPTAccountCheckIsForwardedNotDecoded(t *testing.T) {
	h := chatgptModelsHarness(t)
	h.script(rawAnswer("200 OK", "Content-Type: application/json\r\n", []byte(`{}`)))
	resp, _, _ := h.call("chatgpt.com", chatgptGet(chatgptAccounts+"?x=1"))
	if resp.StatusCode != 200 {
		t.Fatalf("status %d", resp.StatusCode)
	}
	reqs := h.inj.requests()
	if len(reqs) != 1 || reqs[0].head.RuleID != "openai-chatgpt-accounts" || reqs[0].head.Slot != "openai-chatgpt" {
		t.Fatalf("injector requests %+v", reqs)
	}
	if n := len(h.events()); n != 0 {
		t.Errorf("the account check was decoded: %d events", n)
	}
}

// Security (C88): only GET on the exact path. A sub path, a longer segment,
// another method, and the other paths Codex calls first are blocked before
// the injector, so the token goes on none of them.
func TestChatGPTModelListNearMissesBlocked(t *testing.T) {
	for name, raw := range map[string]string{
		"sub path":       chatgptGet(chatgptModels + "/x"),
		"longer segment": chatgptGet(chatgptModels + "X"),
		"POST":           post("chatgpt.com", chatgptModels, chatgptHead, []byte("{}")),
		"check sub path": chatgptGet(chatgptAccounts + "/x"),
		"check longer":   chatgptGet(chatgptAccounts + "X"),
		"POST check":     post("chatgpt.com", chatgptAccounts, chatgptHead, []byte("{}")),
		"wham accounts":  chatgptGet("/backend-api/wham/accounts"),
		"user settings":  chatgptGet("/backend-api/wham/settings/user"),
		"plugins":        chatgptGet("/backend-api/ps/plugins/installed"),
		"mcp":            post("chatgpt.com", "/backend-api/ps/mcp", chatgptHead, []byte("{}")),
		"GET responses":  chatgptGet(chatgptPath),
	} {
		t.Run(name, func(t *testing.T) {
			h := chatgptModelsHarness(t)
			resp, _, _ := h.call("chatgpt.com", raw)
			if resp.StatusCode != 403 {
				t.Fatalf("status %d, want 403", resp.StatusCode)
			}
			if n := len(h.inj.requests()); n != 0 {
				t.Fatalf("%d requests reached the injector", n)
			}
		})
	}
}

// Security (C88): a real JWT in place of the placeholder is a foreign
// credential, refused before the injector.
func TestChatGPTForeignJWTRefused(t *testing.T) {
	for name, head := range map[string]string{
		"real JWT":       "Authorization: Bearer eyJhbGciOi.x.y\r\n",
		"dot before":     "Authorization: Bearer x." + chatgptPlaceholder + "\r\n",
		"slash in token": "Authorization: Bearer " + chatgptPlaceholder + "/x\r\n",
		"second foreign": "Authorization: Bearer " + chatgptPlaceholder + "\r\nAuthorization: Bearer eyJhbGciOi.x.y\r\n",
		"dotted api key": "Authorization: Bearer " + chatgptPlaceholder + "\r\nX-Api-Key: sk.abc.def\r\n",
	} {
		t.Run(name, func(t *testing.T) {
			h := chatgptHarness(t)
			resp, _, _ := h.call("chatgpt.com", post("chatgpt.com", chatgptPath, head, openaiTestdata(t, "turn1_request.json")))
			if resp.StatusCode != 403 {
				t.Fatalf("status %d, want 403", resp.StatusCode)
			}
			if n := len(h.inj.requests()); n != 0 {
				t.Fatalf("%d requests reached the injector", n)
			}
		})
	}
}

// Amendment C89: Codex in ChatGPT mode sends its tools as an input item of
// type additional_tools. The item passes with function and custom tools; a
// server-side or unknown tool inside it is refused before the injector.
const chatgptExtraTools = `{"model":"gpt-5.1-codex","instructions":"You are Codex.","input":[` +
	`{"type":"message","role":"developer","content":[{"type":"input_text","text":"<permissions>"}]},` +
	`{"type":"additional_tools","tools":[{"type":"function","name":"shell","parameters":{"type":"object"}},` +
	`{"type":"custom","name":"apply_patch"}]},` +
	`{"type":"message","role":"user","content":[{"type":"input_text","text":"hello"}]}],` +
	`"tools":[],"store":false,"stream":true}`

func TestChatGPTAdditionalToolsAllowed(t *testing.T) {
	h := chatgptHarness(t)
	sse := openaiTestdata(t, "turn1_response.sse")
	h.script(chunkedAnswer("Content-Type: text/event-stream\r\n", splitEvents(sse)...))
	resp, _, _ := h.call("chatgpt.com", post("chatgpt.com", chatgptPath, chatgptHead, []byte(chatgptExtraTools)))
	if resp.StatusCode != 200 {
		t.Fatalf("status %d", resp.StatusCode)
	}
	if n := len(h.inj.requests()); n != 1 {
		t.Fatalf("%d requests reached the injector", n)
	}
}

func TestChatGPTAdditionalToolsServerSideRefused(t *testing.T) {
	for _, typ := range []string{"web_search", "mcp", "file_search", "code_interpreter", "image_generation", "computer_use_preview", "unknown_tool"} {
		t.Run(typ, func(t *testing.T) {
			h := chatgptHarness(t)
			body := strings.Replace(chatgptExtraTools, `{"type":"custom","name":"apply_patch"}`, `{"type":"`+typ+`"}`, 1)
			resp, msg, _ := h.call("chatgpt.com", post("chatgpt.com", chatgptPath, chatgptHead, []byte(body)))
			if resp.StatusCode != 403 || !strings.Contains(string(msg), "input[1].tools[1].type") {
				t.Fatalf("status %d, body %q", resp.StatusCode, msg)
			}
			if n := len(h.inj.requests()); n != 0 {
				t.Fatalf("%d requests reached the injector", n)
			}
		})
	}
}

// Amendment C89: Codex groups deferred tools in a namespace inside the
// additional_tools item. Function tools in a namespace pass.
func TestChatGPTNamespaceAllowed(t *testing.T) {
	h := chatgptHarness(t)
	sse := openaiTestdata(t, "turn1_response.sse")
	h.script(chunkedAnswer("Content-Type: text/event-stream\r\n", splitEvents(sse)...))
	body := strings.Replace(chatgptExtraTools, `{"type":"custom","name":"apply_patch"}`,
		`{"type":"namespace","name":"mcp__docs","description":"Docs","tools":[`+
			`{"type":"function","name":"search","parameters":{"type":"object"}},{"type":"function","name":"fetch"}]}`, 1)
	resp, _, _ := h.call("chatgpt.com", post("chatgpt.com", chatgptPath, chatgptHead, []byte(body)))
	if resp.StatusCode != 200 {
		t.Fatalf("status %d", resp.StatusCode)
	}
	if n := len(h.inj.requests()); n != 1 {
		t.Fatalf("%d requests reached the injector", n)
	}
}

// Amendment C89: a configuration_update context item between the messages
// passes under the ChatGPT schema.
func TestChatGPTConfigurationUpdateAllowed(t *testing.T) {
	h := chatgptHarness(t)
	sse := openaiTestdata(t, "turn1_response.sse")
	h.script(chunkedAnswer("Content-Type: text/event-stream\r\n", splitEvents(sse)...))
	body := `{"model":"gpt-5.1-codex","instructions":"You are Codex.","input":[` +
		`{"type":"message","role":"developer","content":[{"type":"input_text","text":"<permissions>"}]},` +
		`{"type":"configuration_update","developer_instructions":"Be brief.","base_instructions":"You are Codex."},` +
		`{"type":"message","role":"user","content":[{"type":"input_text","text":"hello"}]}],` +
		`"tools":[],"store":false,"stream":true}`
	resp, _, _ := h.call("chatgpt.com", post("chatgpt.com", chatgptPath, chatgptHead, []byte(body)))
	if resp.StatusCode != 200 {
		t.Fatalf("status %d", resp.StatusCode)
	}
	if n := len(h.inj.requests()); n != 1 {
		t.Fatalf("%d requests reached the injector", n)
	}
}

// Amendment C89: Codex sends client_metadata at the top of the body.
func TestChatGPTClientMetadataAllowed(t *testing.T) {
	h := chatgptHarness(t)
	sse := openaiTestdata(t, "turn1_response.sse")
	h.script(chunkedAnswer("Content-Type: text/event-stream\r\n", splitEvents(sse)...))
	body := strings.Replace(chatgptExtraTools, `"store":false`, `"client_metadata":{"x-codex-turn-metadata":"{}"},"store":false`, 1)
	resp, _, _ := h.call("chatgpt.com", post("chatgpt.com", chatgptPath, chatgptHead, []byte(body)))
	if resp.StatusCode != 200 {
		t.Fatalf("status %d", resp.StatusCode)
	}
	if n := len(h.inj.requests()); n != 1 {
		t.Fatalf("%d requests reached the injector", n)
	}
}

// Amendment C89: a request with every ChatGPT-only field of Codex passes.
func TestChatGPTAllFieldsAllowed(t *testing.T) {
	h := chatgptHarness(t)
	sse := openaiTestdata(t, "turn1_response.sse")
	h.script(chunkedAnswer("Content-Type: text/event-stream\r\n", splitEvents(sse)...))
	body := strings.Replace(chatgptExtraTools, `"store":false`, `"client_metadata":{},"access_programs":[],`+
		`"request_country":"DE","stream_options":{"include_usage":true},"prompt_cache_options":null,"store":false`, 1)
	resp, _, _ := h.call("chatgpt.com", post("chatgpt.com", chatgptPath, chatgptHead, []byte(body)))
	if resp.StatusCode != 200 {
		t.Fatalf("status %d", resp.StatusCode)
	}
	if n := len(h.inj.requests()); n != 1 {
		t.Fatalf("%d requests reached the injector", n)
	}
}
