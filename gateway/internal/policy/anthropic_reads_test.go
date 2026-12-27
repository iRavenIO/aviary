package policy

import "testing"

// anthropicRules are the agent's rules of the anthropic-messages set as the
// daemon sends them: the two schema rules and
// the two reads Claude Code makes at start. The reads are GET only, no
// body, no schema.
func anthropicRules() []Rule {
	model := func(id, path string) Rule {
		return Rule{
			ID: id, Host: "api.anthropic.com", Port: 443,
			Methods: []string{"POST"}, Paths: []string{path},
			Credential: "anthropic", MaxRequestBytes: i64(33554432), Schema: id,
		}
	}
	read := func(id, path string) Rule {
		return Rule{
			ID: id, Host: "api.anthropic.com", Port: 443,
			Methods: []string{"GET"}, Paths: []string{path},
			Credential: "anthropic", MaxRequestBytes: i64(0),
		}
	}
	return []Rule{
		model("anthropic-messages", "/v1/messages"),
		model("anthropic-count-tokens", "/v1/messages/count_tokens"),
		read("anthropic-settings", "/api/claude_code/settings"),
		read("anthropic-policy-limits", "/api/claude_code/policy_limits"),
	}
}

// The two reads pass with the credential and no schema.
func TestAnthropicReadsPass(t *testing.T) {
	p := allowlist(anthropicRules()...)
	for path, id := range map[string]string{
		"/api/claude_code/settings":      "anthropic-settings",
		"/api/claude_code/policy_limits": "anthropic-policy-limits",
	} {
		r := req("GET", "api.anthropic.com", path)
		r.BodyBytes = 0
		d := Decide(p, r)
		if !d.Allowed || d.RuleID != id || d.Credential != "anthropic" || d.Schema != "" || d.MaxRequestBytes != 0 {
			t.Errorf("%s: got %+v", path, d)
		}
	}
	// The messages rule is unchanged.
	if d := Decide(p, req("POST", "api.anthropic.com", "/v1/messages")); !d.Allowed || d.Schema != "anthropic-messages" {
		t.Errorf("messages: got %+v", d)
	}
}

// Security: the reads open two exact GET paths and nothing else. A
// GET with a body, another method on the two paths, another /api/ path, a
// GET on the schema paths and every near miss stay blocked.
func TestAnthropicReadsNearMissesBlocked(t *testing.T) {
	p := allowlist(anthropicRules()...)
	withBody := req("GET", "api.anthropic.com", "/api/claude_code/settings")
	if d := Decide(p, withBody); d.Allowed {
		t.Errorf("a GET with a body was allowed: %+v", d)
	}
	withBody = req("GET", "api.anthropic.com", "/api/claude_code/policy_limits")
	if d := Decide(p, withBody); d.Allowed {
		t.Errorf("a GET with a body was allowed: %+v", d)
	}
	for name, r := range map[string]Request{
		"POST settings":       req("POST", "api.anthropic.com", "/api/claude_code/settings"),
		"POST policy limits":  req("POST", "api.anthropic.com", "/api/claude_code/policy_limits"),
		"PUT settings":        req("PUT", "api.anthropic.com", "/api/claude_code/settings"),
		"DELETE settings":     req("DELETE", "api.anthropic.com", "/api/claude_code/settings"),
		"HEAD settings":       req("HEAD", "api.anthropic.com", "/api/claude_code/settings"),
		"other api path":      req("GET", "api.anthropic.com", "/api/oauth/profile"),
		"other claude path":   req("GET", "api.anthropic.com", "/api/claude_code/metrics"),
		"api base":            req("GET", "api.anthropic.com", "/api/claude_code"),
		"settings sub path":   req("GET", "api.anthropic.com", "/api/claude_code/settings/x"),
		"settings longer":     req("GET", "api.anthropic.com", "/api/claude_code/settingsX"),
		"dot segments":        req("GET", "api.anthropic.com", "/api/claude_code/settings/../../oauth/profile"),
		"GET messages":        req("GET", "api.anthropic.com", "/v1/messages"),
		"GET models":          req("GET", "api.anthropic.com", "/v1/models"),
		"GET files":           req("GET", "api.anthropic.com", "/v1/files"),
		"sub domain":          req("GET", "x.api.anthropic.com", "/api/claude_code/settings"),
		"look-alike host":     req("GET", "api.anthropic.com.evil.com", "/api/claude_code/settings"),
		"console host":        req("GET", "console.anthropic.com", "/api/claude_code/settings"),
		"POST other api path": req("POST", "api.anthropic.com", "/api/claude_code/metrics"),
	} {
		r.BodyBytes = 0
		if d := Decide(p, r); d.Allowed || d.Credential != "" {
			t.Errorf("%s: got %+v", name, d)
		}
	}
	plain := req("GET", "api.anthropic.com", "/api/claude_code/settings")
	plain.BodyBytes = 0
	plain.Scheme = "http"
	if d := Decide(p, plain); d.Allowed {
		t.Errorf("plain http allowed: %+v", d)
	}
}

// Security: open mode with the four exact rules. The
// four endpoints carry the credential; every other method or path of the
// host carries none and is outside the rules.
func TestAnthropicRulesOpenMode(t *testing.T) {
	p := Policy{Mode: ModeOpen, Rules: anthropicRules()}
	for _, c := range []struct{ method, path, id string }{
		{"POST", "/v1/messages", "anthropic-messages"},
		{"POST", "/v1/messages/count_tokens", "anthropic-count-tokens"},
		{"GET", "/api/claude_code/settings", "anthropic-settings"},
		{"GET", "/api/claude_code/policy_limits", "anthropic-policy-limits"},
	} {
		r := req(c.method, "api.anthropic.com", c.path)
		if c.method == "GET" {
			r.BodyBytes = 0
		}
		if d := Decide(p, r); !d.Allowed || d.RuleID != c.id || d.Credential != "anthropic" {
			t.Errorf("%s %s: got %+v", c.method, c.path, d)
		}
	}
	for name, r := range map[string]Request{
		"GET files":      req("GET", "api.anthropic.com", "/v1/files"),
		"POST files":     req("POST", "api.anthropic.com", "/v1/files"),
		"POST batches":   req("POST", "api.anthropic.com", "/v1/messages/batches"),
		"DELETE file":    req("DELETE", "api.anthropic.com", "/v1/files/f1"),
		"oauth profile":  req("GET", "api.anthropic.com", "/api/oauth/profile"),
		"PUT messages":   req("PUT", "api.anthropic.com", "/v1/messages"),
		"POST settings":  req("POST", "api.anthropic.com", "/api/claude_code/settings"),
		"trailing slash": req("GET", "api.anthropic.com", "/api/claude_code/settings/"),
		"segment case":   req("GET", "api.anthropic.com", "/api/claude_code/Settings"),
	} {
		r.BodyBytes = 0
		if d := Decide(p, r); d.Allowed || d.Credential != "" {
			t.Errorf("%s: got %+v", name, d)
		}
	}
}
