package tlsmint

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"net"
	"strings"
	"sync"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/ca"
)

var t0 = time.Date(2026, 12, 2, 10, 0, 0, 0, time.UTC)

type clock struct {
	mu sync.Mutex
	t  time.Time
}

func (c *clock) now() time.Time  { c.mu.Lock(); defer c.mu.Unlock(); return c.t }
func (c *clock) set(t time.Time) { c.mu.Lock(); c.t = t; c.mu.Unlock() }

func setup(t *testing.T) (*ca.CA, *Minter, *clock) {
	t.Helper()
	c, err := ca.New("run_test", t0, nil)
	if err != nil {
		t.Fatal(err)
	}
	clk := &clock{t: t0}
	m, err := New(c, WithClock(clk.now))
	if err != nil {
		t.Fatal(err)
	}
	return c, m, clk
}

func pool(c *ca.CA) *x509.CertPool {
	p := x509.NewCertPool()
	p.AddCert(c.Certificate())
	return p
}

func TestCanonicalHostName(t *testing.T) {
	good := map[string]string{
		"api.anthropic.com":              "api.anthropic.com",
		"API.Anthropic.COM":              "api.anthropic.com",
		"anthropic.aviary.internal":      "anthropic.aviary.internal",
		"localhost.example.com":          "localhost.example.com",
		"a.localhostx":                   "a.localhostx",
		"a.0xg1":                         "a.0xg1",
		"a.x0":                           "a.x0",
		"xn--bcher-kva.example":          "xn--bcher-kva.example",
		"a-b.c0":                         "a-b.c0",
		"1.example.com":                  "1.example.com",
		strings.Repeat("a", 63) + ".com": strings.Repeat("a", 63) + ".com",
	}
	for in, want := range good {
		got, err := CanonicalHostName(in)
		if err != nil || got != want {
			t.Errorf("CanonicalHostName(%q) = %q, %v; want %q", in, got, err, want)
		}
	}
	long := strings.Repeat(strings.Repeat("a", 62)+".", 4) + "com" // 255 bytes
	bad := map[string]error{
		"":                               ErrHostEmpty,
		long:                             ErrHostTooLong,
		"1.2.3.4":                        ErrHostIP,
		"::1":                            ErrHostIP,
		"[::1]":                          ErrHostIP,
		"::ffff:127.0.0.1":               ErrHostIP,
		"fe80::1%en0":                    ErrHostIP,
		"0x7f.1":                         ErrHostNumericTL,
		"a.0x1f":                         ErrHostNumericTL,
		"A.0X1F":                         ErrHostNumericTL,
		"0x":                             ErrHostNumericTL,
		"a.0xdeadbeef":                   ErrHostNumericTL,
		"localhost":                      ErrHostLocal,
		"LocalHost":                      ErrHostLocal,
		"x.localhost":                    ErrHostLocal,
		"a.b.LOCALHOST":                  ErrHostLocal,
		"127.1":                          ErrHostNumericTL,
		"2130706433":                     ErrHostNumericTL,
		"*.example.com":                  ErrHostWildcard,
		"a.*.com":                        ErrHostWildcard,
		"example.com.":                   ErrHostTrailDot,
		".example.com":                   ErrHostLabel,
		"a..com":                         ErrHostLabel,
		"-a.com":                         ErrHostLabel,
		"a-.com":                         ErrHostLabel,
		strings.Repeat("a", 64) + ".com": ErrHostLabel,
		"a_b.com":                        ErrHostByte,
		"a b.com":                        ErrHostByte,
		"a\x00.com":                      ErrHostByte,
		"a\n.com":                        ErrHostByte,
		"a\x7f.com":                      ErrHostByte,
		"bücher.example":                 ErrHostByte,
		"a.com:443":                      ErrHostByte,
		"a.com/x":                        ErrHostByte,
		"user@a.com":                     ErrHostByte,
		"\xff.com":                       ErrHostByte,
	}
	for in, want := range bad {
		if _, err := CanonicalHostName(in); !errors.Is(err, want) {
			t.Errorf("CanonicalHostName(%q) = %v; want %v", in, err, want)
		}
	}
}

