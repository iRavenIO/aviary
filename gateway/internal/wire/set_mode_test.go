package wire

import (
	"strings"
	"testing"
)

func TestSetModeRefusals(t *testing.T) {
	rule := `{"id":"a","protocol":"http","host":"a.example","maxRequestBytes":1}`
	bad := map[string]string{
		"unknown value":       `{"mode":"closed","agentRules":[]}`,
		"empty":               `{"mode":"","agentRules":[]}`,
		"upper case":          `{"mode":"Open","agentRules":[]}`,
		"missing mode":        `{"agentRules":[]}`,
		"missing agentRules":  `{"mode":"open"}`,
		"null agentRules":     `{"mode":"open","agentRules":null}`,
		"agentRules not list": `{"mode":"open","agentRules":{}}`,
		"extra field":         `{"mode":"open","agentRules":[],"force":true}`,
		"duplicate key":       `{"mode":"open","mode":"open","agentRules":[]}`,
		"number":              `{"mode":1,"agentRules":[]}`,
		"null":                `{"mode":null,"agentRules":[]}`,
		"array":               `["open"]`,
		"duplicate rule id":   `{"mode":"open","agentRules":[` + rule + `,` + rule + `]}`,
		"invalid rule":        `{"mode":"open","agentRules":[{"id":"Bad Id","protocol":"http","host":"a.example","maxRequestBytes":1}]}`,
		"rule with extra":     `{"mode":"open","agentRules":[{"id":"a","protocol":"http","host":"a.example","maxRequestBytes":1,"x":1}]}`,
	}
	for name, body := range bad {
		if _, err := DecodeControl(frameOf("set-mode", body)); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	if _, err := Encode(SetMode{Mode: "closed"}); err == nil {
		t.Error("encoded a bad mode")
	}
	for _, mode := range []string{ModeAllowlist, ModeOpen} {
		m, err := DecodeControl(frameOf("set-mode", `{"mode":"`+mode+`","agentRules":[]}`))
		if err != nil || m.(SetMode).Mode != mode {
			t.Fatalf("%s: %v %v", mode, m, err)
		}
	}
	if _, err := Encode(SetMode{Mode: ModeOpen, AgentRules: []Rule{{ID: "a b"}}}); err == nil {
		t.Error("encoded a bad rule")
	}
	if p, err := Encode(SetMode{Mode: ModeOpen}); err != nil || !strings.Contains(string(p), `"agentRules":[]`) {
		t.Errorf("an empty list is not sent as []: %s %v", p, err)
	}
	// A control message only: the record channel refuses it.
	if _, err := DecodeRecord(frameOf("set-mode", `{"mode":"open","agentRules":[]}`)); err == nil {
		t.Error("set-mode accepted on the record channel")
	}
	if ChannelOf(TypeSetMode) != ControlChannel {
		t.Error("set-mode is not a control message")
	}
}
