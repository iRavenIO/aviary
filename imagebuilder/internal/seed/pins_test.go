package seed

import (
	"errors"
	"os"
	"strings"
	"testing"
)

func TestNodePinIsThePlanValue(t *testing.T) {
	p := Pinned()
	if p.Node.Version != "22.23.5" ||
		p.Node.TarballURL != "https://nodejs.org/dist/v22.23.5/node-v22.23.5-linux-arm64.tar.xz" ||
		p.Node.SHA256 != "2babb9eb5264860d540849f4b064a6fbdebcdc323657d9d382ce23d313fd5e09" {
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

// TestClaudeCodeUnpinnedUntilB2 records that Claude Code is not pinned before approval point
// B2, and that the pins then refuse every seed.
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

func TestCodexPinIsThePlanValue(t *testing.T) {
	c := Pinned().Codex
	want := AgentPin{
		Version:    "0.174.0",
		URL:        "https://github.com/openai/codex/releases/download/rust-v0.174.0/codex-aarch64-unknown-linux-musl.tar.gz",
		SHA256:     "0e9d1672dababe7ff0acdb78126d44faefaba7481805e7f1adad6f96e371275f",
		Member:     "codex-aarch64-unknown-linux-musl",
		BinaryPath: "/usr/local/bin/codex",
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
	if err := p.Check(AgentCodex, "0.174.0"); err != nil {
		t.Fatalf("Check(codex, 0.174.0): %v", err)
	}
	for _, v := range []string{"0.174.1", "", "0.174.0 ", ClaudeCodeVersion} {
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
		"Version":    func(c *AgentPin) { c.Version = "" },
		"URL":        func(c *AgentPin) { c.URL = "" },
		"SHA256":     func(c *AgentPin) { c.SHA256 = "" },
		"Member":     func(c *AgentPin) { c.Member = "" },
		"BinaryPath": func(c *AgentPin) { c.BinaryPath = "" },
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
	if p.Chromium.Version != "161.0.8219.4" || p.Chromium.Size != 210960393 || p.ChromeDevtoolsMCP.Version != "1.17.0" {
		t.Errorf("pins %+v %+v", p.Chromium, p.ChromeDevtoolsMCP)
	}
	v := fixtureValues()
	v.Chromium, v.ChromeDevtoolsMCP = p.Chromium, p.ChromeDevtoolsMCP
	if _, err := Render(os.DirFS(templatesDir), v); err != nil {
		t.Fatalf("Render with the browser pins: %v", err)
	}
}
