package netstack_test

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"os"
	"testing"
	"time"

	"github.com/insomniacslk/dhcp/dhcpv4"
	"gitlab.com/koushamad/aviary/gateway/internal/netstack"
	"gitlab.com/koushamad/aviary/gateway/internal/netstack/netstacktest"
)

func guestMAC(t *testing.T) net.HardwareAddr {
	t.Helper()
	mac, err := net.ParseMAC(netstacktest.GuestMAC)
	if err != nil {
		t.Fatal(err)
	}
	return mac
}

// discover sends a DHCP discover and returns the reply.
func discover(t *testing.T, conn net.Conn, mac net.HardwareAddr) *dhcpv4.DHCPv4 {
	t.Helper()
	m, err := dhcpv4.NewDiscovery(mac)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := conn.Write(netstacktest.DHCPFrame(mac, m)); err != nil {
		t.Fatal(err)
	}
	reply, err := netstacktest.ReadDHCP(conn, 5*time.Second)
	if err != nil {
		t.Fatalf("no DHCP reply: %v", err)
	}
	if reply.TransactionID != m.TransactionID {
		t.Fatalf("reply for transaction %v, want %v", reply.TransactionID, m.TransactionID)
	}
	return reply
}

func TestDiscoverGetsAnOfferWithTheFixedLease(t *testing.T) {
	_, conn := netstacktest.Start(t, nil)
	mac := guestMAC(t)
	offer := discover(t, conn, mac)
	if got := offer.MessageType(); got != dhcpv4.MessageTypeOffer {
		t.Fatalf("message type %v, want offer", got)
	}
	checkLease(t, offer)
}

func checkLease(t *testing.T, m *dhcpv4.DHCPv4) {
	t.Helper()
	if got := m.YourIPAddr.String(); got != netstack.GuestIP {
		t.Errorf("address %s, want %s", got, netstack.GuestIP)
	}
	if got := net.IP(m.SubnetMask()).String(); got != "255.255.255.0" {
		t.Errorf("subnet mask %s, want 255.255.255.0", got)
	}
	if r := m.Router(); len(r) != 1 || r[0].String() != netstack.GatewayIP {
		t.Errorf("router %v, want %s", r, netstack.GatewayIP)
	}
	if d := m.DNS(); len(d) != 1 || d[0].String() != netstack.GatewayIP {
		t.Errorf("DNS %v, want %s", d, netstack.GatewayIP)
	}
	if s := m.ServerIdentifier(); s == nil || s.String() != netstack.GatewayIP {
		t.Errorf("server %v, want %s", s, netstack.GatewayIP)
	}
}

func TestRequestGetsAnAckWithTheFixedLease(t *testing.T) {
	_, conn := netstacktest.Start(t, nil)
	mac := guestMAC(t)
	offer := discover(t, conn, mac)
	req, err := dhcpv4.NewRequestFromOffer(offer)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := conn.Write(netstacktest.DHCPFrame(mac, req)); err != nil {
		t.Fatal(err)
	}
	ack, err := netstacktest.ReadDHCP(conn, 5*time.Second)
	if err != nil {
		t.Fatalf("no DHCP ack: %v", err)
	}
	if got := ack.MessageType(); got != dhcpv4.MessageTypeAck {
		t.Fatalf("message type %v, want ack", got)
	}
	checkLease(t, ack)
}

