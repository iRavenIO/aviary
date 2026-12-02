package run

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

var testUser = proto.GuestUser{Name: "agent", Home: "/h"}

func TestCATrustVariablesOnlyWithACA(t *testing.T) {
	without := agentEnvironment(testUser, nil, "", false, false)
	with := agentEnvironment(testUser, nil, "", false, true)
	for _, k := range caVariables {
		if _, ok := without[k]; ok {
			t.Errorf("%s set without a CA", k)
		}
		if with[k] != "/etc/ssl/certs/ca-certificates.crt" {
			t.Errorf("%s = %q with a CA", k, with[k])
		}
	}
	if len(caVariables) != 5 {
		t.Fatalf("%d variables", len(caVariables))
	}
}

func TestHostValueForACAVariableIsOverriddenWithACA(t *testing.T) {
	given := map[string]string{"SSL_CERT_FILE": "/tmp/other.pem", "NODE_EXTRA_CA_CERTS": "/x"}
	env := agentEnvironment(testUser, given, "", false, true)
	if env["SSL_CERT_FILE"] != SystemCABundle || env["NODE_EXTRA_CA_CERTS"] != SystemCABundle {
		t.Fatalf("not overridden: %v", env)
	}
	// Without a CA the host's value passes through as any other variable.
	env = agentEnvironment(testUser, given, "", false, false)
	if env["SSL_CERT_FILE"] != "/tmp/other.pem" {
		t.Fatalf("%v", env)
	}
	if given["SSL_CERT_FILE"] != "/tmp/other.pem" {
		t.Fatal("the host's map was changed")
	}
}

func TestClaudeStateForAnAPIKeyPlaceholder(t *testing.T) {
	ph := "avx_ph_0123456789abcdefghijklmnopqrstuvwxyz"
	f, ok := claudeStateFile(map[string]string{"ANTHROPIC_API_KEY": ph})
	if !ok || f.Path != ".claude.json" || f.Mode != "0600" || !proto.ValidHomeFileMode(f.Mode) {
		t.Fatalf("%+v %v", f, ok)
	}
	var got struct {
		Onboarding bool `json:"hasCompletedOnboarding"`
		Responses  struct {
			Approved []string `json:"approved"`
			Rejected []string `json:"rejected"`
		} `json:"customApiKeyResponses"`
	}
	if err := json.Unmarshal(f.Data, &got); err != nil {
		t.Fatal(err)
	}
	if !got.Onboarding || len(got.Responses.Approved) != 1 || got.Responses.Approved[0] != ph[len(ph)-20:] || len(got.Responses.Rejected) != 0 {
		t.Fatalf("%s", f.Data)
	}
}

func TestClaudeStateForATokenApprovesNoKey(t *testing.T) {
	f, ok := claudeStateFile(map[string]string{"CLAUDE_CODE_OAUTH_TOKEN": "avx_ph_abc"})
	if !ok {
		t.Fatal("no file")
	}
	var got map[string]any
	if err := json.Unmarshal(f.Data, &got); err != nil || got["hasCompletedOnboarding"] != true {
		t.Fatalf("%s %v", f.Data, err)
	}
	if a := got["customApiKeyResponses"].(map[string]any)["approved"].([]any); len(a) != 0 {
		t.Fatalf("approved %v", a)
	}
}

func TestNoClaudeStateWithoutAPlaceholder(t *testing.T) {
	if _, ok := claudeStateFile(map[string]string{"A": "1"}); ok {
		t.Fatal("file made")
	}
	m := testConfigure("/h")
	if got := homeFilesFor(m); len(got) != 0 {
		t.Fatalf("%v", got)
	}
}

func TestHostFileAtTheSamePathIsKept(t *testing.T) {
	m := testConfigure("/h")
	m.Environment = map[string]string{"ANTHROPIC_API_KEY": "avx_ph_x"}
	m.HomeFiles = []proto.HomeFile{{Path: ".claude.json", Mode: "0600", Data: []byte("host")}}
	got := homeFilesFor(m)
	if len(got) != 1 || string(got[0].Data) != "host" {
		t.Fatalf("%v", got)
	}
	if len(m.HomeFiles) != 1 {
		t.Fatal("the message was changed")
	}
}

func TestConfigureWritesClaudeStateForTheRunUser(t *testing.T) {
	e := newEnv(t, nil)
	e.configure(func(m *proto.ConfigureRun) {
		m.Environment = map[string]string{"ANTHROPIC_API_KEY": "avx_ph_secretless"}
	}, "/bin/true")
	full := filepath.Join(e.home, ".claude.json")
	st, err := os.Stat(full)
	if err != nil {
		t.Fatal(err)
	}
	if st.Mode().Perm() != 0o600 {
		t.Fatalf("mode %v", st.Mode().Perm())
	}
}

func TestAgentGetsCAVariablesOnlyWhenConfiguredWithACA(t *testing.T) {
	for _, ca := range []string{"", "pem"} {
		e := newEnv(t, nil)
		e.configure(func(m *proto.ConfigureRun) { m.CACertificate = ca }, "/usr/bin/env")
		h := e.connect()
		if err := e.r.Start(pipes()); err != nil {
			t.Fatal(err)
		}
		data, _, _ := dataOf(h.collect())
		has := containsLine(data, "GIT_SSL_CAINFO="+SystemCABundle)
		if has != (ca != "") {
			t.Fatalf("ca %q: GIT_SSL_CAINFO present %v\n%s", ca, has, data)
		}
	}
}

func containsLine(text, line string) bool {
	for _, l := range splitLines(text) {
		if l == line {
			return true
		}
	}
	return false
}

func splitLines(s string) []string {
	var out []string
	start := 0
	for i := 0; i < len(s); i++ {
		if s[i] == '\n' {
			out = append(out, s[start:i])
			start = i + 1
		}
	}
	return append(out, s[start:])
}
