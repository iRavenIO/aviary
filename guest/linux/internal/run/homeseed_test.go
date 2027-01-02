package run

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/guest/linux/internal/agentform"
	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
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

// seedForm is the form of the agent that has seeds, as the daemon sends it.
func seedForm() []byte {
	data, err := os.ReadFile("../../../../tests/fixtures/agent-form/claude-code.json")
	if err != nil {
		panic(err)
	}
	return data
}

func seedRules() []agentform.HomeFile {
	rules, err := homeRules(seedForm())
	if err != nil || len(rules) == 0 {
		panic(fmt.Sprint("the form has no home files: ", err))
	}
	return rules
}

func stateSeed(t *testing.T, environment map[string]string) (proto.HomeFile, bool) {
	t.Helper()
	files := homeFilesFor(proto.ConfigureRun{Environment: environment}, seedRules())
	if len(files) != 1 {
		return proto.HomeFile{}, false
	}
	return files[0], true
}

// An agent with no form, or one with no entry for a file, gets the host's files as they are.
func TestNoRuleNoSeedAndNoMerge(t *testing.T) {
	m := q10Config("/w", "claude", "--dangerously-skip-permissions")
	m.HomeFiles = []proto.HomeFile{{Path: "a.json", Mode: "0600", Data: []byte(`{"b":1}`)}}
	rules, err := homeRules(nil)
	if err != nil {
		t.Fatal(err)
	}
	files := homeFilesFor(m, rules)
	if len(files) != 1 {
		t.Fatal(files)
	}
	home := t.TempDir()
	if err := os.WriteFile(filepath.Join(home, "a.json"), []byte(`{"old":1}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := writeHome(home, files...); err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(filepath.Join(home, "a.json")); string(got) != `{"b":1}` {
		t.Errorf("%s", got)
	}
}

func TestClaudeStateForAnAPIKeyPlaceholder(t *testing.T) {
	ph := "avx_ph_0123456789abcdefghijklmnopqrstuvwxyz"
	f, ok := stateSeed(t, map[string]string{"ANTHROPIC_API_KEY": ph})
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
	f, ok := stateSeed(t, map[string]string{"CLAUDE_CODE_OAUTH_TOKEN": "avx_ph_abc"})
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
	if _, ok := stateSeed(t, map[string]string{"A": "1"}); ok {
		t.Fatal("file made")
	}
	m := testConfigure("/h")
	m.AgentForm = seedForm()
	if got := homeFilesFor(m, seedRules()); len(got) != 0 {
		t.Fatalf("%v", got)
	}
}

func TestHostFileAtTheSamePathIsKept(t *testing.T) {
	m := testConfigure("/h")
	m.AgentForm = seedForm()
	m.Environment = map[string]string{"ANTHROPIC_API_KEY": "avx_ph_x"}
	m.HomeFiles = []proto.HomeFile{{Path: ".claude.json", Mode: "0600", Data: []byte("host")}}
	got := homeFilesFor(m, seedRules())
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
		m.AgentForm = seedForm()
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

// A Desktop run holds the host's mcpServers entry and the guest's own setup keys
// in one file. Without the merge in homeFilesFor the seed was dropped.
func TestHostFileAndPlaceholderSeedLandTogether(t *testing.T) {
	m := testConfigure("/h")
	m.AgentForm = seedForm()
	m.Environment = map[string]string{"ANTHROPIC_API_KEY": "avx_ph_abcdefghijklmnopqrstuvwxyz"}
	m.HomeFiles = []proto.HomeFile{{
		Path: ".claude.json", Mode: "0644",
		Data: []byte(`{"mcpServers":{"aviary-browser":{"command":"x"}}}`),
	}}
	got := homeFilesFor(m, seedRules())
	if len(got) != 1 || got[0].Mode != "0600" {
		t.Fatalf("%v", got)
	}
	var doc map[string]any
	if err := json.Unmarshal(got[0].Data, &doc); err != nil {
		t.Fatal(err)
	}
	if doc["hasCompletedOnboarding"] != true {
		t.Fatalf("setup keys lost: %s", got[0].Data)
	}
	if _, ok := doc["mcpServers"].(map[string]any)["aviary-browser"]; !ok {
		t.Fatalf("server lost: %s", got[0].Data)
	}
	if !strings.Contains(string(got[0].Data), "customApiKeyResponses") {
		t.Fatalf("approved key lost: %s", got[0].Data)
	}
	if string(m.HomeFiles[0].Data) != `{"mcpServers":{"aviary-browser":{"command":"x"}}}` {
		t.Fatal("the message was changed")
	}
}

func q10Config(folder string, argv ...string) proto.ConfigureRun {
	m := testConfigure("/h")
	m.AgentForm = seedForm()
	m.Environment = map[string]string{"CLAUDE_CODE_OAUTH_TOKEN": "avx_ph_abc"}
	m.WorkingFolder = folder
	m.Argv = argv
	return m
}

func q10File(t *testing.T, files []proto.HomeFile, path string) map[string]any {
	t.Helper()
	for _, f := range files {
		if f.Path == path {
			var doc map[string]any
			if err := json.Unmarshal(f.Data, &doc); err != nil {
				t.Fatalf("%s: %v", f.Data, err)
			}
			if f.Mode != "0600" {
				t.Fatalf("mode %s", f.Mode)
			}
			return doc
		}
	}
	return nil
}

func q10Trusted(t *testing.T, doc map[string]any, folder string) any {
	t.Helper()
	p, _ := doc["projects"].(map[string]any)
	e, _ := p[folder].(map[string]any)
	return e["hasTrustDialogAccepted"]
}

func TestQ10TrustForTheStartFolder(t *testing.T) {
	for _, folder := range []string{"/mnt/aviary/workspace", "/Users/p/Sites/proj"} { // normal run, Direct mount run
		doc := q10File(t, homeFilesFor(q10Config(folder, "claude"), seedRules()), ".claude.json")
		if q10Trusted(t, doc, folder) != true {
			t.Fatalf("%s: %v", folder, doc)
		}
	}
}

func TestQ10BypassKeyOnlyWithTheFlag(t *testing.T) {
	with := homeFilesFor(q10Config("/w", "claude", "--dangerously-skip-permissions"), seedRules())
	if q10File(t, with, ".claude/settings.json")["skipDangerousModePermissionPrompt"] != true {
		t.Fatalf("%v", with)
	}
	if q10File(t, homeFilesFor(q10Config("/w", "claude"), seedRules()), ".claude/settings.json") != nil {
		t.Fatal("settings written without the flag")
	}
}

func TestQ10HostFalseWinsAndOthersStay(t *testing.T) {
	m := q10Config("/w", "claude")
	m.HomeFiles = []proto.HomeFile{{Path: ".claude.json", Mode: "0600", Data: []byte(
		`{"projects":{"/w":{"hasTrustDialogAccepted":false,"x":1},"/o":{"y":2}},"k":3}`)}}
	doc := q10File(t, homeFilesFor(m, seedRules()), ".claude.json")
	if q10Trusted(t, doc, "/w") != false || doc["k"] != float64(3) || doc["hasCompletedOnboarding"] != true {
		t.Fatalf("%v", doc)
	}
	p := doc["projects"].(map[string]any)
	if p["/w"].(map[string]any)["x"] != float64(1) || p["/o"].(map[string]any)["y"] != float64(2) {
		t.Fatalf("%v", p)
	}
}

func TestQ10MergeOnDiskKeepsPersonsFalseAndProjects(t *testing.T) {
	old := []byte(`{"projects":{"/w":{"hasTrustDialogAccepted":false,"x":1},"/o":{"y":2}}}`)
	add := []byte(`{"projects":{"/w":{"hasTrustDialogAccepted":true},"/n":{"hasTrustDialogAccepted":true}}}`)
	out, err := ruleFor(seedRules(), ".claude.json").OnDisk(old, add)
	if err != nil {
		t.Fatal(err)
	}
	var doc map[string]any
	if err := json.Unmarshal(out, &doc); err != nil {
		t.Fatal(err)
	}
	p := doc["projects"].(map[string]any)
	if q10Trusted(t, doc, "/w") != false || q10Trusted(t, doc, "/n") != true ||
		p["/w"].(map[string]any)["x"] != float64(1) || p["/o"].(map[string]any)["y"] != float64(2) {
		t.Fatalf("%s", out)
	}
}

func TestQ10SettingsPersonsValueWinsAndNonObjectIsLeft(t *testing.T) {
	out, err := ruleFor(seedRules(), ".claude/settings.json").OnDisk([]byte(`{"skipDangerousModePermissionPrompt":false,"a":1}`),
		[]byte(`{"skipDangerousModePermissionPrompt":true,"b":2}`))
	if err != nil {
		t.Fatal(err)
	}
	var doc map[string]any
	_ = json.Unmarshal(out, &doc)
	if doc["skipDangerousModePermissionPrompt"] != false || doc["a"] != float64(1) || doc["b"] != float64(2) {
		t.Fatalf("%s", out)
	}
	if _, err := ruleFor(seedRules(), ".claude/settings.json").OnDisk([]byte(`[1]`), []byte(`{}`)); err == nil {
		t.Fatal("array merged")
	}
	m := q10Config("/w", "claude", "--dangerously-skip-permissions")
	m.HomeFiles = []proto.HomeFile{{Path: ".claude/settings.json", Mode: "0600", Data: []byte("[1]")}}
	for _, f := range homeFilesFor(m, seedRules()) {
		if f.Path == ".claude/settings.json" && string(f.Data) != "[1]" {
			t.Fatalf("%s", f.Data)
		}
	}
}

func TestQ10SettingsFileOnDiskIsMergedNotReplaced(t *testing.T) {
	e := newEnv(t, nil)
	dir := filepath.Join(e.home, ".claude")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	full := filepath.Join(dir, "settings.json")
	if err := os.WriteFile(full, []byte(`{"theme":"dark"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	e.configure(func(m *proto.ConfigureRun) {
		m.AgentForm = seedForm()
		m.Environment = map[string]string{"CLAUDE_CODE_OAUTH_TOKEN": "avx_ph_x"}
		m.Argv = []string{"/bin/true", "--dangerously-skip-permissions"}
	}, "/bin/true")
	b, err := os.ReadFile(full)
	if err != nil || !strings.Contains(string(b), "theme") || !strings.Contains(string(b), "skipDangerousModePermissionPrompt") {
		t.Fatalf("%s %v", b, err)
	}
}

// A host that says nothing of the agent would leave its hooks off: the run is refused before the
// agent starts.
func TestARunWithNoFormIsRefused(t *testing.T) {
	e := newEnv(t, func(c *Config) { c.AgentForm = filepath.Join(t.TempDir(), "form.json") })
	m := testConfigure(e.home)
	m.MountPath, m.WorkingFolder, m.Argv = e.root, e.root, []string{"/bin/true"}
	if err := e.r.Configure(m); !errors.Is(err, agentform.ErrNone) {
		t.Fatal(err)
	}
}

// A run on a cluster has no message of a Mac: the seed comes from the form and the environment alone, and a file of the
// person stays.
func TestSeedHome(t *testing.T) {
	home := t.TempDir()
	form := `{"home":[{"path":".one/a.json","join":"jsonAdds","seed":"{\"ready\":true,\"end\":\"{tail:KEY}\",\"at\":{\"{folder}\":1}}","ifVariables":["KEY"]}]}`
	if err := os.Mkdir(filepath.Join(home, ".one"), 0o700); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(home, ".one", "a.json")
	if err := os.WriteFile(file, []byte(`{"ready":false,"own":1}`), 0o600); err != nil {
		t.Fatal(err)
	}
	seed := func(env ...string) map[string]any {
		t.Helper()
		if err := SeedHome(home, os.Getuid(), os.Getgid(), env, "/workspace", []string{"one"}, []byte(form)); err != nil {
			t.Fatal(err)
		}
		b, err := os.ReadFile(file)
		if err != nil {
			t.Fatal(err)
		}
		var got map[string]any
		if err := json.Unmarshal(b, &got); err != nil {
			t.Fatal(err)
		}
		return got
	}
	if got := seed("OTHER=1"); got["at"] != nil {
		t.Errorf("without its variable: %v", got)
	}
	if got := seed("KEY=0123456789012345678901234567890123456789"); got["ready"] != false || got["own"] != 1.0 || got["end"] == nil || got["at"].(map[string]any)["/workspace"] != 1.0 {
		t.Errorf("%v", got)
	}
	for name, bad := range map[string]string{"no JSON": "x", "a way out": `{"home":[{"path":"../a","join":"json"}]}`, "an unknown key": `{"more":1}`} {
		if err := SeedHome(home, os.Getuid(), os.Getgid(), nil, "/workspace", []string{"one"}, []byte(bad)); err == nil {
			t.Errorf("%s was taken", name)
		}
	}
}
