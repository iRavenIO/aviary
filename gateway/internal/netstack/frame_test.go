package netstack

import (
	"bytes"
	"context"
	"errors"
	"net"
	"net/netip"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/wire"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/header"
)

var (
	testGuest, _ = net.ParseMAC("02:00:00:aa:bb:01")
	testGW, _    = net.ParseMAC(GatewayMAC)
	testOther, _ = net.ParseMAC("02:00:00:aa:bb:99")
)

// ipFrame builds an IPv4 frame from the guest with a valid checksum, then
// lets edit change the IP packet and fixes the checksum again unless keep.
func ipFrame(src, dst string, proto uint8, body []byte, edit func(header.IPv4)) []byte {
	total := header.IPv4MinimumSize + len(body)
	p := make([]byte, total)
	ip := header.IPv4(p)
	ip.Encode(&header.IPv4Fields{
		TotalLength: uint16(total), TTL: 64, Protocol: proto,
		SrcAddr: tcpip.AddrFrom4(netip.MustParseAddr(src).As4()),
		DstAddr: tcpip.AddrFrom4(netip.MustParseAddr(dst).As4()),
	})
	copy(p[header.IPv4MinimumSize:], body)
	if edit != nil {
		edit(ip)
	}
	ip.SetChecksum(0)
	ip.SetChecksum(^ip.CalculateChecksum())
	return ethFrame(testGW, testGuest, header.IPv4ProtocolNumber, p)
}

func udpBody(sport, dport uint16, n int) []byte {
	b := make([]byte, header.UDPMinimumSize+n)
	header.UDP(b).Encode(&header.UDPFields{SrcPort: sport, DstPort: dport, Length: uint16(len(b))})
	return b
}

func tcpBody() []byte {
	b := make([]byte, header.TCPMinimumSize)
	header.TCP(b).Encode(&header.TCPFields{SrcPort: 40000, DstPort: 443, DataOffset: header.TCPMinimumSize, Flags: header.TCPFlagSyn})
	return b
}

func icmpBody(typ header.ICMPv4Type, code header.ICMPv4Code) []byte {
	b := make([]byte, header.ICMPv4MinimumSize+4)
	icmp := header.ICMPv4(b)
	icmp.SetType(typ)
	icmp.SetCode(code)
	return b
}

