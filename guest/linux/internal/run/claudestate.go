package run

import (
	"encoding/json"
	"slices"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// SystemCABundle is the system certificate bundle that update-ca-certificates
// rebuilds. It holds the run CA once the CA is installed.
const SystemCABundle = "/etc/ssl/certs/ca-certificates.crt"

// caVariables are the variables that point tools which ignore the system
// store at the system bundle. They are set only when a CA was installed for
// the run.
var caVariables = []string{
	"NODE_EXTRA_CA_CERTS", "SSL_CERT_FILE", "REQUESTS_CA_BUNDLE", "CURL_CA_BUNDLE", "GIT_SSL_CAINFO",
}

// applyCATrust sets the CA variables to the system bundle. A value that the
// host gave for one of these names is overridden, not refused: the host is
// trusted, but a later change must not point trust elsewhere by accident.
func applyCATrust(env map[string]string) {
	for _, k := range caVariables {
		env[k] = SystemCABundle
	}
}

// claudeStatePath is the pre-seeded Claude Code state in the guest user's
// home (spec 12.3).
const claudeStatePath = ".claude.json"

// claudeStateMode is the mode of the pre-seeded file.
// Spec is silent: owner and mode. The file belongs to the run's user (as every
// home file does) and only that user reads it.
const claudeStateMode = "0600"

// keyApprovalTail is how many trailing characters of an API key Claude Code
// records in its list of approved keys.
// Spec is silent: the field names and this length. They follow the plainest
// reading of "onboarding completed and the placeholder approved" (verify in M8).
const keyApprovalTail = 20

type claudeKeyResponses struct {
	Approved []string `json:"approved"`
	Rejected []string `json:"rejected"`
}

type claudeState struct {
	HasCompletedOnboarding bool               `json:"hasCompletedOnboarding"`
	CustomAPIKeyResponses  claudeKeyResponses `json:"customApiKeyResponses"`
}

// claudeStateFile returns the pre-seeded ~/.claude.json for a run whose
// environment holds the Claude Code placeholder, so the agent stops on no
// first-run question (spec 12.3). It reports false when the run has no such
// placeholder. The file holds only the placeholder's tail, never the secret
// (the secret is not in the VM).
func claudeStateFile(env map[string]string) (proto.HomeFile, bool) {
	key, hasKey := env["ANTHROPIC_API_KEY"]
	_, hasToken := env["CLAUDE_CODE_OAUTH_TOKEN"]
	if !hasKey && !hasToken {
		return proto.HomeFile{}, false
	}
	st := claudeState{
		HasCompletedOnboarding: true,
		CustomAPIKeyResponses:  claudeKeyResponses{Approved: []string{}, Rejected: []string{}},
	}
	if hasKey && key != "" {
		tail := key
		if len(tail) > keyApprovalTail {
			tail = tail[len(tail)-keyApprovalTail:]
		}
		st.CustomAPIKeyResponses.Approved = append(st.CustomAPIKeyResponses.Approved, tail)
	}
	data, err := json.MarshalIndent(st, "", "  ")
	if err != nil {
		return proto.HomeFile{}, false
	}
	return proto.HomeFile{Path: claudeStatePath, Mode: claudeStateMode, Data: append(data, '\n')}, true
}

// homeFilesFor adds the pre-seeded Claude Code state to the host's home files,
// unless the host sent a file at that path.
func homeFilesFor(m proto.ConfigureRun) []proto.HomeFile {
	files := slices.Clone(m.HomeFiles)
	f, ok := claudeStateFile(m.Environment)
	if !ok || slices.ContainsFunc(files, func(h proto.HomeFile) bool { return h.Path == claudeStatePath }) {
		return files
	}
	return append(files, f)
}
