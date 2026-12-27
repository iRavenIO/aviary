package inject

import (
	"context"
	"io"
	"net"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/netcheck"
	"github.com/iRavenIO/aviary/gateway/internal/proxy"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// Tests of SSH on port 22 in av-injector.

const sshHost = "api.example.test"

func gitRule(port int) wire.Rule {
	return wire.Rule{ID: "git", Protocol: "http", Host: sshHost, Port: port, MaxRequestBytes: wire.DefaultMaxRequestBytes}
}

func (e *env) startSSH(mode string, deny []string, rules ...wire.Rule) {
	e.t.Helper()
	e.send(testConfig())
	st := testStart(mode)
	st.Policy.Rules = rules
	if deny != nil {
		st.Policy.Deny = deny
	}
	e.send(st)
	deadline := time.Now().Add(5 * time.Second)
	for e.srv.st.Load() == nil {
		if time.Now().After(deadline) {
			e.t.Fatal("injector did not start")
		}
		time.Sleep(time.Millisecond)
	}
}

func sshHeader() proxy.InjectorHeader {
	return proxy.InjectorHeader{RunID: testRunID, Scheme: proxy.SchemeSSH, Host: sshHost, Port: 22}
}

// The bytes reach the upstream unchanged, and the one record is metadata.
func TestSSHRelayAndRecord(t *testing.T) {
	const sent, reply = "SSH-2.0-client\r\n\x00\x01\xff", "SSH-2.0-server\r\n\xfe\x00"
	up := &rawUpstream{want: len(sent), reply: reply}
	e := newEnv(t, nil, envOptions{dial: up.dial, lookup: lookupOf("203.0.113.7")})
	e.startSSH(wire.ModeAllowlist, nil, gitRule(22))
	if out := doBypass(e, sshHeader(), sent); out != string(proxy.BypassOpen)+reply {
		t.Fatalf("answer %q", out)
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	dials, got := up.seen()
	if len(dials) != 1 || dials[0] != "203.0.113.7:22" || got != sent {
		t.Fatalf("dials %v, upstream got %q", dials, got)
	}
	recs := e.connections()
	if len(recs) != 1 {
		t.Fatalf("records %+v", recs)
	}
	r := recs[0]
	if r.Protocol != "ssh" || r.Visibility != wire.VisibilityMetadataOnly || r.Name != sshHost || r.SNI != "" ||
		r.Port != 22 || r.BytesUp != uint64(len(sent)) || r.BytesDown != uint64(len(reply)) ||
		r.Status != wire.StatusCompleted || r.Reason != proxy.ReasonSSH || r.RuleID != "" || r.EndTs < r.StartTs {
		t.Fatalf("record %+v", r)
	}
}

// A server that speaks before it has read anything is relayed too.
func TestSSHServerSpeaksFirst(t *testing.T) {
	const sent, banner = "SSH-2.0-client\r\n", "SSH-2.0-server\r\n"
	got := make(chan string, 1)
	dial := func(context.Context, *netcheck.Guard, string, string) (net.Conn, error) {
		client, server := net.Pipe()
		go func() {
			defer func() { _ = server.Close() }()
			read := make(chan struct{})
			go func() {
				defer close(read)
				b := make([]byte, len(sent))
				n, _ := io.ReadFull(server, b)
				got <- string(b[:n])
			}()
			_, _ = io.WriteString(server, banner)
			<-read
		}()
		return client, nil
	}
	e := newEnv(t, nil, envOptions{dial: dial, lookup: lookupOf("203.0.113.7")})
	e.startSSH(wire.ModeOpen, nil)
	if out := doBypass(e, sshHeader(), sent); out != string(proxy.BypassOpen)+banner {
		t.Fatalf("answer %q", out)
	}
	if s := <-got; s != sent {
		t.Fatalf("upstream got %q", s)
	}
}

// av-injector decides on its own: what it refuses is not dialled, whatever
// av-proxy let through. A private address is refused by the guard.
func TestSSHRefusedByTheInjector(t *testing.T) {
	for name, tc := range map[string]struct {
		mode    string
		deny    []string
		rules   []wire.Rule
		address string
		reason  string
	}{
		"no rule":       {wire.ModeAllowlist, nil, nil, "203.0.113.7", proxy.ReasonSSHRefused},
		"rule no port":  {wire.ModeAllowlist, nil, []wire.Rule{gitRule(0)}, "203.0.113.7", proxy.ReasonSSHRefused},
		"rule port 443": {wire.ModeAllowlist, nil, []wire.Rule{gitRule(443)}, "203.0.113.7", proxy.ReasonSSHRefused},
		"denied":        {wire.ModeOpen, []string{sshHost}, nil, "203.0.113.7", proxy.ReasonSSHRefused},
		"blocked":       {wire.ModeBlocked, nil, []wire.Rule{gitRule(22)}, "203.0.113.7", proxy.ReasonSSHRefused},
		"private":       {wire.ModeOpen, nil, nil, "10.0.0.5", ReasonUpstreamRefused},
	} {
		t.Run(name, func(t *testing.T) {
			up := &rawUpstream{want: 1}
			e := newEnv(t, nil, envOptions{dial: up.dial, lookup: lookupOf(tc.address)})
			e.startSSH(tc.mode, tc.deny, tc.rules...)
			if out := doBypass(e, sshHeader(), "SSH-2.0-x\r\n"); out != string(proxy.BypassRefused) {
				t.Fatalf("answer %q", out)
			}
			if err := e.stop(); err != nil {
				t.Fatal(err)
			}
			if dials, _ := up.seen(); len(dials) != 0 {
				t.Fatalf("dials %v", dials)
			}
			recs := e.connections()
			if len(recs) != 1 || recs[0].Status != wire.StatusBlocked || recs[0].Protocol != "ssh" {
				t.Fatalf("records %+v", recs)
			}
			mustHave := tc.reason
			if len(recs[0].Reason) < len(mustHave) || recs[0].Reason[:len(mustHave)] != mustHave {
				t.Fatalf("reason %q", recs[0].Reason)
			}
		})
	}
}
