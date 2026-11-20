package netcheck

import (
	"context"
	"errors"
	"net"
	"net/netip"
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
	select {
	case <-accepted:
		t.Fatal("the listener accepted a connection")
	default:
	}
}
