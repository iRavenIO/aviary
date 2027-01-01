package inject

import (
	"encoding/base64"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

const (
	keySlot        = "github"
	keyPlaceholder = "avx_ph_github_0123456789abcdef"
)

// keyEnv is a run with one key for two hosts, and a third rule that names it for a host that
// the key does not list.
func keyEnv(t *testing.T, ask ...string) *env {
	t.Helper()
	ca, caKey := newCA(t, "Test Root")
	c := newCerts(t)
	c.roots.AddCert(ca)
	cert := leaf(t, ca, caKey, []string{apiHost, gitHost, plainHost}, time.Now().Add(time.Hour))
	up := &upstream{cert: &cert}
	up.answer = func(req *http.Request, _ []byte) string {
		v := req.Header.Get("Authorization")
		body := "echo " + v
		if _, token, ok := strings.Cut(v, "Basic "); ok {
			raw, _ := base64.StdEncoding.DecodeString(token)
			body += " " + string(raw)
		}
		return "HTTP/1.1 200 OK\r\ncontent-length: " + itoa(len(body)) + "\r\n\r\n" + body
	}
	e := newEnv(t, up, envOptions{roots: c.roots})
	e.send(wire.InjectorConfig{Credentials: []wire.Credential{
		{Slot: keySlot, Kind: wire.CredentialAuthorization, Placeholder: keyPlaceholder,
			Secret: wire.NewSecret([]byte(secretMarker)), Hosts: []string{apiHost, gitHost}, AskHosts: ask},
	}})
	rule := func(id, host string) wire.Rule {
		return wire.Rule{ID: id, Protocol: "http", Host: host, Methods: []string{"GET", "POST"},
			Credential: keySlot, MaxRequestBytes: 1 << 20}
	}
	e.send(wire.Start{Mode: wire.ModeAllowlist, Names: []string{}, Policy: wire.Policy{
		Rules: []wire.Rule{rule(ruleAPI, apiHost), rule(ruleGit, gitHost), rule(ruleOpen, plainHost)}, Deny: []string{},
	}})
	for deadline := time.Now().Add(5 * time.Second); e.srv.st.Load() == nil; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("injector did not start")
		}
	}
	return e
}

func TestAKeyGoesToItsHostsInEveryFormOfTheField(t *testing.T) {
	e := keyEnv(t)
	for _, c := range []struct{ host, rule, sent, want string }{
		{apiHost, ruleAPI, "Bearer " + keyPlaceholder, "Bearer " + secretMarker},
		{apiHost, ruleAPI, "token " + keyPlaceholder, "token " + secretMarker},
		{apiHost, ruleAPI, keyPlaceholder, secretMarker},
		{apiHost, ruleAPI, gitBasic(keyPlaceholder, ""), gitBasic(secretMarker, "")},
		{gitHost, ruleGit, gitBasic("x-access-token", keyPlaceholder), gitBasic("x-access-token", secretMarker)},
	} {
		out := e.do(header("https", c.host, 443, c.rule, keySlot), "GET /r HTTP/1.1\r\nhost: "+c.host+"\r\nauthorization: "+c.sent+"\r\n\r\n")
		if status(t, out) != 200 || !strings.Contains(e.up.got(), "authorization: "+c.want+"\r\n") {
			t.Errorf("%s: status %d, the key did not arrive", c.sent, status(t, out))
		}
	}
	if strings.Contains(e.up.got(), keyPlaceholder) {
		t.Error("the placeholder reached a server")
	}
	e.checkNoSecret(e.stop())
}

func TestARequestWithoutTheKeyGetsNone(t *testing.T) {
	e := keyEnv(t)
	out := e.do(header("https", gitHost, 443, ruleGit, keySlot), "GET /r HTTP/1.1\r\nhost: "+gitHost+"\r\n\r\n")
	if status(t, out) != 200 || strings.Contains(e.up.got(), secretMarker) {
		t.Errorf("answer %q", out)
	}
	e.checkNoSecret(e.stop())
}

func TestAKeyIsRefusedElsewhere(t *testing.T) {
	for name, c := range map[string]struct{ scheme, host, rule, field, value, alert string }{
		"a host the key does not list": {"https", plainHost, ruleOpen, "authorization", "Bearer " + keyPlaceholder, wire.AlertPlaceholderMisuse},
		"another header":               {"https", apiHost, ruleAPI, "x-note", keyPlaceholder, wire.AlertPlaceholderMisuse},
		"another scheme":               {"https", apiHost, ruleAPI, "authorization", "Digest " + keyPlaceholder, wire.AlertPlaceholderMisuse},
		"more than the placeholder":    {"https", apiHost, ruleAPI, "authorization", "Bearer " + keyPlaceholder + "x", wire.AlertPlaceholderMisuse},
		"user and password":            {"https", gitHost, ruleGit, "authorization", gitBasic(keyPlaceholder, keyPlaceholder), wire.AlertPlaceholderMisuse},
		"a real key from the VM":       {"https", gitHost, ruleGit, "authorization", gitBasic("kim", "ghp_real"), wire.AlertForeignCredential},
	} {
		t.Run(name, func(t *testing.T) {
			e := keyEnv(t)
			out := e.do(header(c.scheme, c.host, 443, c.rule, keySlot), "GET /r HTTP/1.1\r\nhost: "+c.host+"\r\n"+c.field+": "+c.value+"\r\n\r\n")
			refused(t, e, out, 403, 0, c.alert)
		})
	}
}
