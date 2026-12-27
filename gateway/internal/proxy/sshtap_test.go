package proxy

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"encoding/json"
	"io"
	"net"
	"os"
	"testing"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// Tests of the reading of the server's key exchange.

// kexTranscript is the clear-text server side of a real exchange of the macOS
// sshd and ssh, with keys made for it and thrown away.
type kexTranscript struct {
	Name      string `json:"name"`
	Server    []byte `json:"server"`
	HostKey   []byte `json:"hostKey"`
	Signature []byte `json:"signature"`
}

func transcripts(t testing.TB) []kexTranscript {
	b, err := os.ReadFile("testdata/ssh_kex.json")
	if err != nil {
		t.Fatal(err)
	}
	var out []kexTranscript
	if err := json.Unmarshal(b, &out); err != nil || len(out) == 0 {
		t.Fatalf("transcripts: %d, %v", len(out), err)
	}
	return out
}

type kexFound struct{ hostKey, signature []byte }

func feedParts(parts ...[]byte) (sshKex, []kexFound) {
	var k sshKex
	var out []kexFound
	for _, p := range parts {
		if h, s := k.feed(p); h != nil {
			out = append(out, kexFound{h, s})
		}
	}
	return k, out
}

func TestSSHTapReadsRealExchangesSplitAnywhere(t *testing.T) {
	for _, tr := range transcripts(t) {
		data := append(bytes.Clone(tr.Server), "ciphertext after NEWKEYS"...)
		check := func(at int, got []kexFound) {
			if len(got) != 1 || !bytes.Equal(got[0].hostKey, tr.HostKey) || !bytes.Equal(got[0].signature, tr.Signature) {
				t.Fatalf("%s split at %d: %d found", tr.Name, at, len(got))
			}
		}
		for at := 0; at <= len(data); at++ {
			_, got := feedParts(data[:at], data[at:])
			check(at, got)
		}
		single := make([][]byte, len(data))
		for i := range data {
			single[i] = data[i : i+1]
		}
		k, got := feedParts(single...)
		check(-1, got)
		if !k.done || k.buf != nil {
			t.Fatalf("%s: buffer kept", tr.Name)
		}
		// Only the first exchange counts.
		if _, got := feedParts(data, tr.Server); len(got) != 1 {
			t.Fatalf("%s: %d sessions", tr.Name, len(got))
		}
	}
}

func packet(payload []byte) []byte {
	out := binary.BigEndian.AppendUint32(nil, uint32(1+len(payload)+6))
	out = append(out, 6)
	out = append(out, payload...)
	return append(out, make([]byte, 6)...)
}

func reply(msg byte, values ...[]byte) []byte {
	out := []byte{msg}
	for _, v := range values {
		out = binary.BigEndian.AppendUint32(out, uint32(len(v)))
		out = append(out, v...)
	}
	return packet(out)
}

func TestSSHTapGivesUp(t *testing.T) {
	banner := []byte("SSH-2.0-x\r\n")
	good := reply(31, []byte("k"), []byte("e"), []byte("s"))
	join := func(p ...[]byte) []byte { return bytes.Join(p, nil) }
	if _, got := feedParts(join([]byte("hello\r\n"), banner, packet([]byte{2}), good)); len(got) != 1 {
		t.Fatal("the plain case is not read")
	}
	truncated := join(banner, good)
	for name, data := range map[string][]byte{
		"truncated":           truncated[:len(truncated)-7],
		"garbage":             bytes.Repeat([]byte{0xff, 'a'}, 100),
		"endless line":        bytes.Repeat([]byte{'a'}, sshTapLine+1),
		"too many lines":      join(bytes.Repeat([]byte("a\n"), sshTapTotal/2), banner, good),
		"SSH 1":               join([]byte("SSH-1.5-x\n"), good),
		"long packet":         join(banner, binary.BigEndian.AppendUint32(nil, sshTapPacket+1), good),
		"bad padding":         join(banner, []byte{0, 0, 0, 4, 200, 31, 0, 0}, good),
		"too many bytes":      join(banner, bytes.Repeat(packet(append([]byte{2}, make([]byte, 30000)...)), 5), good),
		"NEWKEYS first":       join(banner, packet([]byte{21}), good),
		"unknown message":     join(banner, packet([]byte{50}), good),
		"four values":         join(banner, reply(31, []byte("k"), []byte("e"), []byte("s"), []byte("x")), good),
		"gex reply of two":    join(banner, reply(33, []byte("k"), []byte("s")), good),
		"host key too long":   join(banner, reply(31, make([]byte, wire.MaxSSHHostKeyBytes+1), []byte("e"), []byte("s")), good),
		"signature too long":  join(banner, reply(31, []byte("k"), []byte("e"), make([]byte, wire.MaxSSHSignatureBytes+1)), good),
		"empty host key":      join(banner, reply(31, nil, []byte("e"), []byte("s")), good),
		"length past the end": join(banner, packet([]byte{31, 0, 0, 1, 0, 'k'}), good),
	} {
		k, got := feedParts(data)
		if len(got) != 0 {
			t.Errorf("%s: a session was read", name)
		}
		if len(k.buf) > sshTapPacket+4 {
			t.Errorf("%s: %d bytes held", name, len(k.buf))
		}
	}
}

// The record of the session is written before the guest gets the reply, once,
// and the bytes pass unchanged, also after a server the gateway cannot read.
func TestSSHSessionRecord(t *testing.T) {
	tr := transcripts(t)[0]
	for name, server := range map[string][]byte{"real": tr.Server, "unreadable": []byte("SSH-2.0-x\r\nnot a packet at all")} {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t, &wire.Start{Mode: wire.ModeOpen})
			h.inj.bypass = func(c net.Conn, br *bufio.Reader, _ InjectorHeader) {
				_, _ = c.Write([]byte{BypassOpen})
				_, _ = br.ReadString('\n')
				_, _ = c.Write(server)
				_, _ = io.Copy(io.Discard, br)
			}
			guest, id := h.dial(sshHost, 22)
			go func() { _, _ = io.WriteString(guest, "SSH-2.0-client\n") }()
			got := make([]byte, len(server))
			if _, err := io.ReadFull(guest, got); err != nil || !bytes.Equal(got, server) {
				t.Fatalf("bytes changed: %v", err)
			}
			var sessions []wire.SSHSession
			for _, m := range h.recordList() {
				if s, ok := m.(wire.SSHSession); ok {
					sessions = append(sessions, s)
				}
			}
			if name == "unreadable" {
				if len(sessions) != 0 {
					t.Fatalf("sessions: %+v", sessions)
				}
			} else if len(sessions) != 1 || sessions[0].ID != id || sessions[0].Name != sshHost ||
				!bytes.Equal(sessions[0].HostKey, tr.HostKey) || !bytes.Equal(sessions[0].Signature, tr.Signature) {
				t.Fatalf("sessions: %d", len(sessions))
			}
			_ = guest.Close()
		})
	}
}
