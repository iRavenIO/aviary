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
)

// ClaudeCodeBinaryURL is the address of the native linux-arm64 binary of a version.
func ClaudeCodeBinaryURL(version string) string {
	return ClaudeCodeReleaseBase + "/" + version + "/linux-arm64/claude"
}

// Pins are the pinned downloads the seed installs.
type Pins struct {
	Node       Node
	ClaudeCode ClaudeCode
}

// Pinned returns the pins of this build of the app.
func Pinned() Pins {
	p := Pins{
		Node: Node{Version: NodeVersion, TarballURL: NodeTarballURL, SHA256: NodeSHA256},
		ClaudeCode: ClaudeCode{
			Version:      ClaudeCodeVersion,
			BinarySHA256: ClaudeCodeSHA256,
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
	ErrAgentVersion       = errors.New("the agent version differs from the image builder's pin")
)

// Check refuses pins that are not complete and an agent version other than the pinned one.
func (p Pins) Check(agentVersion string) error {
	if p.ClaudeCode.Version == "" || p.ClaudeCode.BinarySHA256 == "" || p.ClaudeCode.BinaryURL == "" {
		return ErrClaudeCodeUnpinned
	}
	if agentVersion != p.ClaudeCode.Version {
		return fmt.Errorf("%w: %q asked, %q pinned", ErrAgentVersion, agentVersion, p.ClaudeCode.Version)
	}
	return nil
}