func TestClassifyFrame(t *testing.T) {
	g, gw := GuestIP, GatewayIP
	badSum := ipFrame(g, "203.0.113.10", 6, tcpBody(), nil)
	badSum[header.EthernetMinimumSize+10] ^= 0xff
	shortUDP := udpBody(5000, 53, 0)
	header.UDP(shortUDP).SetLength(200)
	badOff := tcpBody()
	badOff[12] = 0x10 // a data offset of 4 bytes
	cases := []struct {
		name  string
		frame []byte
		want  string
	}{
		{"TCP from the guest", ipFrame(g, "203.0.113.10", 6, tcpBody(), nil), ""},
		{"DNS from the guest", ipFrame(g, "8.8.8.8", 17, udpBody(5000, 53, 4), nil), ""},
		{"DHCP before a lease", ipFrame("0.0.0.0", "255.255.255.255", 17, udpBody(68, 67, 4), nil), ""},
		{"ping the gateway", ipFrame(g, gw, 1, icmpBody(header.ICMPv4Echo, 0), nil), ""},
		{"ARP from the guest", arpFrame(testGuest, netip.MustParseAddr(g), netip.MustParseAddr(gw)), ""},
		{"ARP probe", arpFrame(testGuest, netip.MustParseAddr("0.0.0.0"), netip.MustParseAddr(g)), ""},

		{"empty", nil, KindShortFrame},
		{"short", []byte{1, 2, 3}, KindShortFrame},
		{"long", ethFrame(testGW, testGuest, header.IPv4ProtocolNumber, make([]byte, MTU+1)), KindLongFrame},
		{"other MAC", ethFrame(testGW, testOther, header.IPv4ProtocolNumber, nil), KindForeignFrame},
		{"ARP sender MAC", func() []byte {
			f := arpFrame(testGuest, netip.MustParseAddr(g), netip.MustParseAddr(gw))
			copy(header.ARP(f[header.EthernetMinimumSize:]).HardwareAddressSender(), testOther)
			return f
		}(), KindSpoofedSource},
		{"ARP sender IP", arpFrame(testGuest, netip.MustParseAddr("192.168.127.9"), netip.MustParseAddr(gw)), KindSpoofedSource},
		{"ARP short", ethFrame(testGW, testGuest, header.ARPProtocolNumber, make([]byte, 10)), KindMalformed},
		{"spoofed IP", ipFrame("192.168.127.9", "203.0.113.10", 6, tcpBody(), nil), KindSpoofedSource},
		{"spoofed public IP", ipFrame("8.8.8.8", "203.0.113.10", 6, tcpBody(), nil), KindSpoofedSource},
		{"zero source, not DHCP", ipFrame("0.0.0.0", "8.8.8.8", 17, udpBody(5000, 53, 4), nil), KindSpoofedSource},
		{"broadcast, not DHCP", ipFrame(g, "255.255.255.255", 17, udpBody(5000, 53, 4), nil), KindBroadcast},
		{"subnet broadcast", ipFrame(g, "192.168.127.255", 6, tcpBody(), nil), KindBroadcast},
		{"loopback", ipFrame(g, "127.0.0.1", 6, tcpBody(), nil), KindMartian},
		{"this network", ipFrame(g, "0.0.0.0", 6, tcpBody(), nil), KindMartian},
		{"multicast", ipFrame(g, "224.0.0.251", 17, udpBody(5353, 5353, 4), nil), KindMulticast},
		{"fragment", ipFrame(g, "8.8.8.8", 17, udpBody(5000, 53, 4), func(ip header.IPv4) { ip.SetFlagsFragmentOffset(header.IPv4FlagMoreFragments, 0) }), KindFragment},
		{"later fragment", ipFrame(g, "8.8.8.8", 17, udpBody(5000, 53, 4), func(ip header.IPv4) { ip.SetFlagsFragmentOffset(0, 8) }), KindFragment},
		{"bad checksum", badSum, KindMalformed},
		{"total length long", ipFrame(g, "8.8.8.8", 17, udpBody(5000, 53, 4), func(ip header.IPv4) { ip.SetTotalLength(900) }), KindMalformed},
		{"version 5", ipFrame(g, "8.8.8.8", 17, udpBody(5000, 53, 4), func(ip header.IPv4) { ip[0] = 0x55 }), KindMalformed},
		{"header length short", ipFrame(g, "8.8.8.8", 17, udpBody(5000, 53, 4), func(ip header.IPv4) { ip[0] = 0x44 }), KindMalformed},
		{"UDP length long", ipFrame(g, "8.8.8.8", 17, shortUDP, nil), KindMalformed},
		{"UDP truncated", ipFrame(g, "8.8.8.8", 17, make([]byte, 4), nil), KindMalformed},
		{"TCP offset", ipFrame(g, "203.0.113.10", 6, badOff, nil), KindMalformed},
		{"ICMP elsewhere", ipFrame(g, "8.8.8.8", 1, icmpBody(header.ICMPv4Echo, 0), nil), KindICMP},
		// Review B1-9: only an echo request reaches the gateway.
		{"echo reply to the gateway", ipFrame(g, gw, 1, icmpBody(header.ICMPv4EchoReply, 0), nil), KindICMP},
		{"echo request, code 1", ipFrame(g, gw, 1, icmpBody(header.ICMPv4Echo, 1), nil), KindICMP},
		{"unreachable to the gateway", ipFrame(g, gw, 1, icmpBody(header.ICMPv4DstUnreachable, 3), nil), KindICMP},
		{"redirect to the gateway", ipFrame(g, gw, 1, icmpBody(header.ICMPv4Redirect, 1), nil), KindICMP},
		{"timestamp to the gateway", ipFrame(g, gw, 1, icmpBody(header.ICMPv4Timestamp, 0), nil), KindICMP},
		{"time exceeded to the gateway", ipFrame(g, gw, 1, icmpBody(header.ICMPv4TimeExceeded, 0), nil), KindICMP},
		{"ICMP header cut short", ipFrame(g, gw, 1, []byte{8, 0, 0, 0}, nil), KindICMP},
		{"GRE", ipFrame(g, "8.8.8.8", 47, make([]byte, 8), nil), KindIPProtocol},
		{"SCTP", ipFrame(g, "8.8.8.8", 132, make([]byte, 8), nil), KindIPProtocol},
		{"IPv6", ethFrame(testGW, testGuest, header.IPv6ProtocolNumber, make([]byte, 40)), KindIPv6},
		{"other ethertype", ethFrame(testGW, testGuest, 0x88cc, make([]byte, 40)), KindEthertype},
	}
	for _, tc := range cases {
		if got := classifyFrame(tc.frame, testGuest); got != tc.want {
			t.Errorf("%s: %q, want %q", tc.name, got, tc.want)
		}
	}
}

