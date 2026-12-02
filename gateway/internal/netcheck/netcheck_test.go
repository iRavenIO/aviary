package netcheck

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"sync"
	"testing"
)

func noLocal() ([]netip.Addr, error) { return nil, nil }

func TestGuardRefuses(t *testing.T) {
	g := &Guard{LocalAddrs: noLocal}
	for _, s := range []string{
		"127.0.0.1",
		"169.254.0.1",
		"10.0.0.1",
		"::ffff:127.0.0.1",
		"0.0.0.0",
		"127.255.255.254",
		"224.0.0.251",
		"240.0.0.1",
		"255.255.255.255",
		"172.16.0.1",
		"172.31.255.255",
		"192.168.1.1",
		"100.64.0.1",
		"::",
		"::1",
		"fe80::1",
		"fe80::1%en0",
		"ff02::1",
		"fd00::1",
		"::ffff:10.0.0.1",
		"::127.0.0.1",
		"64:ff9b::7f00:1",
		"64:ff9b::a00:1",
		"64:ff9b:1::1",
		"2002:7f00:1::1",
		"2002:c0a8:101::1",
	} {
		if err := g.Check(netip.MustParseAddr(s)); !errors.Is(err, ErrBlocked) {
			t.Errorf("%s: got %v, want a refusal", s, err)
		}
	}
}

func TestGuardAllowsPublic(t *testing.T) {
	g := &Guard{LocalAddrs: noLocal}
	for _, s := range []string{
		"185.125.190.37",
		"8.8.8.8",
		"172.32.0.1",
		"100.128.0.1",
		"2620:2d:4000:1::17",
		"64:ff9b::808:808",
		"2002:808:808::1",
	} {
		if err := g.Check(netip.MustParseAddr(s)); err != nil {
			t.Errorf("%s: got %v, want allowed", s, err)
		}
	}
}

