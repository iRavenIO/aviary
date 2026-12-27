package proxy

import (
	"bufio"
	"bytes"
	"io"
	"net"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// Tests of the ssh-stream record of av-proxy.

func (h *harness) sshStreams() []wire.SSHStream {
	var out []wire.SSHStream
	for _, m := range h.recordList() {
		if s, ok := m.(wire.SSHStream); ok {
			out = append(out, s)
		}
	}
	return out
}

func openThenClose(id uint64) []wire.SSHStream {
	return []wire.SSHStream{{ID: id, Name: sshHost, Open: true}, {ID: id, Name: sshHost}}
}

// The open record is written before the injector gets a byte of the guest, and
// the end once, however the stream ends.
func TestSSHStreamRecords(t *testing.T) {
	for name, end := range map[string]func(h *harness, guest net.Conn){
		"guest ends":    func(_ *harness, guest net.Conn) { _ = guest.Close() },
		"mode switch":   func(h *harness, _ net.Conn) { h.switched(wire.ModeBlocked) },
		"run ends":      func(h *harness, _ net.Conn) { h.stop() },
		"upstream ends": func(_ *harness, guest net.Conn) { _, _ = io.WriteString(guest, "bye\n") },
	} {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t, &wire.Start{Mode: wire.ModeOpen})
			early := make(chan []wire.SSHStream, 1)
			h.inj.bypass = func(c net.Conn, br *bufio.Reader, _ InjectorHeader) {
				_, _ = c.Write([]byte{BypassOpen})
				// The rest of the proxy's write is still pending after one byte.
				_, _ = br.Peek(1)
				early <- h.sshStreams()
				for {
					line, err := br.ReadString('\n')
					if err != nil || line == "bye\n" {
						return
					}
				}
			}
			guest, id := h.dial(sshHost, 22)
			go func() { _, _ = io.WriteString(guest, "SSH-2.0-client\n") }()
			if got := <-early; len(got) != 1 || got[0] != openThenClose(id)[0] {
				t.Fatalf("records at the first byte: %+v", got)
			}
			if name == "guest ends" || name == "upstream ends" {
				// Both directions end.
				go func() { _, _ = io.Copy(io.Discard, guest) }()
			}
			end(h, guest)
			for deadline := time.Now().Add(30 * time.Second); len(h.sshStreams()) < 2; time.Sleep(time.Millisecond) {
				if time.Now().After(deadline) {
					t.Fatal("no end record")
				}
			}
			h.stop()
			got, want := h.sshStreams(), openThenClose(id)
			if len(got) != 2 || got[0] != want[0] || got[1] != want[1] {
				t.Fatalf("records %+v", got)
			}
		})
	}
}

// A refused stream, one that is not SSH and one av-injector refuses write no
// ssh-stream record.
func TestSSHStreamRecordOnlyForRelayedStreams(t *testing.T) {
	for name, tc := range map[string]struct {
		start *wire.Start
		send  string
	}{
		"refused":          {allowlist(), "SSH-2.0-x\n"},
		"not ssh":          {&wire.Start{Mode: wire.ModeOpen}, "GET / HTTP/1.1\r\n\r\n"},
		"injector refuses": {&wire.Start{Mode: wire.ModeOpen}, "SSH-2.0-x\n"},
	} {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t, tc.start)
			h.inj.bypass = func(c net.Conn, _ *bufio.Reader, _ InjectorHeader) {
				_, _ = c.Write([]byte{BypassRefused})
			}
			guest, _ := h.dial(sshHost, 22)
			go func() { _, _ = io.WriteString(guest, tc.send) }()
			_ = guest.SetReadDeadline(time.Now().Add(30 * time.Second))
			_, _ = guest.Read(make([]byte, 1))
			h.stop()
			if got := h.sshStreams(); len(got) != 0 {
				t.Fatalf("records %+v", got)
			}
		})
	}
}

type failSSHRecords struct{ w io.Writer }

func (f failSSHRecords) Write(p []byte) (int, error) {
	if bytes.Contains(p, []byte("ssh-stream")) {
		return 0, io.ErrClosedPipe
	}
	return f.w.Write(p)
}

// No byte of the guest goes on when the open record cannot be written.
func TestSSHStreamUnrecordedIsClosed(t *testing.T) {
	h := newHarness(t, &wire.Start{Mode: wire.ModeOpen},
		func(c *Config) { c.Records = failSSHRecords{c.Records} })
	got := make(chan int, 1)
	h.inj.bypass = func(c net.Conn, br *bufio.Reader, _ InjectorHeader) {
		_, _ = c.Write([]byte{BypassOpen})
		b, _ := io.ReadAll(br)
		got <- len(b)
	}
	guest, _ := h.dial(sshHost, 22)
	go func() { _, _ = io.WriteString(guest, "SSH-2.0-x\n") }()
	select {
	case n := <-got:
		if n != 0 {
			t.Fatalf("the injector got %d bytes", n)
		}
	case <-time.After(30 * time.Second):
		_ = guest.Close()
		t.Fatal("the stream stays open")
	}
}

// The allowlist reason aviaryd asks for port 22 on.
func TestSSHNoRuleReason(t *testing.T) {
	h := newHarness(t, allowlist())
	guest, id := h.dial(sshHost, 22)
	go func() { _, _ = io.WriteString(guest, "SSH-2.0-x\n") }()
	if rec := h.connectionRecord(id); rec.Reason != "ssh refused: no rule matches" {
		t.Fatalf("reason %q", rec.Reason)
	}
}

// The rule aviaryd makes from an answer, in the JSON it sends, allows SSH, as
// an added rule and as a start rule.
func TestSSHRuleOfTheDaemonAllows(t *testing.T) {
	const rule = `{"id":"access-1","protocol":"http","host":"git.example.com","port":22,"maxRequestBytes":1048576}`
	m, err := wire.DecodeControl([]byte(`{"version":1,"type":"allow-rule","body":{"rule":` + rule + `}}`))
	if err != nil {
		t.Fatal(err)
	}
	add := m.(wire.AllowRule)
	p, err := policyFromStart(*allowlist(add.Rule))
	if err != nil {
		t.Fatal(err)
	}
	if why := SSHRefusal(*p, sshHost); why != "" {
		t.Fatal(why)
	}
}
