package inject

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"slices"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/netcheck"
	"github.com/iRavenIO/aviary/gateway/internal/proxy"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// overallLimit is the bound of one request's dial and handshake together.
const overallLimit = DialTimeout + HandshakeTimeout

// TestFallbackDroppedIPv6Path: both IPv6 addresses take the
// ClientHello and never answer, with no reset. Each handshake gets only its
// own share of the limit, so the IPv4 address still serves, inside the
// overall limit. The overall limits keep their real values.
func TestFallbackDroppedIPv6Path(t *testing.T) {
	e, f := fallbackEnv(t, map[string]string{v6First: actSilent, v6Second: actSilent, v4First: actServe},
		v6First, v6Second, v4First)
	e.srv.handshakeAttempt = 100 * time.Millisecond
	e.start(wire.ModeAllowlist)
	began := time.Now()
	out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
	if took := time.Since(began); took >= overallLimit {
		t.Fatalf("took %v, the limit is %v", took, overallLimit)
	}
	if status(t, out) != 200 {
		t.Fatalf("answer %q", out)
	}
	if r := oneRecord(t, e); r.Address != v4First {
		t.Fatalf("record address %q", r.Address)
	}
	if dials, _ := f.seen(); !slices.Equal(dials, []string{v6First, v4First}) {
		t.Fatalf("dials %v", dials)
	}
}

// TestFallbackLostSYN: the IPv6 connect never completes. It
// gets only its own share of the dial limit, and the IPv4 address serves.
func TestFallbackLostSYN(t *testing.T) {
	e, f := fallbackEnv(t, map[string]string{v6First: actHang, v4First: actServe}, v6First, v4First)
	e.srv.dialAttemptTimeout = 100 * time.Millisecond
	e.start(wire.ModeAllowlist)
	out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
	if status(t, out) != 200 {
		t.Fatalf("answer %q", out)
	}
	if r := oneRecord(t, e); r.Address != v4First {
		t.Fatalf("record address %q", r.Address)
	}
	if dials, _ := f.seen(); !slices.Equal(dials, []string{v6First, v4First}) {
		t.Fatalf("dials %v", dials)
	}
}

// TestBypassFallsBackToIPv4: the bypass dial puts IPv4
// next after an IPv6 address fails, and a hung IPv6 connect gets only its
// own share of the limit.
func TestBypassFallsBackToIPv4(t *testing.T) {
	for name, act := range map[string]string{"refused": actRefuse, "lost SYN": actHang} {
		t.Run(name, func(t *testing.T) {
			payload := "\x16\x03\x01 opaque"
			up := &rawUpstream{want: len(payload), reply: "pong"}
			f, _ := newFakeNet(t, map[string]string{v6First: act})
			dial := func(ctx context.Context, g *netcheck.Guard, network, address string) (net.Conn, error) {
				host, _, _ := net.SplitHostPort(address)
				if host == v6First {
					return f.dial(ctx, g, network, address)
				}
				f.mu.Lock()
				f.dials = append(f.dials, host)
				f.mu.Unlock()
				return up.dial(ctx, g, network, address)
			}
			e := newEnv(t, nil, envOptions{dial: dial, lookup: lookupOf(v6First, v6Second, v4First)})
			e.srv.dialAttemptTimeout = 100 * time.Millisecond
			e.startBypass(wire.ModeOpen, []string{"*.example.test"}, nil)
			out := doBypass(e, bypassHeader(apiHost, 443), payload)
			if out != string(proxy.BypassOpen)+"pong" {
				t.Fatalf("answer %q", out)
			}
			if err := e.stop(); err != nil {
				t.Fatal(err)
			}
			if dials, _ := f.seen(); !slices.Equal(dials, []string{v6First, v4First}) {
				t.Fatalf("dials %v", dials)
			}
		})
	}
}

// TestRetryRuleIsAnAllowList: only known network errors are
// retried; a TLS fault, a context end and any unknown error are not.
func TestRetryRuleIsAnAllowList(t *testing.T) {
	sysErr := func(op string, e syscall.Errno) error { return os.NewSyscallError(op, e) }
	for name, c := range map[string]struct {
		err  error
		want bool
	}{
		"write not connected": {&net.OpError{Op: "write", Net: "tcp", Err: sysErr("write", syscall.ENOTCONN)}, true},
		"read reset":          {&net.OpError{Op: "read", Net: "tcp", Err: sysErr("read", syscall.ECONNRESET)}, true},
		"dial refused":        {&net.OpError{Op: "dial", Net: "tcp", Err: sysErr("connect", syscall.ECONNREFUSED)}, true},
		"eof":                 {io.EOF, true},
		"wrapped broken pipe": {fmt.Errorf("handshake: %w", syscall.EPIPE), true},
		"remote alert":        {&net.OpError{Op: "remote error", Err: errors.New("tls: protocol version not supported")}, false},
		"local alert":         {&net.OpError{Op: "local error", Err: errors.New("tls: unexpected message")}, false},
		"unknown op":          {&net.OpError{Op: "future op", Net: "tcp", Err: sysErr("x", syscall.ECONNRESET)}, false},
		"certificate":         {&tls.CertificateVerificationError{Err: x509.UnknownAuthorityError{}}, false},
		"name mismatch":       {x509.HostnameError{Host: "a.test"}, false},
		"unknown authority":   {x509.UnknownAuthorityError{}, false},
		"deadline":            {context.DeadlineExceeded, false},
		"plain error":         {errors.New("tls: server selected unsupported protocol version"), false},
	} {
		if got := retryableNetErr(c.err); got != c.want {
			t.Errorf("%s: retryable %v, want %v", name, got, c.want)
		}
	}
}
