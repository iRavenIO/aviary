package inject

import (
	"context"
	"crypto/tls"
	"io"
	"net"
	"os"
	"slices"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/netcheck"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// The injector tries the next allowed address when one fails with a
// network error, and refuses at once on a certificate or TLS fault.

const (
	v6First  = "2a00:1450:4001:80b::200e"
	v6Second = "2a00:1450:4001:80b::200f"
	v4First  = "198.51.100.20"
	v4Second = "198.51.100.21"
)

// How the fake network answers a dial of one address.
const (
	actServe    = "serve"     // the test upstream answers
	actRefuse   = "refuse"    // the connect fails
	actNotConn  = "not-conn"  // the connect returns, the first write fails
	actBadCert  = "bad-cert"  // a server with a certificate of another name
	actAlert    = "alert"     // a server that sends a TLS alert
	actHang     = "hang"      // the connect waits until its context ends
	actSilent   = "silent"    // the connect returns, the server never answers
	actNoAction = "unplanned" // a dial the test did not expect
)

// fakeNet dials by address: each literal gets the action of plan.
type fakeNet struct {
	t    *testing.T
	up   *upstream
	bad  *upstream
	cert tls.Certificate
	plan map[string]string

	mu        sync.Mutex
	dials     []string
	deadlines []time.Time
}

func newFakeNet(t *testing.T, plan map[string]string) (*fakeNet, *certs) {
	c := newCerts(t)
	return &fakeNet{t: t, up: &upstream{cert: &c.good}, bad: &upstream{cert: &c.other}, cert: c.good, plan: plan}, c
}

func (f *fakeNet) dial(ctx context.Context, g *netcheck.Guard, network, address string) (net.Conn, error) {
	host, _, err := net.SplitHostPort(address)
	if err != nil {
		return nil, err
	}
	dl, _ := ctx.Deadline()
	f.mu.Lock()
	f.dials = append(f.dials, host)
	f.deadlines = append(f.deadlines, dl)
	f.mu.Unlock()
	act, ok := f.plan[host]
	if !ok {
		act = actNoAction
	}
	switch act {
	case actServe:
		return f.up.dial(ctx, g, network, address)
	case actBadCert:
		return f.bad.dial(ctx, g, network, address)
	case actRefuse:
		return nil, &net.OpError{Op: "dial", Net: "tcp", Err: os.NewSyscallError("connect", syscall.ECONNREFUSED)}
	case actNotConn:
		c, s := net.Pipe()
		_ = s.Close()
		return notConnConn{c}, nil
	case actAlert:
		c, s := net.Pipe()
		go func() {
			aw := newAsyncWriteConn(s)
			defer func() { _ = aw.Close() }()
			// Only TLS 1.1 is offered; the client asks for 1.2 or later, so
			// the server sends a protocol_version alert.
			ts := tls.Server(aw, &tls.Config{Certificates: []tls.Certificate{f.cert},
				MinVersion: tls.VersionTLS10, MaxVersion: tls.VersionTLS11}) //nolint:gosec // the test needs an old version
			_ = ts.Handshake()
		}()
		return c, nil
	case actHang:
		<-ctx.Done()
		return nil, &net.OpError{Op: "dial", Net: "tcp", Err: ctx.Err()}
	case actSilent:
		c, s := net.Pipe()
		go func() { _, _ = io.Copy(io.Discard, s); _ = s.Close() }()
		return c, nil
	}
	f.t.Errorf("unplanned dial of %s", address)
	return nil, &net.OpError{Op: "dial", Net: "tcp", Err: os.NewSyscallError("connect", syscall.ECONNREFUSED)}
}

func (f *fakeNet) seen() ([]string, []time.Time) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return slices.Clone(f.dials), slices.Clone(f.deadlines)
}

// notConnConn is a socket whose connect seemed to work: every write fails
// with "socket is not connected", as on a broken IPv6 path.
type notConnConn struct{ net.Conn }

func (c notConnConn) Write([]byte) (int, error) {
	return 0, &net.OpError{Op: "write", Net: "tcp", Err: os.NewSyscallError("write", syscall.ENOTCONN)}
}

// fallbackEnv runs a Server on the fake network with a resolver that
// answers addrs in this order.
func fallbackEnv(t *testing.T, plan map[string]string, addrs ...string) (*env, *fakeNet) {
	f, c := newFakeNet(t, plan)
	e := newEnv(t, nil, envOptions{dial: f.dial, lookup: lookupOf(addrs...), roots: c.roots})
	return e, f
}

// oneRecord stops the run and returns its one connection record.
func oneRecord(t *testing.T, e *env) wire.Connection {
	t.Helper()
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	cs := e.connections()
	if len(cs) != 1 {
		t.Fatalf("records: %+v", cs)
	}
	return cs[0]
}

