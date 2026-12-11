package openai

import "testing"

// The ChatGPT sign-in of Codex (spike SF-1) sends Responses API bodies to
// chatgpt.com under /backend-api/codex. The decoder keys on that one endpoint
// and on nothing else of the host, and the two endpoints never cross.
func TestMatchesChatGPT(t *testing.T) {
	if !MatchesChatGPT("chatgpt.com", "POST", "/backend-api/codex/responses") {
		t.Fatal("the ChatGPT Responses call is not matched")
	}
	if !MatchesChatGPT("chatgpt.com", "POST", "/backend-api/codex/responses?stream=true") {
		t.Fatal("a query string is refused")
	}
	for _, c := range [][3]string{
		{"chatgpt.com", "POST", "/backend-api/codex/responses/compact"},
		{"chatgpt.com", "POST", "/backend-api/codex/responses/resp_1"},
		{"chatgpt.com", "GET", "/backend-api/codex/responses"},
		{"chatgpt.com", "POST", "/backend-api/codex"},
		{"chatgpt.com", "POST", "/backend-api/conversation"},
		{"chatgpt.com", "POST", "/v1/responses"},
		{"chatgpt.com", "POST", "/backend-api/codex/responsesX"},
		{"x.chatgpt.com", "POST", "/backend-api/codex/responses"},
		{"chatgpt.com.example.net", "POST", "/backend-api/codex/responses"},
		{"CHATGPT.COM", "POST", "/backend-api/codex/responses"},
		{"auth.openai.com", "POST", "/oauth/token"},
		{"auth.openai.com", "POST", "/backend-api/codex/responses"},
		{"api.openai.com", "POST", "/backend-api/codex/responses"},
	} {
		if MatchesChatGPT(c[0], c[1], c[2]) {
			t.Errorf("%v matched", c)
		}
	}
	if Matches("chatgpt.com", "POST", "/backend-api/codex/responses") {
		t.Error("the API key decoder matches the ChatGPT endpoint")
	}
	if MatchesChatGPT(Host, Method, Path) {
		t.Error("the ChatGPT decoder matches the API key endpoint")
	}
	if !Matches(Host, Method, Path+"?x=1") {
		t.Error("the API key endpoint with a query is no longer matched")
	}
}
