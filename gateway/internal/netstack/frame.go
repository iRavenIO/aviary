package netstack

import (
	"bytes"
	"net"
	"net/netip"

	"gvisor.dev/gvisor/pkg/tcpip/header"
)

// Ports the frame filter knows.
const (
	dhcpServerPort = 67
	dhcpClientPort = 68
)

var (
	guestAddr4   = netip.MustParseAddr(GuestIP).As4()
	gatewayAddr4 = netip.MustParseAddr(GatewayIP).As4()
	subnetPrefix = netip.MustParsePrefix(Subnet)
	multicast4   = netip.MustParsePrefix("224.0.0.0/4")
	thisNet4     = netip.MustParsePrefix("0.0.0.0/8")
	loopback4    = netip.MustParsePrefix("127.0.0.0/8")
	limitedBcast = netip.MustParseAddr("255.255.255.255")
	subnetBcast  = netip.MustParseAddr("192.168.127.255")
	zero4        = [4]byte{}
)

// classifyFrame decides whether one frame from the guest may reach the
// stack. It returns "" to pass the frame on, or the drop kind. It reads
// only inside b and never panics, whatever the bytes (FuzzClassifyFrame).
//
// It passes ARP and IPv4 only, and only from the VM's own link address and
// IP address, so a guest cannot speak for another host. Before DHCP the
// guest has no address; it may then send from 0.0.0.0 to the DHCP server
// only. IPv4 fragments are dropped, so the stack never reassembles a packet
// the filter did not see whole. Of ICMP only an echo request to the gateway
// passes, which the gateway answers (spec 10.2); every other ICMP type, and
// ICMP to any other address, is dropped (NP-7, review B1-9).
func classifyFrame(b []byte, guest net.HardwareAddr) string {
	switch {
	case len(b) < header.EthernetMinimumSize:
		return KindShortFrame
	case len(b) > maxFrame:
		return KindLongFrame
	}
	eth := header.Ethernet(b)
	if !bytes.Equal([]byte(eth.SourceAddress()), guest) {
		// Spec is silent: the VM has one network device with one MAC
		// address, so a frame from any other address is dropped.
		return KindForeignFrame
	}
	payload := b[header.EthernetMinimumSize:]
	switch eth.Type() {
	case header.ARPProtocolNumber:
		return classifyARP(payload, guest)
	case header.IPv4ProtocolNumber:
		return classifyIPv4(payload)
	case header.IPv6ProtocolNumber:
		return KindIPv6
	default:
		return KindEthertype
	}
}

func classifyARP(p []byte, guest net.HardwareAddr) string {
	if len(p) < header.ARPSize {
		return KindMalformed
	}
	a := header.ARP(p)
	if !a.IsValid() {
		return KindMalformed
	}
	if !bytes.Equal(a.HardwareAddressSender(), guest) {
		return KindSpoofedSource
	}
	sender := [4]byte(a.ProtocolAddressSender())
	if sender != guestAddr4 && sender != zero4 {
		return KindSpoofedSource
	}
	return ""
}

func classifyIPv4(p []byte) string {
	if len(p) < header.IPv4MinimumSize {
		return KindMalformed
	}
	ip := header.IPv4(p)
	hlen := int(ip.HeaderLength())
	total := int(ip.TotalLength())
	if ip[0]>>4 != 4 || hlen < header.IPv4MinimumSize || hlen > len(p) || total < hlen || total > len(p) {
		return KindMalformed
	}
	if !ip.IsChecksumValid() {
		return KindMalformed
	}
	if ip.More() || ip.FragmentOffset() != 0 {
		return KindFragment
	}
	src := [4]byte(ip.SourceAddressSlice())
	dst := netip.AddrFrom4([4]byte(ip.DestinationAddressSlice()))
	body := p[hlen:total]
	proto := ip.TransportProtocol()

	dhcp := false
	if proto == header.UDPProtocolNumber && len(body) >= header.UDPMinimumSize {
		u := header.UDP(body)
		dhcp = u.SourcePort() == dhcpClientPort && u.DestinationPort() == dhcpServerPort
	}
	switch {
	case src == guestAddr4:
	case src == zero4 && dhcp:
	default:
		return KindSpoofedSource
	}
	switch {
	case dst == limitedBcast || dst == subnetBcast:
		if !dhcp {
			return KindBroadcast
		}
	case multicast4.Contains(dst):
		return KindMulticast
	case thisNet4.Contains(dst) || loopback4.Contains(dst):
		// The stack would drop these silently; drop and count them here.
		return KindMartian
	}

	switch proto {
	case header.TCPProtocolNumber:
		if len(body) < header.TCPMinimumSize {
			return KindMalformed
		}
		off := int(header.TCP(body).DataOffset())
		if off < header.TCPMinimumSize || off > len(body) {
			return KindMalformed
		}
	case header.UDPProtocolNumber:
		if len(body) < header.UDPMinimumSize {
			return KindMalformed
		}
		if l := int(header.UDP(body).Length()); l < header.UDPMinimumSize || l > len(body) {
			return KindMalformed
		}
	case header.ICMPv4ProtocolNumber:
		// Only an echo request to the gateway passes: the gateway answers
		// nothing else, so redirects, timestamps and errors that quote
		// other packets never reach the stack (review B1-9).
		if dst.As4() != gatewayAddr4 || len(body) < header.ICMPv4MinimumSize {
			return KindICMP
		}
		if icmp := header.ICMPv4(body); icmp.Type() != header.ICMPv4Echo || icmp.Code() != 0 {
			return KindICMP
		}
	default:
		return KindIPProtocol
	}
	return ""
}

// inSubnet reports whether a lies in the VM's own network.
func inSubnet(a netip.Addr) bool { return subnetPrefix.Contains(a) }