func TestBadFramesAreDroppedAndCounted(t *testing.T) {
	n, conn := netstacktest.Start(t, nil)
	mac := guestMAC(t)
	other := net.HardwareAddr{0x02, 0, 0, 0xaa, 0xbb, 0x02}

	short := []byte{1, 2, 3}
	long := netstacktest.EthernetFrame(netstacktest.Broadcast, mac, 0x0800, make([]byte, netstack.MTU+1))
	m, err := dhcpv4.NewDiscovery(other)
	if err != nil {
		t.Fatal(err)
	}
	foreign := netstacktest.DHCPFrame(other, m)
	for _, frame := range [][]byte{{}, short, long, foreign} {
		if _, err := conn.Write(frame); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := netstacktest.ReadDHCP(conn, 500*time.Millisecond); err == nil {
		t.Fatal("a discover from another MAC address got a reply")
	}
	// The netstack still serves the VM after the bad frames.
	discover(t, conn, mac)
	d := n.Counters()
	if got := d.Get(netstack.KindShortFrame); got != 2 {
		t.Errorf("short frames %d, want 2 (an empty one and a 3-byte one)", got)
	}
	if got := d.Get(netstack.KindLongFrame); got != 1 {
		t.Errorf("long frames %d, want 1", got)
	}
	if got := d.Get(netstack.KindForeignFrame); got != 1 {
		t.Errorf("foreign frames %d, want 1", got)
	}
}

func TestNoServiceBeyondDHCP(t *testing.T) {
	n, conn := netstacktest.Start(t, nil)
	g := netstacktest.NewGuest(t, conn)

	// DNS at the gateway gets no answer.
	if _, err := g.ExchangeUDP(netstack.GatewayIP+":53", []byte("query"), 500*time.Millisecond); !errors.Is(err, os.ErrDeadlineExceeded) {
		t.Errorf("DNS at the gateway: got %v, want no answer", err)
	}
	// TCP to a public address is neither relayed nor reset: the SYN is dropped.
	ctx, cancel := context.WithTimeout(context.Background(), 700*time.Millisecond)
	defer cancel()
	c, err := g.DialTCP(ctx, "203.0.113.10:443")
	if err == nil {
		_ = c.Close()
		t.Fatal("a TCP connection to 203.0.113.10:443 was made")
	}
	if ctx.Err() == nil {
		t.Errorf("TCP dial ended with %v before the timeout; want the SYN dropped", err)
	}
	deadline := time.Now().Add(5 * time.Second)
	for n.OtherDestinations() == 0 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if n.OtherDestinations() == 0 {
		t.Error("the dropped SYN to 203.0.113.10 was not counted")
	}
	// TCP to the gateway itself is dropped by the TCP handler.
	ctx2, cancel2 := context.WithTimeout(context.Background(), 700*time.Millisecond)
	defer cancel2()
	if c, err := g.DialTCP(ctx2, netstack.GatewayIP+":80"); err == nil {
		_ = c.Close()
		t.Fatal("a TCP connection to the gateway was made")
	} else if ctx2.Err() == nil {
		t.Errorf("TCP to the gateway ended with %v before the timeout; want the SYN dropped", err)
	}
	if n.Counters().Get(netstack.KindTCP) == 0 {
		t.Error("the dropped SYN to the gateway was not counted")
	}
	if n.Counters().Get(netstack.KindUDP) == 0 {
		t.Error("the dropped DNS query was not counted")
	}
}

// TestServeEndsWhenTheLinkFails: a read error on the VM's socket ends Serve
// with that error. A peer that closes its end shows as such an error once the
// netstack writes to it.
func TestServeEndsWhenTheLinkFails(t *testing.T) {
	n, err := netstack.New(netstack.Config{GuestMAC: netstacktest.GuestMAC})
	if err != nil {
		t.Fatal(err)
	}
	host, _ := netstacktest.SocketPair(t)
	done := make(chan error, 1)
	go func() { done <- n.Serve(context.Background(), host) }()
	time.Sleep(50 * time.Millisecond)
	_ = host.SetReadDeadline(time.Now())
	select {
	case err := <-done:
		if err == nil {
			t.Error("Serve returned no error after the link failed")
		}
	case <-time.After(5 * time.Second):
		t.Fatal("Serve did not return after the link failed")
	}
	if err := n.Serve(context.Background(), host); err == nil {
		t.Error("a second Serve was accepted")
	}
}

func TestConfigRefusesABadMAC(t *testing.T) {
	for _, mac := range []string{"", "not a mac", "02:00:00:aa:bb:01:02:03"} {
		if _, err := netstack.New(netstack.Config{GuestMAC: mac}); err == nil {
			t.Errorf("MAC %q was accepted", mac)
		}
	}
	if _, err := netstack.New(netstack.Config{GuestMAC: "02:00:00:AA:BB:01"}); err != nil {
		t.Errorf("an upper-case MAC was refused: %v", err)
	}
}

func TestStaticLeaseUsesTheNormalisedMAC(t *testing.T) {
	n, err := netstack.New(netstack.Config{GuestMAC: "02:00:00:AA:BB:01"})
	if err != nil {
		t.Fatal(err)
	}
	host, conn := netstacktest.SocketPair(t)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- n.Serve(ctx, host) }()
	defer func() {
		cancel()
		<-done
	}()
	offer := discover(t, conn, guestMAC(t))
	if got := offer.YourIPAddr; !got.Equal(net.IP(netip.MustParseAddr(netstack.GuestIP).AsSlice())) {
		t.Fatalf("address %s, want %s", got, netstack.GuestIP)
	}
}
