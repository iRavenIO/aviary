package agent

import "github.com/iRavenIO/aviary/guest/linux/internal/proto"

// sendSSHAgent writes an sshAgentRequest on the open control connection. Like a
// siftReport it is not numbered and never kept: a request that cannot be sent now is
// answered failure by the runner, and large requests never fill the answers kept for the
// host. False, and nothing written, when no connection is open or the write fails.
func (a *Agent) sendSSHAgent(m proto.SSHAgentRequest) bool {
	frame, err := proto.MarshalFrame(m)
	if err != nil {
		a.logf("control channel: cannot encode %s: %v", m.Type(), err)
		return false
	}
	a.replyMu.Lock()
	defer a.replyMu.Unlock()
	if a.control == nil {
		return false
	}
	if err := a.control.write(frame); err != nil {
		a.logf("control channel: cannot send %s: %v", m.Type(), err)
		_ = a.control.c.Close()
		a.control = nil
		return false
	}
	return true
}
