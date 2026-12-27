package inject

import (
	"bytes"
	"context"
	"io"
	"net"
	"net/netip"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/netcheck"
	"github.com/iRavenIO/aviary/gateway/internal/proxy"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// Tests of the bypass list in av-injector.

// rawUpstream accepts dials and keeps the bytes each one receives. It reads
// want bytes, answers reply and closes.
type rawUpstream struct {
	mu    sync.Mutex
	dials []string
	got   bytes.Buffer
	want  int
	reply string
	wg    sync.WaitGroup
}

func (u *rawUpstream) dial(_ context.Context, _ *netcheck.Guard, _, address string) (net.Conn, error) {
	client, server := net.Pipe()
	u.mu.Lock()
	u.dials = append(u.dials, address)
	u.mu.Unlock()
	u.wg.Add(1)
	go func() {
		defer u.wg.Done()
		defer func() { _ = server.Close() }()
		_ = server.SetDeadline(time.Now().Add(10 * time.Second))
		buf := make([]byte, u.want)
		n, _ := io.ReadFull(server, buf)
		u.mu.Lock()
		u.got.Write(buf[:n])
		u.mu.Unlock()
		_, _ = io.WriteString(server, u.reply)
	}()
	return client, nil
}

func (u *rawUpstream) seen() ([]string, string) {
	u.wg.Wait()
	u.mu.Lock()
	defer u.mu.Unlock()
	return append([]string(nil), u.dials...), u.got.String()
}

// startBypass sends config, the block parts and a start with the test
// rules, the given bypass list and deny list.
func (e *env) startBypass(mode string, bypass, deny []string, parts ...wire.BlockRanges) {
	e.t.Helper()
	cfg := testConfig()
	if len(parts) > 0 {
		cfg.BlockRanges = parts[0].Total
	}
	e.send(cfg)
	for _, p := range parts {
		e.send(p)
	}
	st := testStart(mode)
	st.Policy.Bypass = bypass
	// A valid plan holds no rule with a credential or a limit for a host of
	// the list: such a test rule becomes host-wide.
	for i, r := range st.Policy.Rules {
		if wire.BypassConflict(r, bypass) != "" {
			st.Policy.Rules[i] = wire.Rule{ID: r.ID, Protocol: r.Protocol, Host: r.Host, MaxRequestBytes: wire.DefaultMaxRequestBytes}
		}
	}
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

func bypassHeader(host string, port int) proxy.InjectorHeader {
	return proxy.InjectorHeader{RunID: testRunID, Scheme: proxy.SchemeBypass, Host: host, Port: port}
}

// doBypass sends one bypass stream: the header, then payload.
func doBypass(e *env, h proxy.InjectorHeader, payload string) string {
	e.t.Helper()
	b, err := h.Marshal()
	if err != nil {
		e.t.Fatal(err)
	}
	return e.doRaw(append(b, payload...))
}

// The guest bytes reach the upstream unchanged: no credential, no header,
// even for bytes that hold a placeholder of the run; the answer comes back after the open verdict. The record is
// metadata only with the reason bypass, and nothing else is recorded.
func TestBypassRelaysBytesUnchanged(t *testing.T) {
	payload := "\x16\x03\x01 not a request; authorization: Bearer " + apiPlaceholder + "\r\n"
	up := &rawUpstream{want: len(payload), reply: "pong"}
	var asked []string
	var askedMu sync.Mutex
	lookup := func(_ context.Context, _, host string) ([]netip.Addr, error) {
		askedMu.Lock()
		asked = append(asked, host)
		askedMu.Unlock()
		return []netip.Addr{netip.MustParseAddr(testUpstreamAddr)}, nil
	}
	e := newEnv(t, nil, envOptions{dial: up.dial, lookup: lookup})
	e.startBypass(wire.ModeOpen, []string{"*.example.test"}, nil)
	out := doBypass(e, bypassHeader(apiHost, 443), payload)
	if out != string(proxy.BypassOpen)+"pong" {
		t.Fatalf("answer %q", out)
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	dials, got := up.seen()
	if got != payload {
		t.Fatalf("upstream got %q", got)
	}
	// Only the header's name is resolved, and only its answer is dialled.
	askedMu.Lock()
	defer askedMu.Unlock()
	if len(dials) != 1 || dials[0] != testUpstreamAddr+":443" || len(asked) != 1 || asked[0] != apiHost {
		t.Fatalf("dials %v, names resolved %v", dials, asked)
	}
	recs := e.recordList()
	if len(recs) != 1 {
		t.Fatalf("records %+v", recs)
	}
	r, ok := recs[0].(wire.Connection)
	if !ok {
		t.Fatalf("record %T", recs[0])
	}
	if r.Visibility != wire.VisibilityMetadataOnly || r.Reason != proxy.ReasonBypass ||
		r.Status != wire.StatusCompleted || r.Name != apiHost || r.Port != 443 || r.Protocol != "https" ||
		r.RuleID != "" || r.BytesUp != uint64(len(payload)) || r.BytesDown != 4 {
		t.Fatalf("record %+v", r)
	}
}

// Every refusal answers the refused verdict, dials nothing and records a
// blocked connection.
func TestBypassRefusals(t *testing.T) {
	cases := []struct {
		label  string
		mode   string
		bypass []string
		deny   []string
		head   proxy.InjectorHeader
		reason string
	}{
		{"not on the list", wire.ModeOpen, []string{"*.other.test"}, nil, bypassHeader(apiHost, 443), "not on the bypass list"},
		{"no list", wire.ModeOpen, nil, nil, bypassHeader(apiHost, 443), "not on the bypass list"},
		{"denied", wire.ModeOpen, []string{"*.example.test"}, []string{apiHost}, bypassHeader(apiHost, 443), "always-blocked"},
		{"allowlist, not allowed", wire.ModeAllowlist, []string{"*.example.test"}, nil, bypassHeader("free.example.test", 443), "no rule matches"},
	}
	for _, tc := range cases {
		t.Run(tc.label, func(t *testing.T) {
			up := &rawUpstream{want: 1}
			e := newEnv(t, nil, envOptions{dial: up.dial})
			e.startBypass(tc.mode, tc.bypass, tc.deny)
			out := doBypass(e, tc.head, "hello")
			if out != string(proxy.BypassRefused) {
				t.Fatalf("answer %q", out)
			}
			if err := e.stop(); err != nil {
				t.Fatal(err)
			}
			if dials, _ := up.seen(); len(dials) != 0 {
				t.Fatalf("dials %v", dials)
			}
			cs := e.connections()
			if len(cs) != 1 || cs[0].Status != wire.StatusBlocked || cs[0].Visibility != wire.VisibilityBlocked ||
				!strings.Contains(cs[0].Reason, tc.reason) {
				t.Fatalf("records %+v", cs)
			}
		})
	}
}

// In allowlist mode a host of the list that a rule allows on 443 is relayed.
func TestBypassAllowlistAllowed(t *testing.T) {
	up := &rawUpstream{want: 2, reply: "ok"}
	e := newEnv(t, nil, envOptions{dial: up.dial})
	e.startBypass(wire.ModeAllowlist, []string{"*.example.test"}, nil)
	if out := doBypass(e, bypassHeader(plainHost, 443), "hi"); out != string(proxy.BypassOpen)+"ok" {
		t.Fatalf("answer %q", out)
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
}

// A header for a bypass host on any port but 443 is refused on read: the
// header form allows only 443.
func TestBypassHeaderOffPortRefused(t *testing.T) {
	up := &rawUpstream{want: 1}
	e := newEnv(t, nil, envOptions{dial: up.dial})
	e.startBypass(wire.ModeOpen, []string{"*.example.test"}, nil)
	for _, port := range []int{80, 8443} {
		h := bypassHeader(apiHost, port)
		if _, err := h.Marshal(); err == nil {
			t.Fatalf("port %d accepted", port)
		}
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	if dials, _ := up.seen(); len(dials) != 0 {
		t.Fatalf("dials %v", dials)
	}
}

// A bypass host whose address the firewall blocks is not dialled.
func TestBypassFirewallBlocks(t *testing.T) {
	up := &rawUpstream{want: 1}
	e := newEnv(t, nil, envOptions{dial: up.dial, lookup: lookupOf("203.0.113.7")})
	e.startBypass(wire.ModeOpen, []string{"*.example.test"}, nil, testBlocks)
	if out := doBypass(e, bypassHeader(apiHost, 443), "hello"); out != string(proxy.BypassRefused) {
		t.Fatalf("answer %q", out)
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	if dials, _ := up.seen(); len(dials) != 0 {
		t.Fatalf("dials %v", dials)
	}
	r := firewallRecord(t, e)
	if r.Status != wire.StatusBlocked || r.Reason != "firewall-address" || r.Address != "203.0.113.7" {
		t.Fatalf("record %+v", r)
	}
}

// Domain fronting: whatever name the bytes carry, only the name of the
// header is resolved and only its address is dialled.
func TestBypassDomainFronting(t *testing.T) {
	var mu sync.Mutex
	var asked []string
	lookup := func(_ context.Context, _, host string) ([]netip.Addr, error) {
		mu.Lock()
		asked = append(asked, host)
		mu.Unlock()
		if host == apiHost {
			return []netip.Addr{netip.MustParseAddr("198.51.100.4")}, nil
		}
		return []netip.Addr{netip.MustParseAddr("198.51.100.99")}, nil
	}
	payload := "GET / HTTP/1.1\r\nHost: fronted.other.test\r\n\r\n"
	up := &rawUpstream{want: len(payload), reply: "ok"}
	e := newEnv(t, nil, envOptions{dial: up.dial, lookup: lookup})
	e.startBypass(wire.ModeOpen, []string{"*.example.test"}, nil, testBlocks)
	if out := doBypass(e, bypassHeader(apiHost, 443), payload); out != string(proxy.BypassOpen)+"ok" {
		t.Fatalf("answer %q", out)
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	dials, _ := up.seen()
	mu.Lock()
	defer mu.Unlock()
	if len(dials) != 1 || dials[0] != "198.51.100.4:443" {
		t.Fatalf("dials %v", dials)
	}
	for _, h := range asked {
		if h != apiHost {
			t.Fatalf("resolved %q", h)
		}
	}
	cs := e.connections()
	// The address comes from the upstream's remote address, as on the normal
	// path; a pipe has none, so the dial above is the check.
	if len(cs) != 1 || cs[0].Name != apiHost || cs[0].SNI != apiHost {
		t.Fatalf("records %+v", cs)
	}
}
