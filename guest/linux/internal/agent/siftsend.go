package agent

import "github.com/iRavenIO/aviary/guest/linux/internal/proto"

// sendSift writes a siftReport on the open control connection. Like a
// heartbeat it is not numbered and never kept, so no number of reports can push a real answer
// out of the HeldLimit answers kept for the host. False,
// and nothing written, when no connection is open, another write holds it, or the write
// fails: the runner then keeps the sums for a later send.
func (a *Agent) sendSift(m proto.SiftReport) bool {
	frame, err := proto.MarshalFrame(m)
	if err != nil {
		// Never sendable: drop it rather than keep it for ever.
		a.logf("control channel: cannot encode %s, dropped: %v", m.Type(), err)
		return true
	}
	if !a.replyMu.TryLock() {
		return false
	}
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
