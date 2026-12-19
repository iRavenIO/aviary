package seed

import (
	"errors"
	"fmt"
)

// The pinned downloads of the base image build. They change only by a commit, like the
// pinned Ubuntu release in package fetch. Plan section 1, "Pin sources, read from the
// official pages on 20 November 2026", and amendment B20.
const (
	// NodeVersion is the pinned Node.js 22 LTS release (spec 8.3 step 5).
	NodeVersion = "22.23.5"
	// NodeTarballURL is the official linux-arm64 tarball of NodeVersion.
	NodeTarballURL = "https://nodejs.org/dist/v22.23.5/node-v22.23.5-linux-arm64.tar.xz"
	// NodeSHA256 is the tarball's SHA-256, from the release's SHASUMS256.txt.
	NodeSHA256 = "2babb9eb5264860d540849f4b064a6fbdebcdc323657d9d382ce23d313fd5e09"

	// ClaudeCodeReleaseBase is the release folder of Claude Code's native binaries.
	ClaudeCodeReleaseBase = "https://downloads.claude.ai/claude-code-releases"
	// ClaudeCodeVersion is the pinned Claude Code version, read from <base>/latest at
	// approval point B2 on 27 November 2026.
	ClaudeCodeVersion = "2.1.332"
	// ClaudeCodeSHA256 is the SHA-256 of the linux-arm64 binary of ClaudeCodeVersion, read
	// from that version's manifest.json after its signature was checked against the key
	// with fingerprint 31DD DE24 DDFA B679 F42D 7BD2 BAA9 29FF 1A7E CACE. The binary is
	// 385475840 bytes.
	ClaudeCodeSHA256 = "50c305fcb8912851ce774429131d94ed6f84edbe3d8d0ed7a59dade5d893acc0"

	// CodexVersion is the pinned Codex release, read on 6 December 2026 (premium plan,
	// phase F, section 1.1).
	CodexVersion = "0.174.0"
	// CodexTarballURL is the release's linux arm64 musl tarball on GitHub.
	CodexTarballURL = "https://github.com/openai/codex/releases/download/rust-v0.174.0/codex-aarch64-unknown-linux-musl.tar.gz"
	// CodexSHA256 is the tarball's SHA-256 (118,341,914 bytes).
	CodexSHA256 = "0e9d1672dababe7ff0acdb78126d44faefaba7481805e7f1adad6f96e371275f"
	// CodexMember is the single file the tarball holds. It is installed as CodexBinaryPath.
	CodexMember = "codex-aarch64-unknown-linux-musl"
	// CodexBinaryPath is where the binary is installed, owned by root, mode 0755.
	CodexBinaryPath = "/usr/local/bin/codex"

	// ChromiumVersion is the pinned Chrome for Testing build used by the agent browser
	// (agent browser tasks, ruling R5; spike SG-1, 19 December 2026).
	ChromiumVersion = "161.0.8219.4"
	// ChromiumURL is the linux-arm64 zip of ChromiumVersion.
	ChromiumURL = "https://storage.googleapis.com/chrome-for-testing-public/161.0.8219.4/linux-arm64/chrome-linux-arm64.zip"
	// ChromiumSHA256 is the zip's SHA-256.
	ChromiumSHA256 = "bf01cb7c4e50570e919d53017cd5f546c65879fe7c68ff84698ef836b2944174"
	// ChromiumSize is the zip's size in bytes.
	ChromiumSize = 210960393

	// ChromeDevtoolsMCPVersion is the pinned chrome-devtools-mcp release (ruling R6).
	ChromeDevtoolsMCPVersion = "1.17.0"
	// ChromeDevtoolsMCPURL is the npm tarball of ChromeDevtoolsMCPVersion.
	ChromeDevtoolsMCPURL = "https://registry.npmjs.org/chrome-devtools-mcp/-/chrome-devtools-mcp-1.17.0.tgz"
	// ChromeDevtoolsMCPSHA256 is the tarball's SHA-256.
	ChromeDevtoolsMCPSHA256 = "c1d739dbc1b3345bde4085cce6d91ed4de4c77cc080d0201967eed941bd9a003"
)

