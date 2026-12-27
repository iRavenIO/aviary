package proxy

import (
	"bufio"
	"bytes"
	"errors"
	"io"
	"net"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/policy"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// Tests of SSH on port 22 in av-proxy.

const sshHost = "git.example.com"

func sshRule(port int) wire.Rule {
	r := hostWide("git", sshHost)
	r.Port = port
	return r
}

// allBytes is every byte value, so a relay that changed one would show.
func allBytes() []byte {
	b := make([]byte, 256)
	for i := range b {
		b[i] = byte(i)
	}
	return b
}

func sshHeads(h *harness) []InjectorHeader {
	var out []InjectorHeader
	for _, s := range h.inj.requests() {
		if s.head.Scheme == SchemeSSH {
			out = append(out, s.head)
		}
	}
	return out
}

// The bytes pass both ways unchanged, whether the server speaks before the
// client's bytes arrived or after. av-injector writes the one record.
func TestSSHRelaysBytesUnchanged(t *testing.T) {
	up := append([]byte("SSH-2.0-client\r\n"), allBytes()...)
	down := append([]byte("SSH-2.0-server\r\n"), allBytes()...)
	for name, serverFirst := range map[string]bool{"server first": true, "server second": false} {
		t.Run(name, func(t *testing.T) {
			got := make(chan []byte, 1)
			h := newHarness(t, allowlist(sshRule(22)))
			h.inj.bypass = func(c net.Conn, br *bufio.Reader, _ InjectorHeader) {
				_, _ = c.Write([]byte{BypassOpen})
				read := make(chan struct{})
				go func() {
					defer close(read)
					b := make([]byte, len(up))
					n, _ := io.ReadFull(br, b)
					got <- b[:n]
				}()
				if !serverFirst {
					<-read
				}
				_, _ = c.Write(down)
				<-read
			}
			guest, id := h.dial(sshHost, 22)
			go func() { _, _ = guest.Write(up) }()
			_ = guest.SetReadDeadline(time.Now().Add(30 * time.Second))
			back, err := io.ReadAll(guest)
			if err != nil || !bytes.Equal(back, down) {
				t.Fatalf("guest read %d bytes, %v", len(back), err)
			}
			if b := <-got; !bytes.Equal(b, up) {
				t.Fatalf("the injector got %q", b)
			}
			want := InjectorHeader{RunID: testRunID, Scheme: SchemeSSH, Host: sshHost, Port: 22}
			if heads := sshHeads(h); len(heads) != 1 || heads[0] != want {
				t.Fatalf("headers %+v", heads)
			}
			h.noConnectionRecord(id)
		})
	}
}

// What the policy refuses never reaches av-injector, and is recorded as ssh.
func TestSSHRefusals(t *testing.T) {
	limited := func(f func(*wire.Rule)) *wire.Start {
		r := sshRule(22)
		f(&r)
		return allowlist(r)
	}
	denied := &wire.Start{Mode: wire.ModeOpen, Policy: wire.Policy{Deny: []string{sshHost}}}
	for name, tc := range map[string]struct {
		start *wire.Start
		host  string
	}{
		"no rule":       {allowlist(), sshHost},
		"rule no port":  {allowlist(sshRule(0)), sshHost},
		"rule port 443": {allowlist(sshRule(443)), sshHost},
		"method limit":  {limited(func(r *wire.Rule) { r.Methods = []string{"GET"} }), sshHost},
		"path limit":    {limited(func(r *wire.Rule) { r.Paths = []string{"/a"} }), sshHost},
		"body limit":    {limited(func(r *wire.Rule) { r.MaxRequestBytes = 5 }), sshHost},
		"denied open":   {denied, sshHost},
		"blocked":       {&wire.Start{Mode: wire.ModeBlocked, Policy: wire.Policy{Rules: []wire.Rule{sshRule(22)}}}, sshHost},
		"localhost":     {&wire.Start{Mode: wire.ModeOpen}, "a.localhost"},
		"loopback":      {&wire.Start{Mode: wire.ModeOpen}, policy.LoopbackName},
		"registry":      {&wire.Start{Mode: wire.ModeOpen}, policy.RegistryName},
	} {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t, tc.start)
			guest, id := h.dial(tc.host, 22)
			go func() { _, _ = io.WriteString(guest, "SSH-2.0-client\r\n") }()
			rec := h.connectionRecord(id)
			if rec.Status != wire.StatusBlocked || rec.Visibility != wire.VisibilityBlocked || rec.Protocol != "ssh" || rec.Port != 22 {
				t.Fatalf("record %+v", rec)
			}
			mustContain(t, rec.Reason, ReasonSSHRefused)
			if n := len(h.inj.requests()); n != 0 {
				t.Fatalf("av-injector got %d streams", n)
			}
		})
	}
}