// openAll opens every range allowPrivate may open.
func openAll(t *testing.T) []netip.Prefix {
	t.Helper()
	p, err := ParseAllowPrivate([]string{"10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "fc00::/7"})
	if err != nil {
		t.Fatal(err)
	}
	return p
}

// TestA7FormsRefusedWithAllowPrivate checks that no address form of amendment
// A7 is opened, even when every private range is opened.
func TestA7FormsRefusedWithAllowPrivate(t *testing.T) {
	g := &Guard{LocalAddrs: noLocal, AllowPrivate: openAll(t)}
	for _, c := range []struct{ form, addr string }{
		{"IPv4-mapped loopback", "::ffff:127.0.0.1"},
		{"IPv4-mapped private", "::ffff:10.0.0.1"},
		{"IPv4-mapped link-local", "::ffff:169.254.169.254"},
		{"IPv4-compatible loopback", "::127.0.0.1"},
		{"IPv4-compatible private", "::192.168.1.1"},
		{"NAT64 loopback", "64:ff9b::7f00:1"},
		{"NAT64 private", "64:ff9b::a00:1"},
		{"NAT64 link-local", "64:ff9b::a9fe:a9fe"},
		{"NAT64 local-use", "64:ff9b:1::808:808"},
		{"6to4 loopback", "2002:7f00:1::1"},
		{"6to4 private", "2002:c0a8:101::1"},
		{"6to4 CGNAT", "2002:6440:1::1"},
		{"zero network", "0.0.0.0"},
		{"zero network host", "0.1.2.3"},
		{"broadcast", "255.255.255.255"},
		{"reserved", "240.0.0.1"},
		{"link-local IPv4", "169.254.0.1"},
		{"cloud metadata", "169.254.169.254"},
		{"link-local IPv6", "fe80::1"},
		{"link-local IPv6 with zone", "fe80::1%en0"},
		{"loopback IPv4", "127.0.0.1"},
		{"loopback IPv4 range", "127.1.2.3"},
		{"loopback IPv6", "::1"},
		{"CGNAT", "100.64.0.1"},
		{"CGNAT top", "100.127.255.254"},
		{"multicast IPv4", "224.0.0.251"},
		{"multicast IPv4 top", "239.255.255.255"},
		{"multicast IPv6", "ff02::1"},
		{"multicast IPv6 global", "ff0e::1"},
		{"unspecified IPv6", "::"},
		{"IPv4-mapped unspecified", "::ffff:0.0.0.0"},
	} {
		if err := g.Check(netip.MustParseAddr(c.addr)); !errors.Is(err, ErrBlocked) {
			t.Errorf("%s (%s): got %v, want a refusal", c.form, c.addr, err)
		}
	}
}

func TestAllowPrivateOpensOnlyNamedRange(t *testing.T) {
	allow, err := ParseAllowPrivate([]string{"10.1.0.0/16", "192.168.5.7", "fd12::/16"})
	if err != nil {
		t.Fatal(err)
	}
	g := &Guard{LocalAddrs: noLocal, AllowPrivate: allow}
	for _, s := range []string{"10.1.0.1", "10.1.255.254", "192.168.5.7", "fd12::1", "8.8.8.8"} {
		if err := g.Check(netip.MustParseAddr(s)); err != nil {
			t.Errorf("%s: got %v, want allowed", s, err)
		}
	}
	for _, s := range []string{
		"10.0.0.1", "10.2.0.1", "192.168.5.8", "172.16.0.1", "fd13::1", "fc00::1",
		"100.64.0.1", "127.0.0.1", "::ffff:10.1.0.1", "64:ff9b::a01:1", "2002:a01:1::1",
	} {
		if err := g.Check(netip.MustParseAddr(s)); !errors.Is(err, ErrBlocked) {
			t.Errorf("%s: got %v, want a refusal", s, err)
		}
	}
}

func TestAllowPrivateRefusesNonPrivateEntries(t *testing.T) {
	for _, s := range []string{
		"0.0.0.0/0", "::/0", "8.0.0.0/7", "10.0.0.0/7", "172.0.0.0/8", "192.168.0.0/15",
		"127.0.0.0/8", "127.0.0.1", "169.254.0.0/16", "100.64.0.0/10", "224.0.0.0/4",
		"fc00::/6", "fe80::/10", "::1", "::ffff:10.0.0.0/104", "::ffff:10.0.0.1",
		"8.8.8.8", "10.0.0.1%en0", "not a range", "",
	} {
		if p, err := ParseAllowPrivate([]string{s}); !errors.Is(err, ErrNotPrivate) {
			t.Errorf("ParseAllowPrivate(%q): got %v, %v; want ErrNotPrivate", s, p, err)
		}
		p, perr := netip.ParsePrefix(s)
		if perr != nil {
			continue
		}
		// A bad entry set directly fails every check, public addresses too.
		g := &Guard{LocalAddrs: noLocal, AllowPrivate: []netip.Prefix{p}}
		for _, a := range []string{"8.8.8.8", "10.0.0.1", "127.0.0.1"} {
			if err := g.Check(netip.MustParseAddr(a)); !errors.Is(err, ErrBlocked) {
				t.Errorf("entry %s, %s: got %v, want a refusal", s, a, err)
			}
		}
	}
	if err := ValidateAllowPrivate([]netip.Prefix{{}}); !errors.Is(err, ErrNotPrivate) {
		t.Errorf("zero prefix: got %v, want ErrNotPrivate", err)
	}
}

func TestAllowPrivateNeverOpensOwnAddresses(t *testing.T) {
	own := netip.MustParseAddr("192.168.1.5")
	g := &Guard{
		LocalAddrs:   func() ([]netip.Addr, error) { return []netip.Addr{own}, nil },
		AllowPrivate: openAll(t),
	}
	for _, s := range []string{"192.168.1.5", "::ffff:192.168.1.5"} {
		if err := g.Check(netip.MustParseAddr(s)); !errors.Is(err, ErrBlocked) {
			t.Errorf("%s: got %v, want a refusal", s, err)
		}
	}
	if err := g.Check(netip.MustParseAddr("192.168.1.6")); err != nil {
		t.Errorf("192.168.1.6: got %v, want allowed", err)
	}
}

func TestGuardRefusesOwnAddresses(t *testing.T) {
	calls := 0
	g := &Guard{LocalAddrs: func() ([]netip.Addr, error) {
		calls++
		return []netip.Addr{netip.MustParseAddr("203.0.113.7"), netip.MustParseAddr("2001:db8::7")}, nil
	}}
	for _, s := range []string{"203.0.113.7", "::ffff:203.0.113.7", "2002:cb00:7107::1", "2001:db8::7"} {
		if err := g.Check(netip.MustParseAddr(s)); !errors.Is(err, ErrBlocked) {
			t.Errorf("%s: got %v, want a refusal", s, err)
		}
	}
	if err := g.Check(netip.MustParseAddr("203.0.113.8")); err != nil {
		t.Errorf("203.0.113.8: got %v, want allowed", err)
	}
	if calls != 5 {
		t.Errorf("own addresses read %d times, want once per check (5)", calls)
	}
}

func TestGuardFailsClosed(t *testing.T) {
	g := &Guard{LocalAddrs: func() ([]netip.Addr, error) { return nil, errors.New("no interfaces") }}
	if err := g.Check(netip.MustParseAddr("8.8.8.8")); !errors.Is(err, ErrBlocked) {
		t.Fatalf("got %v, want a refusal", err)
	}
}

func TestControlRefusesOtherNetworks(t *testing.T) {
	g := &Guard{LocalAddrs: noLocal}
	if err := g.Control("udp4", "8.8.8.8:53", nil); !errors.Is(err, ErrBlocked) {
		t.Fatalf("udp: got %v, want a refusal", err)
	}
	if err := g.Control("tcp4", "not an address", nil); !errors.Is(err, ErrBlocked) {
		t.Fatalf("bad address: got %v, want a refusal", err)
	}
	if err := g.Control("tcp4", "8.8.8.8:443", nil); err != nil {
		t.Fatalf("public: got %v, want allowed", err)
	}
}

// fakeNet is a resolver and a dialer that never touch the network. The dialer
// runs the guard's Control first, as the real dialer does just before the
// connect, and records each address it was asked to connect to.
type fakeNet struct {
	mu       sync.Mutex
	answers  [][]netip.Addr // one answer per lookup; the last one repeats
	lookups  []string       // the network of each lookup
	dialled  []string
	connects []string // addresses that passed Control
}

func (f *fakeNet) lookup(_ context.Context, network, _ string) ([]netip.Addr, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	i := len(f.lookups)
	f.lookups = append(f.lookups, network)
	if i >= len(f.answers) {
		i = len(f.answers) - 1
	}
	return f.answers[i], nil
}

func (f *fakeNet) guard(g *Guard) *Guard {
	g.LookupNetIP = f.lookup
	g.dial = func(_ context.Context, network, address string) (net.Conn, error) {
		f.mu.Lock()
		f.dialled = append(f.dialled, address)
		f.mu.Unlock()
		ap, err := netip.ParseAddrPort(address)
		if err != nil {
			return nil, err
		}
		n := "tcp4"
		if ap.Addr().Is6() {
			n = "tcp6"
		}
		if err := g.Control(n, address, nil); err != nil {
			return nil, err
		}
		f.mu.Lock()
		f.connects = append(f.connects, address)
		f.mu.Unlock()
		a, b := net.Pipe()
		_ = b.Close()
		return a, nil
	}
	return g
}

func addrs(s ...string) []netip.Addr {
	out := make([]netip.Addr, 0, len(s))
	for _, v := range s {
		out = append(out, netip.MustParseAddr(v))
	}
	return out
}

// TestDialRefusesMixedAnswer: one blocked address in an answer refuses the
// whole connection, whatever its position, and nothing is dialled.
func TestDialRefusesMixedAnswer(t *testing.T) {
	for _, answer := range [][]netip.Addr{
		addrs("93.184.216.34", "127.0.0.1"),
		addrs("10.0.0.1", "93.184.216.34"),
		addrs("93.184.216.34", "::ffff:169.254.169.254"),
		addrs("2606:2800:220:1::1", "fe80::1"),
		addrs("93.184.216.34", "64:ff9b::7f00:1"),
		addrs("93.184.216.34", "100.64.0.1"),
	} {
		f := &fakeNet{answers: [][]netip.Addr{answer}}
		g := f.guard(&Guard{LocalAddrs: noLocal})
		conn, err := g.DialContext(context.Background(), "tcp", "example.test:443")
		if err == nil {
			_ = conn.Close()
		}
		if !errors.Is(err, ErrBlocked) {
			t.Errorf("%v: got %v, want a refusal", answer, err)
		}
		if len(f.dialled) != 0 {
			t.Errorf("%v: dialled %v, want nothing", answer, f.dialled)
		}
	}
}

// TestDialRebind: the name is resolved once and the checked address is the
// one dialled, so a rebind to loopback after the check is never used.
func TestDialRebind(t *testing.T) {
	f := &fakeNet{answers: [][]netip.Addr{addrs("93.184.216.34"), addrs("127.0.0.1")}}
	g := f.guard(&Guard{LocalAddrs: noLocal})
	conn, err := g.DialContext(context.Background(), "tcp", "example.test:443")
	if err != nil {
		t.Fatalf("got %v, want a connection", err)
	}
	_ = conn.Close()
	if len(f.lookups) != 1 {
		t.Errorf("resolved %d times, want once", len(f.lookups))
	}
	if len(f.connects) != 1 || f.connects[0] != "93.184.216.34:443" {
		t.Errorf("connected to %v, want only the checked 93.184.216.34:443", f.connects)
	}
}

// TestDialRereadsOwnAddressesAtConnect: an address that becomes one of the
// Mac's own between the check and the connect is refused at the connect.
func TestDialRereadsOwnAddressesAtConnect(t *testing.T) {
	calls := 0
	target := netip.MustParseAddr("203.0.113.9")
	f := &fakeNet{answers: [][]netip.Addr{{target}}}
	g := f.guard(&Guard{LocalAddrs: func() ([]netip.Addr, error) {
		calls++
		if calls == 1 {
			return nil, nil
		}
		return []netip.Addr{target}, nil
	}})
	conn, err := g.DialContext(context.Background(), "tcp", "example.test:443")
	if err == nil {
		_ = conn.Close()
	}
	if !errors.Is(err, ErrBlocked) {
		t.Fatalf("got %v, want a refusal", err)
	}
	if len(f.connects) != 0 {
		t.Fatalf("connected to %v, want nothing", f.connects)
	}
	if calls != 2 {
		t.Fatalf("own addresses read %d times, want 2 (check and connect)", calls)
	}
}

func TestDialAllowPrivateByName(t *testing.T) {
	allow, err := ParseAllowPrivate([]string{"10.0.0.0/8"})
	if err != nil {
		t.Fatal(err)
	}
	// The resolver reports an A answer as an IPv4-mapped address.
	f := &fakeNet{answers: [][]netip.Addr{addrs("::ffff:10.0.0.5")}}
	g := f.guard(&Guard{LocalAddrs: noLocal, AllowPrivate: allow})
	conn, err := g.DialContext(context.Background(), "tcp4", "db.internal.test:5432")
	if err != nil {
		t.Fatalf("got %v, want a connection", err)
	}
	_ = conn.Close()
	if len(f.connects) != 1 || f.connects[0] != "10.0.0.5:5432" {
		t.Errorf("connected to %v, want 10.0.0.5:5432", f.connects)
	}
	if f.lookups[0] != "ip4" {
		t.Errorf("looked up %q, want ip4 for tcp4", f.lookups[0])
	}
	// Without the entry the same name is refused.
	f2 := &fakeNet{answers: [][]netip.Addr{addrs("::ffff:10.0.0.5")}}
	g2 := f2.guard(&Guard{LocalAddrs: noLocal})
	if _, err := g2.DialContext(context.Background(), "tcp", "db.internal.test:5432"); !errors.Is(err, ErrBlocked) {
		t.Errorf("without allowPrivate: got %v, want a refusal", err)
	}
}

func TestDialRefusesBadInput(t *testing.T) {
	f := &fakeNet{answers: [][]netip.Addr{nil}}
	g := f.guard(&Guard{LocalAddrs: noLocal})
	ctx := context.Background()
	for _, c := range []struct{ network, address string }{
		{"udp", "8.8.8.8:53"},
		{"ip4", "8.8.8.8"},
		{"unix", "/tmp/x"},
		{"tcp", "no port"},
		{"tcp", "127.0.0.1:80"},
		{"tcp", "[::ffff:127.0.0.1]:80"},
		{"tcp", "[fe80::1%en0]:80"},
		{"tcp", "0.0.0.0:80"},
	} {
		if _, err := g.DialContext(ctx, c.network, c.address); !errors.Is(err, ErrBlocked) {
			t.Errorf("%s %s: got %v, want a refusal", c.network, c.address, err)
		}
	}
	if len(f.lookups) != 0 || len(f.dialled) != 0 {
		t.Errorf("looked up %v and dialled %v, want nothing", f.lookups, f.dialled)
	}
	// An empty answer is an error and dials nothing.
	if _, err := g.DialContext(ctx, "tcp", "empty.test:443"); err == nil {
		t.Error("empty answer: got a connection, want an error")
	}
	if len(f.dialled) != 0 {
		t.Errorf("dialled %v, want nothing", f.dialled)
	}
}

// TestDialRefusesLoopback dials a real local listener through the guard.
// The connection must never reach it.
func TestDialRefusesLoopback(t *testing.T) {
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = ln.Close() }()
	accepted := make(chan struct{}, 1)
	go func() {
		c, err := ln.Accept()
		if err == nil {
			_ = c.Close()
			accepted <- struct{}{}
		}
	}()
	g := &Guard{LocalAddrs: noLocal}
	conn, err := g.DialContext(context.Background(), "tcp", ln.Addr().String())
	if err == nil {
		_ = conn.Close()
		t.Fatal("dial to 127.0.0.1 succeeded")
	}
	if !errors.Is(err, ErrBlocked) {
		t.Fatalf("got %v, want ErrBlocked", err)
	}
	// The dialer's Control refuses it too, without the pre-check.
	conn, err = g.Dialer().DialContext(context.Background(), "tcp", ln.Addr().String())
	if err == nil {
		_ = conn.Close()
		t.Fatal("Dialer to 127.0.0.1 succeeded")
	}
	if !errors.Is(err, ErrBlocked) {
		t.Fatalf("Dialer: got %v, want ErrBlocked", err)
	}
	select {
	case <-accepted:
		t.Fatal("the listener accepted a connection")
	default:
	}
}
