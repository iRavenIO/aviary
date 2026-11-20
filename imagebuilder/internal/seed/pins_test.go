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
			if err := p.Check(v); !errors.Is(err, ErrClaudeCodeUnpinned) {
				t.Errorf("Check(%q) = %v, want ErrClaudeCodeUnpinned", v, err)
			}
		}
		return
	}
	if p.ClaudeCode.BinaryURL != ClaudeCodeBinaryURL(ClaudeCodeVersion) {
		t.Errorf("address %q", p.ClaudeCode.BinaryURL)
	}
	if err := p.Check(ClaudeCodeVersion); err != nil {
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
	if err := p.Check("0.0.1"); err != nil {
		t.Fatalf("Check of the pinned version: %v", err)
	}
	for _, v := range []string{"0.0.2", "", "<pinned>", "0.0.1 "} {
		if err := p.Check(v); !errors.Is(err, ErrAgentVersion) {
			t.Errorf("Check(%q) = %v, want ErrAgentVersion", v, err)
		}
	}
	p.ClaudeCode.BinarySHA256 = ""
	if err := p.Check("0.0.1"); !errors.Is(err, ErrClaudeCodeUnpinned) {
		t.Errorf("no SHA-256: %v", err)
	}
}
