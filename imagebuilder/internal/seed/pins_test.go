package seed

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// TestPinsFileHoldsThePins is work plan T.4: the daemon reads the pins from templates/pins.json
// for the image key, so a change of pins.go alone must change that file.
func TestPinsFileHoldsThePins(t *testing.T) {
	want, err := Pinned().Document()
	if err != nil {
		t.Fatal(err)
	}
	p := filepath.Join(templatesDir, PinsFile)
	if *update {
		if err := os.WriteFile(p, want, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	got, err := os.ReadFile(p)
	if err != nil {
		t.Fatalf("read %s (run go test ./internal/seed -update to write it): %v", p, err)
	}
	if !bytes.Equal(got, want) {
		t.Errorf("%s differs from pins.go; run go test ./internal/seed -update", p)
	}
}

// TestEveryPinIsInTheDocument changes one SHA-256 at a time: each changes the document.
func TestEveryPinIsInTheDocument(t *testing.T) {
	before, err := Pinned().Document()
	if err != nil {
		t.Fatal(err)
	}
	for name, change := range map[string]func(*Pins){
		"node":       func(p *Pins) { p.Node.SHA256 = "x" },
		"claude":     func(p *Pins) { p.ClaudeCode.BinarySHA256 = "x" },
		"codex":      func(p *Pins) { p.Codex.SHA256 = "x" },
		"codex host": func(p *Pins) { p.Codex.Host.SHA256 = "x" },
		"chromium":   func(p *Pins) { p.Chromium.SHA256 = "x" },
		"devtools":   func(p *Pins) { p.ChromeDevtoolsMCP.SHA256 = "x" },
	} {
		p := Pinned()
		change(&p)
		after, err := p.Document()
		if err != nil {
			t.Fatal(err)
		}
		if bytes.Equal(before, after) {
			t.Errorf("a new SHA-256 of %s does not change the document", name)
		}
	}
}

func TestNodePinIsOfOneRelease(t *testing.T) {
	p := Pinned()
	n := p.Node.Version
	if p.Node.TarballURL != "https://nodejs.org/dist/v"+n+"/node-v"+n+"-linux-arm64.tar.xz" ||
		!sha256Pattern.MatchString(p.Node.SHA256) {
		t.Fatalf("Node pin %+v", p.Node)
	}
	// The pinned Node.js passes the seed's own checks.
	v := fixtureValues()
	v.Node = p.Node
	if _, err := Render(os.DirFS(templatesDir), v); err != nil {
		t.Fatalf("Render with the pinned Node.js: %v", err)
	}
}

func TestClaudeCodeBinaryURL(t *testing.T) {
	got := ClaudeCodeBinaryURL("2.1.3")
	if got != "https://downloads.claude.ai/claude-code-releases/2.1.3/linux-arm64/claude" {
		t.Fatalf("got %q", got)
	}
	v := fixtureValues()
	v.ClaudeCode = ClaudeCode{Version: "2.1.3", BinaryURL: got, BinarySHA256: strings.Repeat("0", 64)}
	if _, err := Render(os.DirFS(templatesDir), v); err != nil {
		t.Fatalf("Render with a product address: %v", err)
	}
}

// TestClaudeCodeUnpinnedUntilB2 records that without a pin for Claude Code the pins refuse
// every seed.
func TestClaudeCodeUnpinnedUntilB2(t *testing.T) {
	p := Pinned()
	if ClaudeCodeVersion == "" || ClaudeCodeSHA256 == "" {
		if ClaudeCodeVersion != "" || ClaudeCodeSHA256 != "" {
			t.Fatal("only one of the Claude Code version and SHA-256 is pinned")
		}
		if p.ClaudeCode.BinaryURL != "" {
			t.Errorf("an address without a version: %q", p.ClaudeCode.BinaryURL)
		}
		for _, v := range []string{"", "<pinned>", "1.2.3"} {
			if err := p.Check(AgentClaudeCode, v); !errors.Is(err, ErrClaudeCodeUnpinned) {
				t.Errorf("Check(%q) = %v, want ErrClaudeCodeUnpinned", v, err)
			}
		}
		return
	}
	if p.ClaudeCode.BinaryURL != ClaudeCodeBinaryURL(ClaudeCodeVersion) {
		t.Errorf("address %q", p.ClaudeCode.BinaryURL)
	}
	if err := p.Check(AgentClaudeCode, ClaudeCodeVersion); err != nil {
		t.Errorf("Check of the pin: %v", err)
	}
	v := fixtureValues()
	v.ClaudeCode = p.ClaudeCode
	if _, err := Render(os.DirFS(templatesDir), v); err != nil {
		t.Errorf("Render with the pin: %v", err)
	}
}

func TestCheckRefusesAnotherAgentVersion(t *testing.T) {
	p := Pins{Node: Pinned().Node, ClaudeCode: fixtureValues().ClaudeCode}
	if err := p.Check(AgentClaudeCode, "0.0.1"); err != nil {
		t.Fatalf("Check of the pinned version: %v", err)
	}
	for _, v := range []string{"0.0.2", "", "<pinned>", "0.0.1 "} {
		if err := p.Check(AgentClaudeCode, v); !errors.Is(err, ErrAgentVersion) {
			t.Errorf("Check(%q) = %v, want ErrAgentVersion", v, err)
		}
	}
	p.ClaudeCode.BinarySHA256 = ""
	if err := p.Check(AgentClaudeCode, "0.0.1"); !errors.Is(err, ErrClaudeCodeUnpinned) {
		t.Errorf("no SHA-256: %v", err)
	}
}

func TestCodexPinIsOfOneRelease(t *testing.T) {
	c := Pinned().Codex
	release := "https://github.com/openai/codex/releases/download/rust-v" + CodexVersion
	want := AgentPin{
		Version:    CodexVersion,
		URL:        release + "/codex-aarch64-unknown-linux-musl.tar.gz",
		SHA256:     CodexSHA256,
		Member:     "codex-aarch64-unknown-linux-musl",
		BinaryPath: "/usr/local/bin/codex",
		Host: AgentFile{
			URL:        release + "/codex-code-mode-host-aarch64-unknown-linux-musl.tar.gz",
			SHA256:     CodexHostSHA256,
			Member:     "codex-code-mode-host-aarch64-unknown-linux-musl",
			BinaryPath: "/usr/local/bin/codex-code-mode-host",
		},
	}
	if c != want {
		t.Fatalf("Codex pin %+v", c)
	}
	// The pinned Codex passes the seed's own checks.
	v := codexValues()
	v.Codex = c
	if _, err := Render(os.DirFS(templatesDir), v); err != nil {
		t.Fatalf("Render with the pinned Codex: %v", err)
	}
}

func TestCheckByAgent(t *testing.T) {
	p := Pinned()
	if err := p.Check(AgentCodex, CodexVersion); err != nil {
		t.Fatalf("Check(codex, %s): %v", CodexVersion, err)
	}
	for _, v := range []string{CodexVersion + "1", "", CodexVersion + " ", ClaudeCodeVersion} {
		if err := p.Check(AgentCodex, v); !errors.Is(err, ErrAgentVersion) {
			t.Errorf("Check(codex, %q) = %v, want ErrAgentVersion", v, err)
		}
	}
	// The Codex version does not open the Claude Code pin.
	if err := p.Check(AgentClaudeCode, CodexVersion); !errors.Is(err, ErrAgentVersion) {
		t.Errorf("Check(claude-code, codex version) = %v", err)
	}
	for _, id := range []string{"", "droid", "Codex", "codex ", "claude"} {
		if err := p.Check(id, CodexVersion); !errors.Is(err, ErrUnknownAgent) {
			t.Errorf("Check(%q) = %v, want ErrUnknownAgent", id, err)
		}
	}
	for name, unset := range map[string]func(*AgentPin){
		"Version":     func(c *AgentPin) { c.Version = "" },
		"URL":         func(c *AgentPin) { c.URL = "" },
		"SHA256":      func(c *AgentPin) { c.SHA256 = "" },
		"Member":      func(c *AgentPin) { c.Member = "" },
		"BinaryPath":  func(c *AgentPin) { c.BinaryPath = "" },
		"Host":        func(c *AgentPin) { c.Host = AgentFile{} },
		"Host.SHA256": func(c *AgentPin) { c.Host.SHA256 = "" },
	} {
		q := Pinned()
		unset(&q.Codex)
		if err := q.Check(AgentCodex, CodexVersion); !errors.Is(err, ErrCodexUnpinned) {
			t.Errorf("no %s: %v", name, err)
		}
	}
}

func TestBrowserPins(t *testing.T) {
	p := Pinned()
	if !strings.HasPrefix(p.Chromium.URL, "https://storage.googleapis.com/chrome-for-testing-public/"+p.Chromium.Version+"/linux-arm64/") ||
		!strings.Contains(p.Chromium.URL, "arm64") {
		t.Errorf("Chromium URL %q", p.Chromium.URL)
	}
	if !strings.HasPrefix(p.ChromeDevtoolsMCP.URL, "https://registry.npmjs.org/chrome-devtools-mcp/") ||
		!strings.HasSuffix(p.ChromeDevtoolsMCP.URL, "-"+p.ChromeDevtoolsMCP.Version+".tgz") {
		t.Errorf("MCP URL %q", p.ChromeDevtoolsMCP.URL)
	}
	for name, s := range map[string]string{"Chromium": p.Chromium.SHA256, "MCP": p.ChromeDevtoolsMCP.SHA256} {
		if !sha256Pattern.MatchString(s) {
			t.Errorf("%s SHA-256 %q", name, s)
		}
	}
	if p.Chromium.Size < 100<<20 || p.Chromium.Size > 1<<30 {
		t.Errorf("Chromium size %d", p.Chromium.Size)
	}
	v := fixtureValues()
	v.Chromium, v.ChromeDevtoolsMCP = p.Chromium, p.ChromeDevtoolsMCP
	if _, err := Render(os.DirFS(templatesDir), v); err != nil {
		t.Fatalf("Render with the browser pins: %v", err)
	}
}