// The decision both sides use, also for the modes a start cannot set up here.
func TestSSHRefusalDecision(t *testing.T) {
	r := policy.Rule{ID: "git", Host: sshHost, Port: 22}
	for mode, allowed := range map[policy.Mode]bool{
		policy.ModeOpen: true, policy.ModeAllowlist: true,
		policy.ModeBlocked: false, policy.ModeAgentMcp: false, "other": false,
	} {
		p := policy.Policy{Mode: mode, Rules: []policy.Rule{r}, AgentRuleIDs: []string{"git"}, McpRuleIDs: []string{"git"}}
		if why := SSHRefusal(p, sshHost); (why == "") != allowed {
			t.Errorf("%s: %q", mode, why)
		}
	}
	for _, host := range []string{"192.0.2.1", "localhost", policy.LoopbackName, policy.RegistryName} {
		if SSHRefusal(policy.Policy{Mode: policy.ModeOpen, RegistryPort: 5000}, host) == "" {
			t.Errorf("%s allowed", host)
		}
	}
}

// Nothing but SSH 2.0 passes on port 22, also in open mode.
func TestSSHPortTakesOnlySSH(t *testing.T) {
	for name, tc := range map[string]struct {
		send   []byte
		close  bool
		slow   bool
		status string
	}{
		"http":    {send: []byte("GET / HTTP/1.1\r\nHost: " + sshHost + "\r\n\r\n"), status: wire.StatusReset},
		"tls":     {send: realHello(t, sshHost), status: wire.StatusReset},
		"ssh 1.5": {send: []byte("SSH-1.5-old\r\n"), status: wire.StatusReset},
		"cut off": {send: []byte("SSH-2."), close: true, status: wire.StatusReset},
		"slow":    {send: []byte("SSH-2."), slow: true, status: wire.StatusTimedOut},
	} {
		t.Run(name, func(t *testing.T) {
			var opts []func(*Config)
			if tc.slow {
				opts = append(opts, func(c *Config) { c.HelloTimeout = 50 * time.Millisecond })
			}
			h := newHarness(t, &wire.Start{Mode: wire.ModeOpen}, opts...)
			guest, id := h.dial(sshHost, 22)
			go func() {
				_, _ = guest.Write(tc.send)
				if tc.close {
					_ = guest.Close()
				}
			}()
			rec := h.connectionRecord(id)
			if rec.Status != tc.status || rec.Visibility != wire.VisibilityBlocked || rec.Reason != ReasonNotSSH {
				t.Fatalf("record %+v", rec)
			}
			if n := len(h.inj.requests()); n != 0 {
				t.Fatalf("av-injector got %d streams", n)
			}
		})
	}
}

// openSSH relays one stream to an injector that echoes, and checks it works.
func openSSH(t *testing.T, h *harness) (net.Conn, *bufio.Reader) {
	t.Helper()
	h.inj.bypass = func(c net.Conn, br *bufio.Reader, _ InjectorHeader) {
		_, _ = c.Write([]byte{BypassOpen})
		for {
			line, err := br.ReadString('\n')
			if err != nil {
				return
			}
			if _, err := io.WriteString(c, line); err != nil {
				return
			}
		}
	}
	guest, _ := h.dial(sshHost, 22)
	br := bufio.NewReader(guest)
	echo(t, guest, br, "SSH-2.0-client\n")
	return guest, br
}

