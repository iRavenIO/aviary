package proto

import (
	"encoding/base64"
	"fmt"
	"testing"
)

// The bounds of the SSH agent frames.
func TestSSHAgentFrameBounds(t *testing.T) {
	longest := make([]byte, SSHAgentBytes)
	over := base64.StdEncoding.EncodeToString(make([]byte, SSHAgentBytes+1))
	for _, m := range []Message{SSHAgentRequest{ID: 1, Message: longest}, SSHAgentReply{ID: 1, Message: longest}} {
		if _, err := MarshalFrame(m); err != nil {
			t.Fatalf("%s: the longest message: %v", m.Type(), err)
		}
	}
	bad := []string{
		`{"type":"sshAgentRequest","id":0,"message":"Cw=="}`,
		`{"type":"sshAgentRequest","id":-1,"message":"Cw=="}`,
		`{"type":"sshAgentRequest","id":1,"message":""}`,
		`{"type":"sshAgentRequest","id":1}`,
		`{"type":"sshAgentRequest","id":1,"message":"Cw"}`,
		`{"type":"sshAgentRequest","id":1,"message":"Cw==","x":1}`,
		fmt.Sprintf(`{"type":"sshAgentRequest","id":1,"message":%q}`, over),
	}
	for _, p := range bad {
		if _, err := DecodeGuestControl([]byte(p)); err == nil {
			t.Errorf("accepted %.80s", p)
		}
	}
	badReply := []string{
		`{"type":"sshAgentReply","id":0}`,
		`{"type":"sshAgentReply","id":1,"message":""}`,
		`{"type":"sshAgentReply","id":1,"message":null}`,
		`{"type":"sshAgentReply","message":"Cw=="}`,
		fmt.Sprintf(`{"type":"sshAgentReply","id":1,"message":%q}`, over),
	}
	for _, p := range badReply {
		if _, err := DecodeHostControl([]byte(p)); err == nil {
			t.Errorf("accepted %.80s", p)
		}
	}
}