func TestLeafVerifiesAgainstCA(t *testing.T) {
	c, m, _ := setup(t)
	cert, err := m.Leaf("Api.Example.com")
	if err != nil {
		t.Fatal(err)
	}
	leaf := cert.Leaf
	if leaf.IsCA {
		t.Error("leaf is a CA")
	}
	if len(leaf.DNSNames) != 1 || leaf.DNSNames[0] != "api.example.com" || len(leaf.IPAddresses) != 0 {
		t.Errorf("SANs %v %v", leaf.DNSNames, leaf.IPAddresses)
	}
	if leaf.NotAfter.After(c.Certificate().NotAfter) {
		t.Error("leaf outlives CA")
	}
	if _, err := leaf.Verify(x509.VerifyOptions{
		DNSName: "api.example.com", Roots: pool(c), CurrentTime: t0,
		KeyUsages: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}); err != nil {
		t.Fatalf("verify: %v", err)
	}
	if _, err := leaf.Verify(x509.VerifyOptions{DNSName: "other.example.com", Roots: pool(c), CurrentTime: t0}); err == nil {
		t.Error("leaf verified for another name")
	}
}

func TestLeafRefusesBadNames(t *testing.T) {
	_, m, _ := setup(t)
	for _, n := range []string{"", "10.0.0.1", "::1", "*.example.com", "a..b", "a\x00b.com", "é.com", "x.com.",
		"localhost", "x.localhost", "a.0x1f", "a.123"} {
		if _, err := m.Leaf(n); err == nil {
			t.Errorf("Leaf(%q) minted", n)
		}
	}
	if m.Len() != 0 {
		t.Errorf("cache holds %d after refusals", m.Len())
	}
}

// TestCAExcludesIPLeaves shows the CA name constraint: a leaf with an IP address, signed directly
// with the CA key (as a leaked key would), does not verify.
func TestCAExcludesIPLeaves(t *testing.T) {
	c, _, _ := setup(t)
	signer, _ := c.Signer()
	k, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	serial, _ := ca.Serial(nil)
	tmpl := &x509.Certificate{
		SerialNumber: serial, NotBefore: t0.Add(-time.Minute), NotAfter: t0.Add(time.Hour),
		IPAddresses: []net.IP{net.ParseIP("10.0.0.1")},
		ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, c.Certificate(), &k.PublicKey, signer)
	if err != nil {
		t.Fatal(err)
	}
	leaf, _ := x509.ParseCertificate(der)
	if _, err := leaf.Verify(x509.VerifyOptions{DNSName: "10.0.0.1", Roots: pool(c), CurrentTime: t0}); err == nil {
		t.Fatal("IP leaf verified under the run CA")
	}
}

// TestLeafCannotSign shows path length 0: a certificate signed by a leaf does not verify.
func TestLeafCannotSign(t *testing.T) {
	c, m, _ := setup(t)
	lc, _ := m.Leaf("a.example.com")
	k, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	serial, _ := ca.Serial(nil)
	tmpl := &x509.Certificate{
		SerialNumber: serial, NotBefore: t0.Add(-time.Minute), NotAfter: t0.Add(time.Hour),
		DNSNames: []string{"b.example.com"}, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, lc.Leaf, &k.PublicKey, lc.PrivateKey)
	if err != nil {
		t.Fatal(err)
	}
	sub, _ := x509.ParseCertificate(der)
	inter := x509.NewCertPool()
	inter.AddCert(lc.Leaf)
	if _, err := sub.Verify(x509.VerifyOptions{
		DNSName: "b.example.com", Roots: pool(c), Intermediates: inter, CurrentTime: t0,
	}); err == nil {
		t.Fatal("certificate signed by a leaf verified")
	}
}