func echo(t *testing.T, c net.Conn, br *bufio.Reader, line string) {
	t.Helper()
	_ = c.SetDeadline(time.Now().Add(30 * time.Second))
	go func() { _, _ = io.WriteString(c, line) }()
	got, err := br.ReadString('\n')
	if err != nil && !errors.Is(err, io.EOF) || got != line {
		t.Fatalf("echo %q, %v", got, err)
	}
}

// A policy change that refuses an open SSH stream closes it.
func TestSSHClosedByPolicyChange(t *testing.T) {
	for name, tc := range map[string]struct {
		start  *wire.Start
		change func(h *harness)
	}{
		"rule removed": {allowlist(), nil},
		"to allowlist": {&wire.Start{Mode: wire.ModeOpen}, func(h *harness) { h.switched(wire.ModeAllowlist) }},
		"to blocked":   {allowlist(sshRule(22)), func(h *harness) { h.switched(wire.ModeBlocked) }},
	} {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t, tc.start)
			if tc.change == nil {
				h.send(wire.AllowRule{Rule: sshRule(22)})
				h.applied("mark")
				tc.change = func(h *harness) { h.send(wire.RemoveRule{ID: "git"}) }
			}
			guest, br := openSSH(t, h)
			tc.change(h)
			_ = guest.SetReadDeadline(time.Now().Add(30 * time.Second))
			if !isClosed(br) {
				t.Fatal("the stream stays open")
			}
		})
	}
}

// A switch to allowlist keeps the stream a port 22 rule names.
func TestSSHKeptByAllowlistWithItsRule(t *testing.T) {
	h := newHarness(t, &wire.Start{Mode: wire.ModeOpen, Policy: wire.Policy{Rules: []wire.Rule{sshRule(22)}}})
	guest, br := openSSH(t, h)
	h.switched(wire.ModeAllowlist)
	h.applied("mark") // the sweep of the switch is over
	echo(t, guest, br, "still here\n")
	_ = guest.Close()
}

// The header of an SSH stream names a host on port 22 and nothing else.
func TestInjectorHeaderSSH(t *testing.T) {
	good := InjectorHeader{RunID: testRunID, Scheme: SchemeSSH, Host: sshHost, Port: 22}
	b, err := good.Marshal()
	if err != nil {
		t.Fatal(err)
	}
	if h, err := UnmarshalInjectorHeader(b); err != nil || h != good {
		t.Fatalf("%+v, %v", h, err)
	}
	for name, f := range map[string]func(*InjectorHeader){
		"port 443":       func(h *InjectorHeader) { h.Port = 443 },
		"tls on port 22": func(h *InjectorHeader) { h.Scheme = SchemeBypass },
		"rule":           func(h *InjectorHeader) { h.RuleID = "git" },
		"slot":           func(h *InjectorHeader) { h.RuleID, h.Slot = "git", "key" },
		"address":        func(h *InjectorHeader) { h.Host = "192.0.2.1" },
		"ipv6 address":   func(h *InjectorHeader) { h.Host = "2001:db8::1" },
	} {
		h := good
		f(&h)
		if _, err := h.Marshal(); !errors.Is(err, ErrInjectorHeader) {
			t.Errorf("%s: marshal %v", name, err)
		}
	}
	// The same on the reading side, on bytes changed after Marshal.
	bad := bytes.Clone(b)
	bad[injectorPrefixBytes], bad[injectorPrefixBytes+1] = 1, 187 // port 443
	if _, err := UnmarshalInjectorHeader(bad); !errors.Is(err, ErrInjectorHeader) {
		t.Errorf("ssh on 443: %v", err)
	}
	tlsHead, err := InjectorHeader{RunID: testRunID, Scheme: SchemeBypass, Host: sshHost, Port: 443}.Marshal()
	if err != nil {
		t.Fatal(err)
	}
	tlsHead[injectorPrefixBytes], tlsHead[injectorPrefixBytes+1] = 0, 22
	if _, err := UnmarshalInjectorHeader(tlsHead); !errors.Is(err, ErrInjectorHeader) {
		t.Errorf("tls on 22: %v", err)
	}
}
