package proxy

import (
	"bytes"
	"errors"
	"os"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/policy"
	"github.com/iRavenIO/aviary/gateway/internal/sniff"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// SSH on port 22.
//
// A stream to a handed-out name on port 22 must start with an SSH 2.0
// identification string. av-proxy decides on the name, then relays the bytes,
// those first and unchanged, to av-injector in the two steps of the bypass
// list: av-injector decides again, dials through the guard and the firewall,
// answers one verdict byte and relays. No credential is added, and nothing of
// the content is read or recorded.
const (
	// SchemeSSH is the InjectorHeader scheme of an SSH stream.
	SchemeSSH = "ssh"
	// ReasonSSH is the record reason of a relayed SSH connection.
	ReasonSSH = "ssh"
	// ReasonSSHRefused starts the reason of an SSH stream the policy refused.
	ReasonSSHRefused = "ssh refused"
	// ReasonSSHUpstream is the reason when av-injector refused or could not
	// dial; its own record names the cause.
	ReasonSSHUpstream = "ssh refused by the network gateway"
	// ReasonNotSSH is the reason of a stream on port 22 that does not start
	// with "SSH-2.0-" in time.
	ReasonNotSSH = "port 22 takes only SSH 2.0"
	// ReasonSSHNoName is the reason of a port 22 stream to an address.
	ReasonSSHNoName = "no name: SSH needs a host name"
	// ReasonSSHNotRecorded ends a stream whose open record could not be
	// written.
	ReasonSSHNotRecorded = "ssh refused: the stream could not be recorded"

	sshIdentification = "SSH-2.0-"
	// sshPrefixBytes bounds the first read. The identification string of SSH
	// is at most 255 bytes (RFC 4253, 4.2); a client may send more with it.
	sshPrefixBytes = 4 << 10
)

// SSHRefusal decides on the name of an SSH stream, for both sides. It returns
// "" when the stream may be relayed and the record reason otherwise. The Mac
// forwards, deny and the blocked names refuse in every mode; blocked and
// agent-mcp refuse; open allows; allowlist needs a rule that writes port 22
// and sets no limit (policy.SSHNamed).
func SSHRefusal(p policy.Policy, host string) string {
	if policy.IsLoopbackName(host) || policy.IsRegistryName(host) {
		return ReasonSSHRefused + ": " + string(policy.ReasonBlockedName)
	}
	if _, addr, err := policy.CanonicalHost(host); err != nil || addr.IsValid() {
		return ReasonSSHRefused + ": " + string(policy.ReasonBadHost)
	}
	return relayRefusal(p, host, policy.SSHPort, ReasonSSHRefused, func() bool {
		return policy.SSHNamed(p, host)
	})
}

var errNotSSH = errors.New("proxy: not an SSH 2.0 stream")

// readSSHStart reads until c has sent "SSH-2.0-", within timeout (the
// sniffer's when 0). It stops at the first byte that differs. It returns
// every byte read.
func readSSHStart(c sniff.Conn, timeout time.Duration) ([]byte, error) {
	if timeout <= 0 {
		timeout = sniff.Timeout
	}
	deadline := time.Now().Add(timeout)
	if err := c.SetReadDeadline(deadline); err != nil {
		return nil, err
	}
	defer func() { _ = c.SetReadDeadline(time.Time{}) }()
	buf := make([]byte, 0, sshPrefixBytes)
	for {
		n, err := c.Read(buf[len(buf):cap(buf)])
		buf = buf[:len(buf)+n]
		k := min(len(buf), len(sshIdentification))
		if !bytes.Equal(buf[:k], []byte(sshIdentification[:k])) {
			return buf, errNotSSH
		}
		if k == len(sshIdentification) {
			return buf, nil
		}
		if err != nil {
			return buf, err
		}
		// Also bounds a reader that returns no bytes and no error.
		if time.Now().After(deadline) {
			return buf, os.ErrDeadlineExceeded
		}
	}
}

// serveSSH serves a stream to port 22: SSH is relayed, anything else is
// reset.
func (st *stream) serveSSH() {
	st.mu.Lock()
	st.ssh = true
	st.mu.Unlock()
	if st.h.Name == "" {
		st.end(wire.StatusReset, ReasonSSHNoName)
		return
	}
	prefix, err := readSSHStart(st.raw, st.s.cfg.HelloTimeout)
	if err != nil {
		if isTimeout(err) {
			st.end(wire.StatusTimedOut, ReasonNotSSH)
		} else {
			st.end(wire.StatusReset, ReasonNotSSH)
		}
		return
	}
	// relayed is set before the decision, as in serveBypass.
	st.mu.Lock()
	st.relayed = true
	st.rec.Protocol = "ssh"
	st.mu.Unlock()
	if why := SSHRefusal(st.s.policy(), st.h.Name); why != "" {
		st.end(wire.StatusBlocked, why)
		return
	}
	st.relayToInjector(SchemeSSH, policy.SSHPort, prefix, ReasonSSH, ReasonSSHUpstream)
}