func TestCacheHitAndBound(t *testing.T) {
	_, m, _ := setup(t)
	a1, _ := m.Leaf("a.example.com")
	a2, _ := m.Leaf("A.EXAMPLE.COM")
	if a1 != a2 {
		t.Error("cache missed for the same name")
	}
	for i := 0; i < MaxCachedLeaves+10; i++ {
		if _, err := m.Leaf(fmt.Sprintf("h%d.example.com", i)); err != nil {
			t.Fatal(err)
		}
	}
	if m.Len() != MaxCachedLeaves {
		t.Errorf("cache holds %d, bound %d", m.Len(), MaxCachedLeaves)
	}
	a3, _ := m.Leaf("a.example.com")
	if a3 == a1 {
		t.Error("oldest leaf was not evicted")
	}
}

func TestCacheConcurrent(t *testing.T) {
	_, m, _ := setup(t)
	var wg sync.WaitGroup
	got := make([]*tls.Certificate, 16)
	for i := range got {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			got[i], _ = m.Leaf("same.example.com")
		}(i)
	}
	wg.Wait()
	if m.Len() != 1 {
		t.Errorf("cache holds %d", m.Len())
	}
}

func TestRenewAndCAExpiry(t *testing.T) {
	c, m, clk := setup(t)
	caEnd := c.Certificate().NotAfter
	// Minted inside the CA's clock skew window, the leaf ends before the CA does, so it is
	// renewed RenewBefore before it expires.
	clk.set(t0.Add(-ca.ClockSkew / 2))
	a1, err := m.Leaf("a.example.com")
	if err != nil {
		t.Fatal(err)
	}
	if !a1.Leaf.NotAfter.Before(caEnd) {
		t.Fatalf("leaf ends %v, CA %v; want earlier", a1.Leaf.NotAfter, caEnd)
	}
	clk.set(a1.Leaf.NotAfter.Add(-RenewBefore / 2))
	a2, err := m.Leaf("a.example.com")
	if err != nil {
		t.Fatal(err)
	}
	if a2 == a1 || !a2.Leaf.NotAfter.Equal(caEnd) {
		t.Error("leaf not renewed or not capped at the CA's end")
	}
	clk.set(caEnd.Add(time.Second))
	if _, err := m.Leaf("a.example.com"); !errors.Is(err, ErrCAExpired) {
		t.Errorf("after CA expiry: %v", err)
	}
	clk.set(c.Certificate().NotBefore.Add(-time.Second))
	if _, err := m.Leaf("b.example.com"); !errors.Is(err, ErrCAExpired) {
		t.Errorf("before CA start: %v", err)
	}
}

// TestLeafKeptAtCAEnd is the A-10 negative test: in the CA's last RenewBefore, a leaf that already
// ends at the CA's NotAfter is served from the cache until it expires, not minted again on every
// call.
func TestLeafKeptAtCAEnd(t *testing.T) {
	c, m, clk := setup(t)
	caEnd := c.Certificate().NotAfter
	a1, err := m.Leaf("a.example.com")
	if err != nil {
		t.Fatal(err)
	}
	if !a1.Leaf.NotAfter.Equal(caEnd) {
		t.Fatalf("leaf ends %v, CA %v", a1.Leaf.NotAfter, caEnd)
	}
	for _, d := range []time.Duration{RenewBefore, RenewBefore / 2, time.Minute, time.Second} {
		clk.set(caEnd.Add(-d))
		for i := 0; i < 5; i++ {
			got, err := m.Leaf("A.example.com")
			if err != nil {
				t.Fatalf("%v before CA end: %v", d, err)
			}
			if got != a1 {
				t.Fatalf("%v before CA end: leaf replaced", d)
			}
		}
	}
	m.mu.Lock()
	n := m.mints
	m.mu.Unlock()
	if n != 1 {
		t.Errorf("minted %d leaves; want 1", n)
	}
	// At the CA's end the cached leaf has expired and is not served.
	clk.set(caEnd)
	if got, err := m.Leaf("a.example.com"); !errors.Is(err, ErrCAExpired) || got != nil {
		t.Errorf("at CA end: %v", err)
	}
	if m.Len() != 0 {
		t.Errorf("expired leaf still cached")
	}
}

