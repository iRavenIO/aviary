package wire

import (
	"bytes"
	"os"
	"strings"
	"testing"
)

// startBypassFixture is shared with the Swift side
// (daemon/aviaryd/Gateway/Tests/AviaryGatewayTests/BypassWireTests.swift).
const startBypassFixture = "../../../tests/fixtures/gateway/start-bypass.json"

func TestStartBypassFixture(t *testing.T) {
	want, err := os.ReadFile(startBypassFixture)
	if err != nil {
		t.Fatal(err)
	}
	m, err := DecodeControl(want)
	if err != nil {
		t.Fatal(err)
	}
	s := m.(Start)
	if len(s.Policy.Bypass) != 2 || s.Policy.Bypass[0] != "*.bank.example" || s.Policy.Bypass[1] != "pinned.example" {
		t.Fatalf("%+v", s)
	}
	got, err := Encode(s)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, want) {
		t.Fatalf("encode differs:\n%s\n%s", got, want)
	}
}

// The bypass list is required, bounded and holds host patterns only.
func TestStartBypassRefusals(t *testing.T) {
	frame := func(bypass string) []byte {
		s := `{"version":1,"type":"start","body":{"mode":"open","names":[],"policy":{"rules":[],"deny":[],"allowPrivate":[]`
		if bypass != "" {
			s += `,"bypass":` + bypass
		}
		return []byte(s + `}}}`)
	}
	if _, err := DecodeControl(frame(`[]`)); err != nil {
		t.Fatalf("empty list refused: %v", err)
	}
	many := `["` + strings.Repeat(`a.example","`, MaxBypassEntries) + `a.example"]`
	for name, b := range map[string]string{
		"missing":   "",
		"null":      `null`,
		"address":   `["93.184.216.34"]`,
		"url":       `["https://bank.example"]`,
		"with port": `["bank.example:443"]`,
		"bare star": `["*"]`,
		"inner *":   `["a.*.example"]`,
		"empty":     `[""]`,
		"too many":  many,
	} {
		if _, err := DecodeControl(frame(b)); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

// A bypass pattern with a base of one label is refused; allow
// and deny still accept it.
func TestStartBypassRefusesASingleLabelBase(t *testing.T) {
	start := func(rules, deny, bypass string) []byte {
		return []byte(`{"version":1,"type":"start","body":{"mode":"open","names":[],"policy":{"rules":` + rules +
			`,"deny":` + deny + `,"allowPrivate":[],"bypass":` + bypass + `}}}`)
	}
	for _, b := range []string{`["*.com"]`, `["*.io"]`, `["*.com."]`} {
		if _, err := DecodeControl(start(`[]`, `[]`, b)); err == nil {
			t.Errorf("%s accepted", b)
		}
	}
	for _, b := range []string{`["*.example.com"]`, `["intranet"]`, `["*.github.io"]`} {
		if _, err := DecodeControl(start(`[]`, `[]`, b)); err != nil {
			t.Errorf("%s refused: %v", b, err)
		}
	}
	rule := `[{"id":"r1","protocol":"http","host":"*.com","maxRequestBytes":1048576}]`
	if _, err := DecodeControl(start(rule, `["*.com"]`, `[]`)); err != nil {
		t.Errorf("allow and deny of *.com refused: %v", err)
	}
}

// A start frame whose rule carries a credential or a limit
// for a host the bypass list may match is refused by the helper itself.
func TestStartRefusesALimitedRuleForABypassHost(t *testing.T) {
	start := func(rule string) []byte {
		return []byte(`{"version":1,"type":"start","body":{"mode":"allowlist","names":[],"policy":{"rules":[` + rule +
			`],"deny":[],"allowPrivate":[],"bypass":["*.bank.example","pinned.example"]}}}`)
	}
	const head = `{"id":"r1","protocol":"http","host":"api.bank.example","maxRequestBytes":`
	for name, r := range map[string]string{
		"methods":    head + `1048576,"methods":["GET"]}`,
		"paths":      head + `1048576,"paths":["/repos/x/*"]}`,
		"body":       head + `10}`,
		"websocket":  head + `1048576,"websocket":true}`,
		"schema":     head + `1048576,"schema":"s1"}`,
		"credential": head + `1048576,"credential":"bank"}`,
		"wildcard":   `{"id":"r1","protocol":"http","host":"*.example","maxRequestBytes":1048576,"methods":["GET"]}`,
		"exact":      `{"id":"r1","protocol":"http","host":"pinned.example","maxRequestBytes":1048576,"paths":["/a"]}`,
	} {
		_, err := DecodeControl(start(r))
		if err == nil {
			t.Errorf("%s: accepted", name)
			continue
		}
		if !strings.Contains(err.Error(), "bank.example") && !strings.Contains(err.Error(), "pinned.example") {
			t.Errorf("%s: message names no host: %v", name, err)
		}
	}
	for name, r := range map[string]string{
		"host-wide":  head + `1048576}`,
		"other host": `{"id":"r1","protocol":"http","host":"bank.example","maxRequestBytes":10,"methods":["GET"]}`,
	} {
		if _, err := DecodeControl(start(r)); err != nil {
			t.Errorf("%s: refused: %v", name, err)
		}
	}
}

func TestHostPatternsOverlap(t *testing.T) {
	for _, p := range [][2]string{
		{"a.example", "a.example"}, {"A.Example.", "a.example"}, {"x.a.example", "*.a.example"},
		{"*.a.example", "*.example"}, {"*.example", "*.example"},
	} {
		if !HostPatternsOverlap(p[0], p[1]) || !HostPatternsOverlap(p[1], p[0]) {
			t.Errorf("%v: no overlap", p)
		}
	}
	for _, p := range [][2]string{
		{"a.example", "b.example"}, {"example", "*.example"}, {"*.a.example", "*.b.example"},
		{"xa.example", "*.a.example"},
	} {
		if HostPatternsOverlap(p[0], p[1]) || HostPatternsOverlap(p[1], p[0]) {
			t.Errorf("%v: overlap", p)
		}
	}
}

// A model gateway gets a key, so its rule is for one host and for calls that are checked.
func TestTheRuleOfAModelGateway(t *testing.T) {
	good := Rule{ID: "m", Protocol: "http", Host: "models.example.com", Methods: []string{"POST"}, Paths: []string{"/huginn/v1/messages"},
		Credential: "anthropic", Schema: "anthropic-messages", MaxRequestBytes: 5,
		ModelGateway: ModelGateway{For: "api.anthropic.com", Base: "/huginn", Run: "run_01", Ceiling: 7}}
	if err := good.Validate(); err != nil {
		t.Fatal(err)
	}
	for name, change := range map[string]func(r *Rule){
		"every host":            func(r *Rule) { r.Host = "*.example.com" },
		"no schema":             func(r *Rule) { r.Schema = "" },
		"every path":            func(r *Rule) { r.Paths = nil },
		"another path":          func(r *Rule) { r.Paths = []string{"/v1/messages"} },
		"no provider":           func(r *Rule) { r.ModelGateway.For = "" },
		"a base with dots":      func(r *Rule) { r.ModelGateway.Base = "/huginn/*" },
		"a base with end":       func(r *Rule) { r.ModelGateway.Base = "/" },
		"no run":                func(r *Rule) { r.ModelGateway.Run = "" },
		"a run with a new line": func(r *Rule) { r.ModelGateway.Run = "a\r\nb" },
		"a negative ceiling":    func(r *Rule) { r.ModelGateway.Ceiling = -1 },
	} {
		r := good
		change(&r)
		if r.Validate() == nil {
			t.Errorf("%s is taken", name)
		}
	}
}
