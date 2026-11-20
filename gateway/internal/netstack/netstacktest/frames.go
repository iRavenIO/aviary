package netstacktest

import (
	"net"
	"net/netip"
	"time"

	"github.com/insomniacslk/dhcp/dhcpv4"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/header"
)

// EthernetFrame wraps payload in an Ethernet header.
func EthernetFrame(dst, src net.HardwareAddr, ethType tcpip.NetworkProtocolNumber, payload []byte) []byte {
	frame := make([]byte, header.EthernetMinimumSize+len(payload))
	header.Ethernet(frame).Encode(&header.EthernetFields{
		SrcAddr: tcpip.LinkAddress(src),
		DstAddr: tcpip.LinkAddress(dst),
		Type:    ethType,
	})
	copy(frame[header.EthernetMinimumSize:], payload)
	return frame
}

// UDPFrame builds an Ethernet frame holding one IPv4 UDP datagram. The UDP
// checksum is left zero, which IPv4 allows.
func UDPFrame(srcMAC, dstMAC net.HardwareAddr, src, dst netip.AddrPort, payload []byte) []byte {
	total := header.IPv4MinimumSize + header.UDPMinimumSize + len(payload)
	packet := make([]byte, total)
	ip := header.IPv4(packet)
	ip.Encode(&header.IPv4Fields{
		TotalLength: uint16(total),
		TTL:         64,
		Protocol:    uint8(header.UDPProtocolNumber),
		SrcAddr:     tcpip.AddrFrom4(src.Addr().As4()),
		DstAddr:     tcpip.AddrFrom4(dst.Addr().As4()),
	})
	ip.SetChecksum(^ip.CalculateChecksum())
	u := header.UDP(packet[header.IPv4MinimumSize:])
	u.Encode(&header.UDPFields{
		SrcPort: src.Port(),
		DstPort: dst.Port(),
		Length:  uint16(header.UDPMinimumSize + len(payload)),
	})
	copy(packet[header.IPv4MinimumSize+header.UDPMinimumSize:], payload)
	return EthernetFrame(dstMAC, srcMAC, header.IPv4ProtocolNumber, packet)
}

// Broadcast is the Ethernet broadcast address.
var Broadcast = net.HardwareAddr{0xff, 0xff, 0xff, 0xff, 0xff, 0xff}

// DHCPFrame wraps a DHCP message from a client without an address, as a
// guest sends it at boot: 0.0.0.0:68 to 255.255.255.255:67.
func DHCPFrame(mac net.HardwareAddr, m *dhcpv4.DHCPv4) []byte {
	return UDPFrame(mac, Broadcast,
		netip.MustParseAddrPort("0.0.0.0:68"), netip.MustParseAddrPort("255.255.255.255:67"), m.ToBytes())
}

// ReadDHCP reads frames from conn until one holds a DHCP reply from port 67
// to port 68, or until timeout.
func ReadDHCP(conn net.Conn, timeout time.Duration) (*dhcpv4.DHCPv4, error) {
	deadline := time.Now().Add(timeout)
	buf := make([]byte, 65536)
	for {
		if err := conn.SetReadDeadline(deadline); err != nil {
			return nil, err
		}
		count, err := conn.Read(buf)
		if err != nil {
			return nil, err
		}
		if m := dhcpReply(buf[:count]); m != nil {
			return m, nil
		}
	}
}

func dhcpReply(frame []byte) *dhcpv4.DHCPv4 {
	if len(frame) < header.EthernetMinimumSize {
		return nil
	}
	eth := header.Ethernet(frame)
	if eth.Type() != header.IPv4ProtocolNumber {
		return nil
	}
	ip := header.IPv4(frame[header.EthernetMinimumSize:])
	if !ip.IsValid(len(ip)) || ip.TransportProtocol() != header.UDPProtocolNumber {
		return nil
	}
	u := header.UDP(ip.Payload())
	if len(u) < header.UDPMinimumSize || u.SourcePort() != 67 || u.DestinationPort() != 68 {
		return nil
	}
	m, err := dhcpv4.FromBytes(u.Payload())
	if err != nil {
		return nil
	}
	return m
}

// ARPRequestFrame asks who has target, from src at srcIP. The netstack learns
// the sender's link address from it, as from any guest that resolves the
// gateway.
func ARPRequestFrame(src net.HardwareAddr, srcIP, target netip.Addr) []byte {
	payload := make([]byte, header.ARPSize)
	a := header.ARP(payload)
	a.SetIPv4OverEthernet()
	a.SetOp(header.ARPRequest)
	copy(a.HardwareAddressSender(), src)
	s4, t4 := srcIP.As4(), target.As4()
	copy(a.ProtocolAddressSender(), s4[:])
	copy(a.ProtocolAddressTarget(), t4[:])
	return EthernetFrame(Broadcast, src, header.ARPProtocolNumber, payload)
}

// TCPSynFrame builds a TCP SYN from src to dst with valid checksums.
func TCPSynFrame(srcMAC, dstMAC net.HardwareAddr, src, dst netip.AddrPort) []byte {
	total := header.IPv4MinimumSize + header.TCPMinimumSize
	packet := make([]byte, total)
	ip := header.IPv4(packet)
	srcAddr := tcpip.AddrFrom4(src.Addr().As4())
	dstAddr := tcpip.AddrFrom4(dst.Addr().As4())
	ip.Encode(&header.IPv4Fields{
		TotalLength: uint16(total),
		TTL:         64,
		Protocol:    uint8(header.TCPProtocolNumber),
		SrcAddr:     srcAddr,
		DstAddr:     dstAddr,
	})
	ip.SetChecksum(^ip.CalculateChecksum())
	seg := header.TCP(packet[header.IPv4MinimumSize:])
	seg.Encode(&header.TCPFields{
		SrcPort:    src.Port(),
		DstPort:    dst.Port(),
		SeqNum:     1000,
		DataOffset: header.TCPMinimumSize,
		Flags:      header.TCPFlagSyn,
		WindowSize: 65535,
	})
	sum := header.PseudoHeaderChecksum(header.TCPProtocolNumber, srcAddr, dstAddr, uint16(header.TCPMinimumSize))
	seg.SetChecksum(^seg.CalculateChecksum(sum))
	return EthernetFrame(dstMAC, srcMAC, header.IPv4ProtocolNumber, packet)
}

// SynAckFrom reports the source of a frame that holds a TCP SYN-ACK.
func SynAckFrom(frame []byte) (netip.AddrPort, bool) {
	if len(frame) < header.EthernetMinimumSize || header.Ethernet(frame).Type() != header.IPv4ProtocolNumber {
		return netip.AddrPort{}, false
	}
	ip := header.IPv4(frame[header.EthernetMinimumSize:])
	if !ip.IsValid(len(ip)) || ip.TransportProtocol() != header.TCPProtocolNumber {
		return netip.AddrPort{}, false
	}
	seg := header.TCP(ip.Payload())
	if len(seg) < header.TCPMinimumSize {
		return netip.AddrPort{}, false
	}
	if seg.Flags() != header.TCPFlagSyn|header.TCPFlagAck {
		return netip.AddrPort{}, false
	}
	return netip.AddrPortFrom(netip.AddrFrom4(ip.SourceAddress().As4()), seg.SourcePort()), true
}
