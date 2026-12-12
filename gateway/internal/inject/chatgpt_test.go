package inject

import (
	"net/http"
	"strings"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// The openai-chatgpt set (spike SF-1): Codex in the VM signs in with a
// ChatGPT subscription through a placeholder. The Mac puts the real bearer
// token on the Responses call to chatgpt.com only; the account id header is
// no secret and passes unchanged; the token renewal of auth.openai.com is
// refused.
const (
	chatgptHost         = "chatgpt.com"
	chatgptRule         = "openai-chatgpt"
	chatgptSlot         = "openai-chatgpt"
	chatgptPath         = "/backend-api/codex/responses"
	chatgptModelsRule   = "openai-chatgpt-models"
	chatgptModels       = "/backend-api/codex/models"
	chatgptAccountsRule = "openai-chatgpt-accounts"
	chatgptAccounts     = "/backend-api/wham/accounts/check"
	// The placeholder has the JWT shape of RunCodexSignInFile.accessPlaceholder:
	// "<minted>.<base64url payload>.<signature>" (amendment C88).
	chatgptPlaceholder = "avx_ph_openai-chatgpt-chatgpt-mac_0123456789abcdef.eyJleHAiOjQxMDI0NDQ4MDB9.YXZpYXJ5LXVuc2lnbmVk"
	// chatgptSecret holds secretMarker, so checkNoSecret looks for it in
	// every log line, record, error and answer to av-proxy.
	chatgptSecret = secretMarker + "-chatgpt-access-token"
	renewHost     = "auth.openai.com"
	accountID     = "acct-0000-1111-2222-333344445555"
)

func chatgptEnv(t *testing.T) *env {
	t.Helper()
	ca, caKey := newCA(t, "Test Root")
	c := newCerts(t)
	c.roots.AddCert(ca)
	cert := leaf(t, ca, caKey, []string{chatgptHost, renewHost, plainHost}, time.Now().Add(time.Hour))
	up := &upstream{cert: &cert}
	// The answer echoes the request's credential field, so a token that
	// leaked into the answer would be seen by checkNoSecret.
	up.answer = func(req *http.Request, _ []byte) string {
		body := "echo " + req.Header.Get("Authorization")
		return "HTTP/1.1 200 OK\r\ncontent-length: " + itoa(len(body)) + "\r\n\r\n" + body
	}
	e := newEnv(t, up, envOptions{roots: c.roots})
	e.send(wire.InjectorConfig{Credentials: []wire.Credential{
		{Slot: chatgptSlot, Kind: wire.CredentialHeader, Header: "authorization", Prefix: "Bearer ",
			Placeholder: chatgptPlaceholder, Secret: wire.NewSecret([]byte(chatgptSecret))},
	}})
	e.send(wire.Start{
		Mode: wire.ModeAllowlist, Names: []string{},
		Policy: wire.Policy{
			Rules: []wire.Rule{
				{ID: chatgptRule, Protocol: "http", Host: chatgptHost, Port: 443, Methods: []string{"POST"},
					Paths: []string{chatgptPath}, Credential: chatgptSlot, MaxRequestBytes: 32 << 20,
					Schema: chatgptRule},
				{ID: chatgptModelsRule, Protocol: "http", Host: chatgptHost, Port: 443, Methods: []string{"GET"},
					Paths: []string{chatgptModels}, Credential: chatgptSlot, MaxRequestBytes: 0},
				{ID: chatgptAccountsRule, Protocol: "http", Host: chatgptHost, Port: 443, Methods: []string{"GET"},
					Paths: []string{chatgptAccounts}, Credential: chatgptSlot, MaxRequestBytes: 0},
				{ID: ruleOpen, Protocol: "http", Host: plainHost, Methods: []string{"GET", "POST"},
					MaxRequestBytes: 1 << 20},
			},
			Deny: []string{},
		},
	})
	deadline := time.Now().Add(5 * time.Second)
	for e.srv.st.Load() == nil {
		if time.Now().After(deadline) {
			t.Fatal("injector did not start")
		}
		time.Sleep(time.Millisecond)
	}
	return e
}

func chatgptPost(host, path string) string {
	return "POST " + path + " HTTP/1.1\r\nhost: " + host + "\r\nauthorization: Bearer " + chatgptPlaceholder +
		"\r\nchatgpt-account-id: " + accountID + "\r\ncontent-type: application/json\r\ncontent-length: 2\r\n\r\n{}"
}

// The token goes in on the one endpoint of the set, and the account id
// header reaches chatgpt.com unchanged.
func TestChatGPTSwapsTheToken(t *testing.T) {
	e := chatgptEnv(t)
	out := e.do(header("https", chatgptHost, 443, chatgptRule, chatgptSlot), chatgptPost(chatgptHost, chatgptPath))
	if status(t, out) != 200 {
		t.Fatalf("answer: %q", out)
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	got := e.up.got()
	if !strings.Contains(got, "authorization: Bearer "+chatgptSecret+"\r\n") {
		t.Fatalf("token not swapped in: %q", got)
	}
	if strings.Contains(got, chatgptPlaceholder) {
		t.Fatal("the placeholder reached chatgpt.com")
	}
	if !strings.Contains(got, "chatgpt-account-id: "+accountID+"\r\n") {
		t.Fatalf("account id header changed: %q", got)
	}
	if !strings.Contains(out, "echo Bearer ") || strings.Contains(out, chatgptSecret) {
		t.Fatalf("echoed token not masked: %q", out)
	}
}

// The placeholder sent to another host, whose rule names no credential, is
// placeholder misuse; nothing leaves.
func TestChatGPTPlaceholderToAnotherHost(t *testing.T) {
	e := chatgptEnv(t)
	out := e.do(header("https", plainHost, 443, ruleOpen, ""), chatgptPost(plainHost, "/upload"))
	refused(t, e, out, 403, 0, wire.AlertPlaceholderMisuse)
	if !strings.Contains(out, ReasonPlaceholder) {
		t.Fatalf("reason: %q", out)
	}
}

// Another path of chatgpt.com, and the token renewal of auth.openai.com, are
// refused even when the header from av-proxy names the set's rule and slot:
// the injector decides again and never dials.
func TestChatGPTOutsideTheSet(t *testing.T) {
	for name, c := range map[string][2]string{
		"other backend path": {chatgptHost, "/backend-api/conversation"},
		"compact endpoint":   {chatgptHost, chatgptPath + "/compact"},
		"OpenAI API path":    {chatgptHost, "/v1/responses"},
		"token renewal":      {renewHost, "/oauth/token"},
		"renewal host, path": {renewHost, chatgptPath},
	} {
		t.Run(name, func(t *testing.T) {
			e := chatgptEnv(t)
			out := e.do(header("https", c[0], 443, chatgptRule, chatgptSlot), chatgptPost(c[0], c[1]))
			refused(t, e, out, 403, 0, "")
			if strings.Contains(e.up.got(), chatgptPlaceholder) {
				t.Fatal("the placeholder left the Mac")
			}
		})
	}
}

// The renewal host with no rule named: the policy has no rule for it, so the
// request is refused and carries nothing.
func TestChatGPTRenewalWithoutRule(t *testing.T) {
	e := chatgptEnv(t)
	out := e.do(header("https", renewHost, 443, "", ""), chatgptPost(renewHost, "/oauth/token"))
	refused(t, e, out, 403, 0, "")
}

func chatgptGet(host, path string) string {
	return "GET " + path + " HTTP/1.1\r\nhost: " + host + "\r\nauthorization: Bearer " + chatgptPlaceholder +
		"\r\nchatgpt-account-id: " + accountID + "\r\n\r\n"
}

// Amendment C88: the token goes in on the GET of the model list too.
func TestChatGPTModelListSwapsTheToken(t *testing.T) {
	e := chatgptEnv(t)
	out := e.do(header("https", chatgptHost, 443, chatgptModelsRule, chatgptSlot), chatgptGet(chatgptHost, chatgptModels+"?client_version=1"))
	if status(t, out) != 200 {
		t.Fatalf("answer: %q", out)
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	got := e.up.got()
	if !strings.Contains(got, "authorization: Bearer "+chatgptSecret+"\r\n") || strings.Contains(got, chatgptPlaceholder) {
		t.Fatalf("token not swapped in: %q", got)
	}
}

// Security (C88): the injector decides again. A near miss of the model list,
// or another path Codex calls first, is refused even when av-proxy's header
// names the models rule and the slot; nothing is dialled, no token leaves.
func TestChatGPTModelListNearMissesRefused(t *testing.T) {
	for name, raw := range map[string][2]string{
		"sub path":       {chatgptHost, chatgptGet(chatgptHost, chatgptModels+"/x")},
		"longer segment": {chatgptHost, chatgptGet(chatgptHost, chatgptModels+"X")},
		"POST":           {chatgptHost, chatgptPost(chatgptHost, chatgptModels)},
		"settings user":  {chatgptHost, chatgptGet(chatgptHost, "/backend-api/wham/settings/user")},
		"mcp":            {chatgptHost, chatgptPost(chatgptHost, "/backend-api/ps/mcp")},
		"renewal host":   {renewHost, chatgptGet(renewHost, chatgptModels)},
	} {
		t.Run(name, func(t *testing.T) {
			e := chatgptEnv(t)
			out := e.do(header("https", raw[0], 443, chatgptModelsRule, chatgptSlot), raw[1])
			refused(t, e, out, 403, 0, "")
			if strings.Contains(e.up.got(), chatgptPlaceholder) {
				t.Fatal("the placeholder left the Mac")
			}
		})
	}
}

// Amendment C88: the token goes in on the account check, and only there.
func TestChatGPTAccountCheck(t *testing.T) {
	e := chatgptEnv(t)
	out := e.do(header("https", chatgptHost, 443, chatgptAccountsRule, chatgptSlot), chatgptGet(chatgptHost, chatgptAccounts))
	if status(t, out) != 200 {
		t.Fatalf("answer: %q", out)
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	if got := e.up.got(); !strings.Contains(got, "authorization: Bearer "+chatgptSecret+"\r\n") {
		t.Fatalf("token not swapped in: %q", got)
	}
	for name, path := range map[string]string{
		"sub path": chatgptAccounts + "/x", "longer": chatgptAccounts + "X",
		"wham accounts": "/backend-api/wham/accounts", "settings": "/backend-api/wham/settings/user",
	} {
		t.Run(name, func(t *testing.T) {
			e := chatgptEnv(t)
			out := e.do(header("https", chatgptHost, 443, chatgptAccountsRule, chatgptSlot), chatgptGet(chatgptHost, path))
			refused(t, e, out, 403, 0, "")
		})
	}
	e = chatgptEnv(t)
	out = e.do(header("https", chatgptHost, 443, chatgptAccountsRule, chatgptSlot), chatgptPost(chatgptHost, chatgptAccounts))
	refused(t, e, out, 403, 0, "")
}

// Security (C88): two Authorization headers, each the JWT-shaped placeholder,
// are refused by the injector; nothing is dialled.
func TestChatGPTTwoAuthorizationHeadersRefused(t *testing.T) {
	e := chatgptEnv(t)
	raw := "POST " + chatgptPath + " HTTP/1.1\r\nhost: " + chatgptHost + "\r\nauthorization: Bearer " + chatgptPlaceholder +
		"\r\nauthorization: Bearer " + chatgptPlaceholder + "\r\ncontent-type: application/json\r\ncontent-length: 2\r\n\r\n{}"
	out := e.do(header("https", chatgptHost, 443, chatgptRule, chatgptSlot), raw)
	refused(t, e, out, 403, 0, wire.AlertForeignCredential)
}
