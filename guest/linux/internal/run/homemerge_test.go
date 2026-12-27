package run

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestMergeClaudeJSONKeepsOtherKeys(t *testing.T) {
	old := []byte(`{"hasCompletedOnboarding":true,"mcpServers":{"mine":{"command":"x"}}}`)
	add := []byte(`{"mcpServers":{"aviary-browser":{"command":"chrome-devtools-mcp"}}}`)
	out, err := ruleFor(seedRules(), ".claude.json").OnDisk(old, add)
	if err != nil {
		t.Fatal(err)
	}
	again, err := ruleFor(seedRules(), ".claude.json").OnDisk(out, add)
	if err != nil || string(again) != string(out) {
		t.Fatalf("second merge differs: %v", err)
	}
	var m map[string]json.RawMessage
	if err := json.Unmarshal(out, &m); err != nil {
		t.Fatal(err)
	}
	if string(m["hasCompletedOnboarding"]) != "true" {
		t.Fatal("key lost")
	}
	var s map[string]json.RawMessage
	_ = json.Unmarshal(m["mcpServers"], &s)
	if len(s) != 2 {
		t.Fatalf("servers: %v", s)
	}
}

func TestMergeClaudeJSONRefusesNonObject(t *testing.T) {
	if _, err := ruleFor(seedRules(), ".claude.json").OnDisk([]byte("nope"), []byte(`{}`)); err == nil {
		t.Fatal("want error")
	}
}

func TestMergeBlock(t *testing.T) {
	add := []byte(blockStart + "\nv1\n" + blockEnd + "\n")
	out := joinBlock(t, []byte("my notes"), add)
	if !strings.HasPrefix(string(out), "my notes\n") || !strings.Contains(string(out), "v1") {
		t.Fatalf("add: %q", out)
	}
	add2 := []byte(blockStart + "\nv2\n" + blockEnd + "\n")
	out = joinBlock(t, out, add2)
	if strings.Contains(string(out), "v1") || strings.Count(string(out), blockStart) != 1 ||
		!strings.Contains(string(out), "my notes") {
		t.Fatalf("replace: %q", out)
	}
	if got := joinBlock(t, out, add2); string(got) != string(out) {
		t.Fatalf("not idempotent: %q", got)
	}
}

const (
	blockStart = "<!-- aviary-browser -->"
	blockEnd   = "<!-- /aviary-browser -->"
)

func joinBlock(t *testing.T, old, add []byte) []byte {
	t.Helper()
	out, err := ruleFor(seedRules(), ".claude/CLAUDE.md").OnDisk(old, add)
	if err != nil {
		t.Fatal(err)
	}
	return out
}
