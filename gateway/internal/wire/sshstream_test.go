package wire

import (
	"strings"
	"testing"
)

// The ssh-stream record is checked as strictly as the others.
func TestSSHStreamRecord(t *testing.T) {
	frame := func(body string) []byte {
		return []byte(`{"version":1,"type":"ssh-stream","body":` + body + `}`)
	}
	good := SSHStream{ID: 7, Name: "git.example.com", Open: true}
	b, err := Encode(good)
	if err != nil {
		t.Fatal(err)
	}
	if m, err := DecodeRecord(b); err != nil || m != good {
		t.Fatalf("%+v, %v", m, err)
	}
	if _, err := DecodeControl(b); err == nil {
		t.Error("taken on a control channel")
	}
	for name, body := range map[string]string{
		"unknown member": `{"id":1,"name":"a.example","open":true,"port":22}`,
		"no open":        `{"id":1,"name":"a.example"}`,
		"no id":          `{"name":"a.example","open":true}`,
		"no name":        `{"id":1,"open":true}`,
		"zero id":        `{"id":0,"name":"a.example","open":true}`,
		"negative id":    `{"id":-1,"name":"a.example","open":true}`,
		"id too large":   `{"id":9007199254740992,"name":"a.example","open":true}`,
		"empty name":     `{"id":1,"name":"","open":true}`,
		"long name":      `{"id":1,"name":"` + strings.Repeat("a.", 127) + `aa","open":true}`,
		"address":        `{"id":1,"name":"192.0.2.1","open":true}`,
		"ipv6 address":   `{"id":1,"name":"2001:db8::1","open":true}`,
		"pattern":        `{"id":1,"name":"*.example.com","open":true}`,
	} {
		if _, err := DecodeRecord(frame(body)); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

// The ssh-session record is bounded and strict.
func TestSSHSessionRecord(t *testing.T) {
	good := SSHSession{ID: 7, Name: "git.example.com", HostKey: []byte{1}, Signature: []byte{2}}
	payload, err := Encode(good)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := Decode(RecordChannel, payload); err != nil {
		t.Fatal(err)
	}
	for name, change := range map[string]func(*SSHSession){
		"no id":          func(m *SSHSession) { m.ID = 0 },
		"an address":     func(m *SSHSession) { m.Name = "192.0.2.1" },
		"no host key":    func(m *SSHSession) { m.HostKey = nil },
		"long host key":  func(m *SSHSession) { m.HostKey = make([]byte, MaxSSHHostKeyBytes+1) },
		"no signature":   func(m *SSHSession) { m.Signature = nil },
		"long signature": func(m *SSHSession) { m.Signature = make([]byte, MaxSSHSignatureBytes+1) },
	} {
		m := good
		change(&m)
		if _, err := Encode(m); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}
