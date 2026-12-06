package hook

import (
	"encoding/json"
	"io"
	"net"
	"time"
	"unicode/utf8"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

const (
	// ModeSocket is the datagram socket the guest agent reads the reports
	// of report-mode from. The guest agent makes it at the agent's start,
	// owned by the agent's user. Spec is silent: the path.
	ModeSocket = "/run/aviary-guest/mode.sock"
	// ModeBytes is the longest datagram report-mode sends and the guest
	// agent reads: the longest mode, with room to spare.
	ModeBytes = 64
	// modeSendWait bounds the send, so the hook never holds the agent up.
	modeSendWait = 200 * time.Millisecond
)

// ReportMode is the hook "report-mode" (first test fixes plan, point 8, task
// P2). It reads the hook input from in, takes its top-level permission_mode
// and, when that is one of proto.PermissionModes, sends it as one datagram to
// socket. It writes nothing to standard output and always returns 0: an input
// it does not know, a JSON error, a missing socket or a panic all mean "send
// nothing", so the agent is never blocked or failed by it.
//
// Not verified in a VM: that Claude Code's hook input carries permission_mode
// (spike S8 was not run). When it does not, this hook sends nothing and the
// panel keeps its tier 1 wording.
func ReportMode(in io.Reader, socket string) (code int) {
	defer func() {
		if recover() != nil {
			code = 0
		}
	}()
	data, err := io.ReadAll(io.LimitReader(in, InputBytes+1))
	if err != nil || len(data) > InputBytes {
		return 0
	}
	mode, ok := permissionMode(data)
	if !ok {
		return 0
	}
	sendMode(socket, mode)
	return 0
}

// permissionMode returns the hook input's permission_mode, and false when
// the input is not a JSON object of UTF-8 or the value is missing, not a
// string or not a known mode.
func permissionMode(data []byte) (string, bool) {
	if !utf8.Valid(data) {
		return "", false
	}
	// The key is matched exactly: encoding/json would match a struct field
	// without regard to case.
	var in map[string]json.RawMessage
	if err := json.Unmarshal(data, &in); err != nil {
		return "", false
	}
	raw, found := in["permission_mode"]
	if !found || len(raw) > ModeBytes+2 {
		return "", false
	}
	var mode string
	if err := json.Unmarshal(raw, &mode); err != nil {
		return "", false
	}
	if len(mode) > ModeBytes || !proto.IsPermissionMode(mode) {
		return "", false
	}
	return mode, true
}

// sendMode sends mode as one datagram, bounded by modeSendWait. A failure
// is dropped: the next hook reports the mode again.
func sendMode(socket, mode string) {
	conn, err := net.DialTimeout("unixgram", socket, modeSendWait)
	if err != nil {
		return
	}
	defer func() { _ = conn.Close() }()
	_ = conn.SetWriteDeadline(time.Now().Add(modeSendWait))
	_, _ = conn.Write([]byte(mode))
}