func TestNewRefusesDroppedCA(t *testing.T) {
	c, _ := ca.New("run_x", t0, nil)
	c.Drop()
	if _, err := New(c); !errors.Is(err, ca.ErrDropped) {
		t.Errorf("New on dropped CA: %v", err)
	}
}

func TestServerConfigRefusesBadName(t *testing.T) {
	_, m, _ := setup(t)
	for _, n := range []string{"", "10.0.0.1", "*.a.com"} {
		if _, err := m.ServerConfig(n); err == nil {
			t.Errorf("ServerConfig(%q) accepted", n)
		}
	}
}

// handshake runs a TLS handshake over an in-memory pipe and returns both sides' errors.
func handshake(t *testing.T, srv *tls.Config, cli *tls.Config) (string, error, error) {
	t.Helper()
	a, b := net.Pipe()
	defer func() { _ = a.Close(); _ = b.Close() }()
	_ = a.SetDeadline(time.Now().Add(10 * time.Second))
	_ = b.SetDeadline(time.Now().Add(10 * time.Second))
	s := tls.Server(a, srv)
	cl := tls.Client(b, cli)
	errc := make(chan error, 1)
	go func() {
		err := s.Handshake()
		if err != nil {
			_ = a.Close()
		}
		errc <- err
	}()
	cerr := cl.Handshake()
	if cerr != nil {
		_ = b.Close()
	}
	serr := <-errc
	return cl.ConnectionState().NegotiatedProtocol, serr, cerr
}

func TestServerConfigHandshake(t *testing.T) {
	c, m, _ := setup(t)
	srv, err := m.ServerConfig("api.example.com")
	if err != nil {
		t.Fatal(err)
	}
	if srv.MinVersion != tls.VersionTLS12 {
		t.Errorf("MinVersion %x", srv.MinVersion)
	}
	now := func() time.Time { return t0 }
	base := func() *tls.Config {
		return &tls.Config{RootCAs: pool(c), ServerName: "api.example.com", Time: now, NextProtos: []string{"h2", "http/1.1"}}
	}

	proto, serr, cerr := handshake(t, srv, base())
	if serr != nil || cerr != nil || proto != "h2" {
		t.Fatalf("good handshake: proto %q server %v client %v", proto, serr, cerr)
	}

	h1 := base()
	h1.NextProtos = []string{"http/1.1"}
	if proto, serr, cerr = handshake(t, srv, h1); serr != nil || cerr != nil || proto != "http/1.1" {
		t.Fatalf("http/1.1: %q %v %v", proto, serr, cerr)
	}

	tls12 := base()
	tls12.MaxVersion = tls.VersionTLS12
	if _, serr, cerr = handshake(t, srv, tls12); serr != nil || cerr != nil {
		t.Fatalf("TLS 1.2: %v %v", serr, cerr)
	}

	old := base()
	old.MinVersion, old.MaxVersion = tls.VersionTLS10, tls.VersionTLS11
	if _, serr, _ = handshake(t, srv, old); serr == nil {
		t.Error("TLS 1.1 accepted")
	}

	other := base()
	other.ServerName = "evil.example.com"
	if _, serr, _ = handshake(t, srv, other); !errors.Is(serr, ErrSNIMismatch) {
		t.Errorf("SNI mismatch: %v", serr)
	}

	noSNI := base()
	noSNI.ServerName = ""
	noSNI.InsecureSkipVerify = true
	if _, serr, _ = handshake(t, srv, noSNI); !errors.Is(serr, ErrNoSNI) {
		t.Errorf("no SNI: %v", serr)
	}

	upper := base()
	upper.ServerName = "API.example.com"
	if _, serr, cerr = handshake(t, srv, upper); serr != nil || cerr != nil {
		t.Errorf("upper-case SNI: %v %v", serr, cerr)
	}
}
