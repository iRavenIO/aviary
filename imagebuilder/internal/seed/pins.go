package seed

import (
	"errors"
	"fmt"
)

// The pinned downloads of the base image build. They change only by a commit, like the
// pinned Ubuntu release in package fetch. `make update-pins` finds the newest
// versions, checks them and writes them here; a release refuses old ones.
const (
	// NodeVersion is the pinned Node.js release, the newest LTS.
	NodeVersion = "26.15.1"
	// NodeTarballURL is the official linux-arm64 tarball of NodeVersion.
	NodeTarballURL = "https://nodejs.org/dist/v26.15.1/node-v26.15.1-linux-arm64.tar.xz"
	// NodeSHA256 is the tarball's SHA-256, from the release's SHASUMS256.txt.
	NodeSHA256 = "47740c479c839dec174bfffccda8207540211c4d33031759fa168472f2fa6420"

	// ClaudeCodeReleaseBase is the release folder of Claude Code's native binaries.
	ClaudeCodeReleaseBase = "https://downloads.claude.ai/claude-code-releases"
	// ClaudeCodeVersion is the pinned Claude Code version, read from <base>/latest.
	ClaudeCodeVersion = "2.1.358"
	// ClaudeCodeSHA256 is the SHA-256 of the linux-arm64 binary of ClaudeCodeVersion, read
	// from that version's manifest.json after its signature was checked against the key
	// with fingerprint 31DD DE24 DDFA B679 F42D 7BD2 BAA9 29FF 1A7E CACE.
	ClaudeCodeSHA256 = "8e28298e689f84b8fbe66f09ecf9acade601a50383a2bf4631bb33dd1c21c401"

	// CodexVersion is the pinned Codex release.
	CodexVersion = "0.180.0"
	// CodexTarballURL is the release's linux arm64 musl tarball on GitHub.
	CodexTarballURL = "https://github.com/openai/codex/releases/download/rust-v0.180.0/codex-aarch64-unknown-linux-musl.tar.gz"
	// CodexSHA256 is the tarball's SHA-256, the digest GitHub publishes for the asset.
	CodexSHA256 = "4ed8e88d543f90fb5d695303f739f3ec50a515cf1d8cf04f6c24e3d5c9b7409c"
	// CodexMember is the single file the tarball holds. It is installed as CodexBinaryPath.
	CodexMember = "codex-aarch64-unknown-linux-musl"
	// CodexBinaryPath is where the binary is installed, owned by root, mode 0755.
	CodexBinaryPath = "/usr/local/bin/codex"
	// CodexHostTarballURL is the linux arm64 musl tarball of codex-code-mode-host of the same
	// release. Codex starts it to run the scripts of its exec tool, the only tool most models
	// get; without it those models can answer but run nothing.
	CodexHostTarballURL = "https://github.com/openai/codex/releases/download/rust-v0.180.0/codex-code-mode-host-aarch64-unknown-linux-musl.tar.gz"
	// CodexHostSHA256 is the tarball's SHA-256, the digest GitHub publishes for the asset.
	CodexHostSHA256 = "e8bf862489d767f387807ddfd3b1c2c5fd51ecfba38d9fc432a35c83b92590e8"
	// CodexHostMember is the single file the tarball holds. It is installed as
	// CodexHostBinaryPath.
	CodexHostMember = "codex-code-mode-host-aarch64-unknown-linux-musl"
	// CodexHostBinaryPath is where Codex looks for the program: beside its own binary. Owned by
	// root, mode 0755.
	CodexHostBinaryPath = "/usr/local/bin/codex-code-mode-host"

	// ChromiumVersion is the pinned Chrome for Testing build used by the agent browser
	// (agent browser tasks).
	ChromiumVersion = "161.0.8219.4"
	// ChromiumURL is the linux-arm64 zip of ChromiumVersion.
	ChromiumURL = "https://storage.googleapis.com/chrome-for-testing-public/161.0.8219.4/linux-arm64/chrome-linux-arm64.zip"
	// ChromiumSHA256 is the zip's SHA-256.
	ChromiumSHA256 = "bf01cb7c4e50570e919d53017cd5f546c65879fe7c68ff84698ef836b2944174"
	// ChromiumSize is the zip's size in bytes.
	ChromiumSize = 210960393

	// ChromeDevtoolsMCPVersion is the pinned chrome-devtools-mcp release.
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

// AgentPin is the pinned download of an agent that ships as a tarball with one member.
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
	// Host is the second download of the same release: codex-code-mode-host.
	Host AgentFile
}

// AgentFile is one more pinned tarball with one member, of the same version as its AgentPin.
type AgentFile struct {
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
			Host: AgentFile{
				URL:        CodexHostTarballURL,
				SHA256:     CodexHostSHA256,
				Member:     CodexHostMember,
				BinaryPath: CodexHostBinaryPath,
			},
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
		if h := c.Host; h.URL == "" || h.SHA256 == "" || h.Member == "" || h.BinaryPath == "" {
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
