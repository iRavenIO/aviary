package policy

import "testing"

// chatgptRule is the rule of the openai-chatgpt set as the daemon sends it:
// Codex signed in with a ChatGPT subscription calls the Responses API under
// chatgpt.com/backend-api/codex (spike SF-1).
func chatgptRule() Rule {
	return Rule{
		ID: "openai-chatgpt", Host: "chatgpt.com", Port: 443,
		Methods: []string{"POST"}, Paths: []string{"/backend-api/codex/responses"},
		Credential: "openai-chatgpt", MaxRequestBytes: i64(33554432), Schema: "openai-chatgpt",
	}
}

// The set opens one endpoint of chatgpt.com and nothing else: no other path
// of the host, no other host, and never the token renewal of auth.openai.com
// (the Mac's Codex renews the token; the VM holds no refresh token).
func TestChatGPTRule(t *testing.T) {
	p := allowlist(chatgptRule())
	d := Decide(p, req("POST", "chatgpt.com", "/backend-api/codex/responses"))
	if !d.Allowed || d.RuleID != "openai-chatgpt" || d.Credential != "openai-chatgpt" ||
		d.Schema != "openai-chatgpt" || d.MaxRequestBytes != 33554432 {
		t.Fatalf("got %+v", d)
	}
	cases := []struct {
		name string
		r    Request
		want Reason
	}{
		{"token renewal", req("POST", "auth.openai.com", "/oauth/token"), ReasonNoRule},
		{"sign-in host, codex path", req("POST", "auth.openai.com", "/backend-api/codex/responses"), ReasonNoRule},
		{"API host", req("POST", "api.openai.com", "/v1/responses"), ReasonNoRule},
		{"other backend path", req("POST", "chatgpt.com", "/backend-api/conversation"), ReasonNoRule},
		{"base path only", req("POST", "chatgpt.com", "/backend-api/codex"), ReasonNoRule},
		{"compact endpoint", req("POST", "chatgpt.com", "/backend-api/codex/responses/compact"), ReasonNoRule},
		{"OpenAI path on the host", req("POST", "chatgpt.com", "/v1/responses"), ReasonNoRule},
		{"GET", req("GET", "chatgpt.com", "/backend-api/codex/responses"), ReasonNoRule},
		{"sub domain", req("POST", "auth.chatgpt.com", "/backend-api/codex/responses"), ReasonNoRule},
		{"parent trick", req("POST", "chatgpt.com.evil.com", "/backend-api/codex/responses"), ReasonNoRule},
	}
	for _, c := range cases {
		if d := Decide(p, c.r); d.Allowed || d.Reason != c.want {
			t.Errorf("%s: got %+v, want blocked %q", c.name, d, c.want)
		}
	}
	// Dot segments that leave the base path are no way round the rule.
	if d := Decide(p, req("POST", "chatgpt.com", "/backend-api/codex/responses/../../conversation")); d.Allowed {
		t.Errorf("dot segments allowed: %+v", d)
	}
	r := req("POST", "chatgpt.com", "/backend-api/codex/responses")
	r.Scheme = "http"
	if d := Decide(p, r); d.Allowed {
		t.Errorf("plain http allowed: %+v", d)
	}
}

// In open mode the guarded rule still holds its host: another path of
// chatgpt.com is outside the rule.
func TestChatGPTRuleOpenMode(t *testing.T) {
	p := Policy{Mode: ModeOpen, Rules: []Rule{chatgptRule()}}
	if d := Decide(p, req("POST", "chatgpt.com", "/backend-api/codex/responses")); !d.Allowed || d.Credential != "openai-chatgpt" {
		t.Fatalf("full match: %+v", d)
	}
	if d := Decide(p, req("POST", "chatgpt.com", "/backend-api/conversation")); d.Allowed || d.Reason != ReasonOutsideRule {
		t.Errorf("other path: %+v", d)
	}
	// The renewal host carries no credential in open mode: no rule names it.
	if d := Decide(p, req("POST", "auth.openai.com", "/oauth/token")); d.Credential != "" || d.Schema != "" {
		t.Errorf("renewal host got a credential: %+v", d)
	}
}