// TestFallbackAfterBrokenIPv6Write: the first IPv6 address connects and its
// first write fails; the IPv4 address comes next (before the second IPv6
// one) and serves. The record names the address that served, and no
// attempt passes the shared dial limit.
func TestFallbackAfterBrokenIPv6Write(t *testing.T) {
	e, f := fallbackEnv(t, map[string]string{v6First: actNotConn, v6Second: actServe, v4First: actServe},
		v6First, v6Second, v4First)
	e.start(wire.ModeAllowlist)
	out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
	if status(t, out) != 200 {
		t.Fatalf("answer %q", out)
	}
	r := oneRecord(t, e)
	dials, deadlines := f.seen()
	if !slices.Equal(dials, []string{v6First, v4First}) {
		t.Fatalf("dials %v", dials)
	}
	if r.Address != v4First {
		t.Fatalf("record address %q", r.Address)
	}
	// The last attempt has what is left of the shared limit; an earlier one
	// has its own share of it, never more.
	if deadlines[0].IsZero() || deadlines[1].IsZero() || deadlines[0].After(deadlines[1]) {
		t.Fatalf("an attempt passed the shared dial limit: %v", deadlines)
	}
	if !strings.Contains(string(e.logs.Bytes()), "upstream address failed") {
		t.Fatalf("failed attempt not logged: %s", string(e.logs.Bytes()))
	}
}

// TestFallbackPlainHTTP: without TLS a failed connect goes to the next
// address.
func TestFallbackPlainHTTP(t *testing.T) {
	f, _ := newFakeNet(t, map[string]string{v4First: actRefuse, v4Second: actServe})
	f.up = &upstream{}
	e := newEnv(t, nil, envOptions{dial: f.dial, lookup: lookupOf(v4First, v4Second)})
	e.start(wire.ModeAllowlist)
	out := e.do(header("http", plainHost, 80, ruleOpen, ""), plainGet)
	if status(t, out) != 200 {
		t.Fatalf("answer %q", out)
	}
	if r := oneRecord(t, e); r.Address != v4Second {
		t.Fatalf("record address %q", r.Address)
	}
	if dials, _ := f.seen(); !slices.Equal(dials, []string{v4First, v4Second}) {
		t.Fatalf("dials %v", dials)
	}
}

// TestFallbackNeverOnATLSFault: a certificate of another name or a TLS
// alert from the server refuses at once; the next address is never dialled.
func TestFallbackNeverOnATLSFault(t *testing.T) {
	for _, act := range []string{actBadCert, actAlert} {
		t.Run(act, func(t *testing.T) {
			e, f := fallbackEnv(t, map[string]string{v4First: act, v4Second: actServe}, v4First, v4Second)
			e.start(wire.ModeAllowlist)
			out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
			if status(t, out) != 502 || !strings.Contains(out, ReasonUpstreamTLS) {
				t.Fatalf("answer %q", out)
			}
			_ = oneRecord(t, e)
			if dials, _ := f.seen(); !slices.Equal(dials, []string{v4First}) {
				t.Fatalf("a TLS fault was retried: dials %v", dials)
			}
			if strings.Contains(f.up.got(), "authorization") {
				t.Fatal("request head sent")
			}
		})
	}
}

// TestFallbackAllAddressesFail: when every address fails the refusal is as
// before: the TLS reason for https, the dial reason for a connect.
func TestFallbackAllAddressesFail(t *testing.T) {
	for name, c := range map[string]struct {
		scheme, act, reason string
	}{
		"https write": {"https", actNotConn, ReasonUpstreamTLS},
		"https dial":  {"https", actRefuse, ReasonUpstreamDial},
		"http dial":   {"http", actRefuse, ReasonUpstreamDial},
	} {
		t.Run(name, func(t *testing.T) {
			e, f := fallbackEnv(t, map[string]string{v6First: c.act, v4First: c.act}, v6First, v4First)
			e.start(wire.ModeAllowlist)
			port := 443
			if c.scheme == "http" {
				port = 80
			}
			out := e.do(header(c.scheme, plainHost, port, ruleOpen, ""), plainGet)
			if status(t, out) != 502 || !strings.Contains(out, c.reason) {
				t.Fatalf("answer %q", out)
			}
			_ = oneRecord(t, e)
			if dials, _ := f.seen(); !slices.Equal(dials, []string{v6First, v4First}) {
				t.Fatalf("dials %v", dials)
			}
		})
	}
}

// TestFallbackNeverDialsAFirewallBlockedAddress: with the firewall on, a
// blocked answer is dropped and never dialled, also when the address
// before it fails.
func TestFallbackNeverDialsAFirewallBlockedAddress(t *testing.T) {
	e, f := fallbackEnv(t, map[string]string{v4First: actNotConn, v4Second: actServe},
		v4First, "203.0.113.7", v4Second)
	e.startWithBlocks(wire.ModeAllowlist, testBlocks)
	out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
	if status(t, out) != 200 {
		t.Fatalf("answer %q", out)
	}
	if r := oneRecord(t, e); r.Address != v4Second {
		t.Fatalf("record address %q", r.Address)
	}
	if dials, _ := f.seen(); !slices.Equal(dials, []string{v4First, v4Second}) {
		t.Fatalf("dials %v", dials)
	}
}

// TestFallbackGuardWithoutFirewall: without firewall ranges every answer is
// still checked by the guard first; one private answer refuses the whole
// connection and nothing is dialled.
func TestFallbackGuardWithoutFirewall(t *testing.T) {
	e, f := fallbackEnv(t, map[string]string{v4First: actNotConn}, v4First, "10.1.2.3")
	e.start(wire.ModeAllowlist)
	out := e.do(header("https", plainHost, 443, ruleOpen, ""), plainGet)
	if status(t, out) != 403 || !strings.Contains(out, ReasonUpstreamRefused) {
		t.Fatalf("answer %q", out)
	}
	_ = oneRecord(t, e)
	if dials, _ := f.seen(); len(dials) != 0 {
		t.Fatalf("dials %v", dials)
	}
}