// The agent ids the image builder can install, as in the bundled agent definitions.
const (
	AgentClaudeCode = "claude-code"
	AgentCodex      = "codex"
)

// ClaudeCodeBinaryURL is the address of the native linux-arm64 binary of a version.
func ClaudeCodeBinaryURL(version string) string {
	return ClaudeCodeReleaseBase + "/" + version + "/linux-arm64/claude"
}

// AgentPin is the pinned download of an agent that ships as a tarball with one member (plan
// phase F, section 1.7).
type AgentPin struct {
	// Version is the pinned version.
	Version string
	// URL is the tarball's https address. Its path ends in v<Version>/<Member>.tar.gz.
	URL string
	// SHA256 is the tarball's SHA-256 in lowercase hex.
	SHA256 string
	// Member is the name of the one regular file in the tarball.
	Member string
	// BinaryPath is where the member is installed.
	BinaryPath string
}

// Pins are the pinned downloads the seed installs.
type Pins struct {
	Node       Node
	ClaudeCode ClaudeCode
	Codex      AgentPin
	// Chromium and ChromeDevtoolsMCP are the agent browser's downloads.
	Chromium          Chromium
	ChromeDevtoolsMCP ChromeDevtoolsMCP
}

// Pinned returns the pins of this build of the app.
func Pinned() Pins {
	p := Pins{
		Node: Node{Version: NodeVersion, TarballURL: NodeTarballURL, SHA256: NodeSHA256},
		ClaudeCode: ClaudeCode{
			Version:      ClaudeCodeVersion,
			BinarySHA256: ClaudeCodeSHA256,
		},
		Chromium: Chromium{
			Version: ChromiumVersion,
			URL:     ChromiumURL,
			SHA256:  ChromiumSHA256,
			Size:    ChromiumSize,
		},
		ChromeDevtoolsMCP: ChromeDevtoolsMCP{
			Version: ChromeDevtoolsMCPVersion,
			URL:     ChromeDevtoolsMCPURL,
			SHA256:  ChromeDevtoolsMCPSHA256,
		},
		Codex: AgentPin{
			Version:    CodexVersion,
			URL:        CodexTarballURL,
			SHA256:     CodexSHA256,
			Member:     CodexMember,
			BinaryPath: CodexBinaryPath,
		},
	}
	if ClaudeCodeVersion != "" {
		p.ClaudeCode.BinaryURL = ClaudeCodeBinaryURL(ClaudeCodeVersion)
	}
	return p
}

// Errors of Check.
var (
	ErrClaudeCodeUnpinned = errors.New("this build of the image builder has no Claude Code pin")
	ErrCodexUnpinned      = errors.New("this build of the image builder has no Codex pin")
	ErrUnknownAgent       = errors.New("the image builder has no pin for this agent")
	ErrAgentVersion       = errors.New("the agent version differs from the image builder's pin")
)

// Check refuses an agent the image builder cannot install, pins that are not complete and an
// agent version other than the pinned one.
func (p Pins) Check(agentID, agentVersion string) error {
	var pinned string
	switch agentID {
	case AgentClaudeCode:
		if p.ClaudeCode.Version == "" || p.ClaudeCode.BinarySHA256 == "" || p.ClaudeCode.BinaryURL == "" {
			return ErrClaudeCodeUnpinned
		}
		pinned = p.ClaudeCode.Version
	case AgentCodex:
		c := p.Codex
		if c.Version == "" || c.URL == "" || c.SHA256 == "" || c.Member == "" || c.BinaryPath == "" {
			return ErrCodexUnpinned
		}
		pinned = c.Version
	default:
		return fmt.Errorf("%w: %q", ErrUnknownAgent, agentID)
	}
	if agentVersion != pinned {
		return fmt.Errorf("%w: %q asked, %q pinned", ErrAgentVersion, agentVersion, pinned)
	}
	return nil
}