func FuzzClassifyFrame(f *testing.F) {
	f.Add(ipFrame(GuestIP, "8.8.8.8", 17, udpBody(5000, 53, 4), nil))
	f.Add(ipFrame(GuestIP, "203.0.113.10", 6, tcpBody(), nil))
	f.Add(arpFrame(testGuest, netip.MustParseAddr(GuestIP), netip.MustParseAddr(GatewayIP)))
	f.Add(ipFrame(GuestIP, GatewayIP, 1, icmpBody(header.ICMPv4Echo, 0), nil))
	f.Add(ipFrame(GuestIP, GatewayIP, 1, icmpBody(header.ICMPv4Redirect, 1), nil))
	f.Add([]byte{})
	f.Fuzz(func(t *testing.T, b []byte) {
		kind := classifyFrame(b, testGuest)
		if kind != "" {
			return
		}
		// What passes is from the guest's link address, and IPv4 passes
		// only from the guest's address or 0.0.0.0 for DHCP.
		eth := header.Ethernet(b)
		if !bytes.Equal([]byte(eth.SourceAddress()), testGuest) {
			t.Fatal("a frame from another MAC passed")
		}
		if eth.Type() == header.IPv4ProtocolNumber {
			src := [4]byte(header.IPv4(b[header.EthernetMinimumSize:]).SourceAddressSlice())
			if src != guestAddr4 && src != zero4 {
				t.Fatal("a spoofed IPv4 source passed")
			}
			ip := header.IPv4(b[header.EthernetMinimumSize:])
			if ip.TransportProtocol() == header.ICMPv4ProtocolNumber {
				icmp := header.ICMPv4(ip[ip.HeaderLength():])
				if [4]byte(ip.DestinationAddressSlice()) != gatewayAddr4 || icmp.Type() != header.ICMPv4Echo || icmp.Code() != 0 {
					t.Fatal("ICMP other than an echo request to the gateway passed")
				}
			}
		}
	})
}

func TestCountersKeepAtMostTheWireLimit(t *testing.T) {
	c := NewCounters(nil)
	for i := 0; i < wire.MaxDropCounters+10; i++ {
		c.Add("kind-" + string(rune('a'+i%26)) + string(rune('a'+i/26)))
	}
	d, changed := c.Snapshot()
	if !changed || len(d.Counters) != wire.MaxDropCounters {
		t.Fatalf("%d kinds, changed %v", len(d.Counters), changed)
	}
	if err := d.Validate(); err != nil {
		t.Fatal(err)
	}
	if _, changed := c.Snapshot(); changed {
		t.Error("a second snapshot reported a change")
	}
}

type failWriter struct{}

func (failWriter) Write([]byte) (int, error) { return 0, errors.New("closed") }

func TestRecorderOverflowAndInvalid(t *testing.T) {
	c := NewCounters(nil)
	r := NewRecorder(c, 2)
	ok := wire.Connection{ID: 1, StartTs: 1, Protocol: "tcp", Visibility: wire.VisibilityBlocked, Status: wire.StatusBlocked}
	r.Send(ok)
	r.Send(ok)
	r.Send(ok)                // over the queue
	r.Send(wire.Connection{}) // invalid: never written
	if c.Get(KindRecordOverflow) != 1 || c.Get(KindRecordInvalid) != 1 {
		t.Fatalf("overflow %d, invalid %d", c.Get(KindRecordOverflow), c.Get(KindRecordInvalid))
	}
	r.Close()
	var buf bytes.Buffer
	if err := r.Run(context.Background(), &buf); err != nil {
		t.Fatal(err)
	}
	rd := wire.NewReader(&buf)
	for i := 0; i < 2; i++ {
		if _, err := wire.ReadMessage(rd, wire.RecordChannel); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := wire.ReadMessage(rd, wire.RecordChannel); err == nil {
		t.Fatal("a third record was written")
	}
	r.Send(ok) // after Close: counted, not a panic
}

func TestRecorderReturnsAWriteError(t *testing.T) {
	r := NewRecorder(NewCounters(nil), 0)
	r.Send(wire.Connection{ID: 1, StartTs: 1, Protocol: "tcp", Visibility: wire.VisibilityBlocked, Status: wire.StatusBlocked})
	done := make(chan error, 1)
	go func() { done <- r.Run(context.Background(), failWriter{}) }()
	select {
	case err := <-done:
		if err == nil {
			t.Fatal("a write error was not returned")
		}
	case <-time.After(5 * time.Second):
		t.Fatal("Run did not return")
	}
}

func ethFrame(dst, src net.HardwareAddr, typ tcpip.NetworkProtocolNumber, payload []byte) []byte {
	b := make([]byte, header.EthernetMinimumSize+len(payload))
	header.Ethernet(b).Encode(&header.EthernetFields{
		SrcAddr: tcpip.LinkAddress(src), DstAddr: tcpip.LinkAddress(dst), Type: typ,
	})
	copy(b[header.EthernetMinimumSize:], payload)
	return b
}

func arpFrame(src net.HardwareAddr, srcIP, target netip.Addr) []byte {
	p := make([]byte, header.ARPSize)
	a := header.ARP(p)
	a.SetIPv4OverEthernet()
	a.SetOp(header.ARPRequest)
	copy(a.HardwareAddressSender(), src)
	s4, t4 := srcIP.As4(), target.As4()
	copy(a.ProtocolAddressSender(), s4[:])
	copy(a.ProtocolAddressTarget(), t4[:])
	return ethFrame(net.HardwareAddr{0xff, 0xff, 0xff, 0xff, 0xff, 0xff}, src, header.ARPProtocolNumber, p)
}
