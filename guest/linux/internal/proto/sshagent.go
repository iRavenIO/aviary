package proto

import "encoding/base64"

// The frames of the SSH agent socket (guest protocol
// 17). The guest carries one SSH agent message to the host and the host's reply back. The
// private key never enters the VM. Everything in a request comes from the agent's side of
// the VM: the host checks the message again and asks the person before it signs.

// SSHAgentBytes is the longest agent message in either direction, without its length
// prefix: 256 KiB. In base64 it stays well within MaxPayload.
const SSHAgentBytes = 256 << 10

// SSHAgentRequest is one agent message, guest to host, without its length prefix.
type SSHAgentRequest struct {
	// ID is positive and unique among the requests in flight.
	ID int64
	// Message is 1 to SSHAgentBytes bytes.
	Message []byte
}

// SSHAgentReply answers the SSHAgentRequest of the same ID, host to guest.
type SSHAgentReply struct {
	ID int64
	// Message is 1 to SSHAgentBytes bytes, or nil, which means failure.
	Message []byte
}

func (SSHAgentRequest) Type() string  { return "sshAgentRequest" }
func (SSHAgentRequest) guestControl() {}
func (SSHAgentReply) Type() string    { return "sshAgentReply" }
func (SSHAgentReply) hostControl()    {}

func (m SSHAgentRequest) members() map[string]value {
	return map[string]value{
		"id":      intValue(m.ID),
		"message": stringValue(base64.StdEncoding.EncodeToString(m.Message)),
	}
}

func (m SSHAgentReply) members() map[string]value {
	out := map[string]value{"id": intValue(m.ID)}
	if m.Message != nil {
		out["message"] = stringValue(base64.StdEncoding.EncodeToString(m.Message))
	}
	return out
}

// Validate checks the id and the bounds of the message.
func (m SSHAgentRequest) Validate() error {
	return validateSSHAgent(contextGuestControl, m.ID, len(m.Message))
}

// Validate checks the id and, when there is a message, its bounds.
func (m SSHAgentReply) Validate() error {
	length := len(m.Message)
	if m.Message == nil {
		length = 1
	}
	return validateSSHAgent(contextHostControl, m.ID, length)
}

func validateSSHAgent(context string, id int64, length int) error {
	switch {
	case id < 1 || id > MaxSafeInteger:
		return refuse(context, "ssh agent id %d out of range", id)
	case length < 1 || length > SSHAgentBytes:
		return refuse(context, "ssh agent message of %d bytes is out of range", length)
	}
	return nil
}

func decodeSSHAgentRequest(members map[string]value, typ string) (GuestControl, error) {
	f := newFields(members, typ, "id", "message")
	m := SSHAgentRequest{ID: f.integer("id"), Message: f.base64Limit("message", SSHAgentBytes)}
	return m, f.err
}

func decodeSSHAgentReply(members map[string]value, typ string) (HostControl, error) {
	keys := []string{"id"}
	_, has := members["message"]
	if has {
		keys = append(keys, "message")
	}
	f := newFields(members, typ, keys...)
	m := SSHAgentReply{ID: f.integer("id")}
	if has {
		// Present and empty decodes to an empty, non-nil slice, which Validate refuses.
		m.Message = f.base64Limit("message", SSHAgentBytes)
	}
	return m, f.err
}