// chatgptModelsRule is the second rule of the set (amendment C88): the model
// list Codex reads before its first call. GET only, no body, no schema.
func chatgptModelsRule() Rule {
	return Rule{
		ID: "openai-chatgpt-models", Host: "chatgpt.com", Port: 443,
		Methods: []string{"GET"}, Paths: []string{"/backend-api/codex/models"},
		Credential: "openai-chatgpt", MaxRequestBytes: i64(0),
	}
}

// chatgptAccountsRule is the third rule of the set (amendment C88): the
// account check of Codex's workspace routing. GET only, no body, no schema.
func chatgptAccountsRule() Rule {
	r := chatgptModelsRule()
	r.ID, r.Paths = "openai-chatgpt-accounts", []string{"/backend-api/wham/accounts/check"}
	return r
}

// Security (C88): the two reads widen the token by one read-only path.
// Every near miss, and every other path Codex calls first, stays blocked in
// both modes; a query string is no part of the match.
func TestChatGPTModelListRule(t *testing.T) {
	for _, mode := range []Mode{ModeAllowlist, ModeOpen} {
		p := Policy{Mode: mode, Rules: []Rule{chatgptRule(), chatgptModelsRule(), chatgptAccountsRule()}}
		check := req("GET", "chatgpt.com", "/backend-api/wham/accounts/check?x=1")
		check.BodyBytes = 0
		if d := Decide(p, check); !d.Allowed || d.RuleID != "openai-chatgpt-accounts" || d.Credential != "openai-chatgpt" || d.Schema != "" {
			t.Fatalf("mode %s: accounts check: %+v", mode, d)
		}
		get := req("GET", "chatgpt.com", "/backend-api/codex/models?client_version=1")
		get.BodyBytes = 0
		d := Decide(p, get)
		if !d.Allowed || d.RuleID != "openai-chatgpt-models" || d.Credential != "openai-chatgpt" || d.Schema != "" {
			t.Fatalf("mode %s: got %+v", mode, d)
		}
		if d := Decide(p, req("GET", "chatgpt.com", "/backend-api/codex/models")); d.Allowed {
			t.Errorf("mode %s: a GET with a body was allowed: %+v", mode, d)
		}
		for name, r := range map[string]Request{
			"sub path":         req("GET", "chatgpt.com", "/backend-api/codex/models/x"),
			"longer segment":   req("GET", "chatgpt.com", "/backend-api/codex/modelsX"),
			"POST":             req("POST", "chatgpt.com", "/backend-api/codex/models"),
			"HEAD":             req("HEAD", "chatgpt.com", "/backend-api/codex/models"),
			"check sub path":   req("GET", "chatgpt.com", "/backend-api/wham/accounts/check/x"),
			"check longer":     req("GET", "chatgpt.com", "/backend-api/wham/accounts/checkX"),
			"POST check":       req("POST", "chatgpt.com", "/backend-api/wham/accounts/check"),
			"wham accounts":    req("GET", "chatgpt.com", "/backend-api/wham/accounts"),
			"check sub domain": req("GET", "api.chatgpt.com", "/backend-api/wham/accounts/check"),
			"user settings":    req("GET", "chatgpt.com", "/backend-api/wham/settings/user"),
			"plugins":          req("GET", "chatgpt.com", "/backend-api/ps/plugins/suggested/codex"),
			"mcp":              req("POST", "chatgpt.com", "/backend-api/ps/mcp"),
			"GET responses":    req("GET", "chatgpt.com", "/backend-api/codex/responses"),
			"dot segments":     req("GET", "chatgpt.com", "/backend-api/codex/models/../../wham/settings/user"),
			"look-alike host":  req("GET", "chatgpt.com.evil.com", "/backend-api/codex/models"),
			"sub domain":       req("GET", "api.chatgpt.com", "/backend-api/codex/models"),
			"sign-in host":     req("GET", "auth.openai.com", "/backend-api/codex/models"),
		} {
			r.BodyBytes = 0
			if d := Decide(p, r); d.Credential != "" || (d.Allowed && d.Reason != ReasonOpenMode) {
				t.Errorf("mode %s, %s: got %+v", mode, name, d)
			}
			if d := Decide(p, r); r.Host == "chatgpt.com" && d.Allowed {
				t.Errorf("mode %s, %s: a chatgpt.com near miss was allowed: %+v", mode, name, d)
			}
		}
	}
}
