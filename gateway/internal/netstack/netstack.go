// Package netstack is the core of av-netstack (spec 10.2, amendment B17,
// plan rulings G2 to G4).
//
// It serves one VM over a datagram socket, one Ethernet frame per datagram,
// with gVisor's network stack. From gvisor-tap-vsock it takes the switch, the
// frame handling and the DHCP server, and nothing else: no DNS server, no TCP
// or UDP forwarder, no NAT table and no port forwarding.
//
// Every frame from the guest passes a filter first (classifyFrame): only ARP
// and IPv4 from the VM's own link and IP address, no fragments, no IPv6, no
// ICMP except to the gateway, no other IP protocol. Each drop is counted.
//
// On its own the core answers ARP, DHCP and ICMP echo for the gateway and
// drops every other TCP and UDP packet, counting each drop. Install adds the
// gateway of M3: synthetic DNS on every address and the hand-off of TCP
// streams to av-proxy.
package netstack

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"sync"
	"time"

	"github.com/containers/gvisor-tap-vsock/pkg/services/dhcp"
	"github.com/containers/gvisor-tap-vsock/pkg/tap"
	"github.com/containers/gvisor-tap-vsock/pkg/types"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/network/arp"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
)

// The addresses of spec 10.2: gateway 192.168.127.1, VM 192.168.127.2/24, no
// IPv6.
const (
	Subnet    = "192.168.127.0/24"
	GatewayIP = "192.168.127.1"
	GuestIP   = "192.168.127.2"
)

// GatewayMAC is the gateway's link address.
// Spec is silent: the locally administered address spike 1 used.
const GatewayMAC = "5a:94:ef:e4:0c:dd"

// MTU is the link MTU offered by DHCP. Spec is silent: 1500, as in spike 1.
const MTU = 1500

// maxFrame is the longest frame the guest may send: the MTU and the Ethernet
// header. Spec is silent: longer frames are dropped, not cut.
const maxFrame = MTU + header.EthernetMinimumSize

// nicID is the one NIC of the stack.
const nicID tcpip.NICID = 1

// Config is what one VM's netstack needs.
type Config struct {
	// GuestMAC is the VM's MAC address. It gets the static lease GuestIP,
	// and frames from any other source address are dropped.
	GuestMAC string
	// Logger receives the netstack's own lines. Nil discards them.
	Logger *slog.Logger
	// Now is the clock of the drop counters and records. Nil means
	// time.Now.
	Now func() time.Time
}

// Netstack is one VM's network stack.
type Netstack struct {
	log      *slog.Logger
	now      func() time.Time
	guestMAC net.HardwareAddr
	stack    *stack.Stack
	sw       *tap.Switch
	dhcp     *dhcp.Server
	counters *Counters
	served   sync.Once
}

// New builds the stack, the switch and the DHCP server. Nothing runs until
// Serve.
func New(cfg Config) (*Netstack, error) {
	logger := cfg.Logger
	if logger == nil {
		logger = slog.New(slog.DiscardHandler)
	}
	now := cfg.Now
	if now == nil {
		now = time.Now
	}
	mac, err := net.ParseMAC(cfg.GuestMAC)
	if err != nil || len(mac) != 6 {
		return nil, fmt.Errorf("the guest MAC address %q is not a 6-byte Ethernet address", cfg.GuestMAC)
	}
	pool, err := tap.NewIPPool(Subnet)
	if err != nil {
		return nil, fmt.Errorf("address pool: %w", err)
	}
	if err := pool.Reserve(GatewayIP, GatewayMAC); err != nil {
		return nil, fmt.Errorf("gateway address: %w", err)
	}
	if err := pool.Reserve(GuestIP, mac.String()); err != nil {
		return nil, fmt.Errorf("static lease: %w", err)
	}

	link, err := tap.NewLinkEndpoint(false, MTU, GatewayMAC, GatewayIP, nil)
	if err != nil {
		return nil, fmt.Errorf("link endpoint: %w", err)
	}
	sw := tap.NewSwitch(false)
	link.Connect(sw)
	sw.Connect(link)

	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol, arp.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol},
	})
	n := &Netstack{log: logger, now: now, guestMAC: mac, stack: s, sw: sw, counters: NewCounters(now)}
	if err := setBuffers(s); err != nil {
		return nil, err
	}
	if terr := s.CreateNIC(nicID, link); terr != nil {
		return nil, fmt.Errorf("NIC: %s", terr)
	}
	gateway := tcpip.AddrFrom4Slice(net.ParseIP(GatewayIP).To4())
	if terr := s.AddProtocolAddress(nicID, tcpip.ProtocolAddress{
		Protocol:          ipv4.ProtocolNumber,
		AddressWithPrefix: gateway.WithPrefix(),
	}, stack.AddressProperties{}); terr != nil {
		return nil, fmt.Errorf("gateway address: %s", terr)
	}
	_, subnet, err := net.ParseCIDR(Subnet)
	if err != nil {
		return nil, err
	}
	route, err := tcpip.NewSubnet(tcpip.AddrFromSlice(subnet.IP.To4()), tcpip.MaskFromBytes(subnet.Mask))
	if err != nil {
		return nil, fmt.Errorf("route: %w", err)
	}
	s.SetRouteTable([]tcpip.Route{{Destination: route, NIC: nicID}})
	n.SetTCPHandler(nil)
	n.SetUDPHandler(nil)

	server, err := dhcp.New(&types.Configuration{
		MTU:       MTU,
		Subnet:    Subnet,
		GatewayIP: GatewayIP,
	}, s, pool)
	if err != nil {
		return nil, fmt.Errorf("DHCP server: %w", err)
	}
	n.dhcp = server
	return n, nil
}

// setBuffers bounds the TCP buffers of each connection, so MaxConnections
// connections stay inside MaxBufferBytes (spec 6.3: 64 MB per VM).
func setBuffers(s *stack.Stack) error {
	rcv := tcpip.TCPReceiveBufferSizeRangeOption{Min: 4096, Default: tcpBufferBytes, Max: tcpBufferBytes}
	if terr := s.SetTransportProtocolOption(tcp.ProtocolNumber, &rcv); terr != nil {
		return fmt.Errorf("TCP receive buffer: %s", terr)
	}
	snd := tcpip.TCPSendBufferSizeRangeOption{Min: 4096, Default: tcpBufferBytes, Max: tcpBufferBytes}
	if terr := s.SetTransportProtocolOption(tcp.ProtocolNumber, &snd); terr != nil {
		return fmt.Errorf("TCP send buffer: %s", terr)
	}
	return nil
}

// Stack is the gVisor stack, for a caller that installs handlers.
func (n *Netstack) Stack() *stack.Stack { return n.stack }

// NIC is the stack's one NIC.
func (n *Netstack) NIC() tcpip.NICID { return nicID }

// Counters is the netstack's drop counters.
func (n *Netstack) Counters() *Counters { return n.counters }

// OtherDestinations counts the IPv4 packets the stack dropped because they
// were for an address it does not own. Without Install that is every packet
// that is not for the gateway.
func (n *Netstack) OtherDestinations() uint64 {
	return n.stack.Stats().IP.InvalidDestinationAddressesReceived.Value()
}

// Handler takes a packet no endpoint took. It returns true when it handled
// the packet; false lets the stack answer as it would (a reset or an ICMP
// error).
type Handler func(stack.TransportEndpointID, *stack.PacketBuffer) bool

// SetTCPHandler installs the handler for TCP segments no endpoint takes. Nil
// drops them silently and counts them.
func (n *Netstack) SetTCPHandler(h Handler) {
	if h == nil {
		h = func(stack.TransportEndpointID, *stack.PacketBuffer) bool {
			n.counters.Add(KindTCP)
			return true
		}
	}
	n.stack.SetTransportProtocolHandler(tcp.ProtocolNumber, h)
}

// SetUDPHandler installs the handler for UDP datagrams no endpoint takes. The
// DHCP server's endpoint on port 67 always comes first. Nil drops them
// silently and counts them.
func (n *Netstack) SetUDPHandler(h Handler) {
	if h == nil {
		h = func(stack.TransportEndpointID, *stack.PacketBuffer) bool {
			n.counters.Add(KindUDP)
			return true
		}
	}
	n.stack.SetTransportProtocolHandler(udp.ProtocolNumber, h)
}

// Serve runs the netstack on conn, the VM's end of the socket pair, until the
// link ends or ctx is done. It can run once.
func (n *Netstack) Serve(ctx context.Context, conn net.Conn) error {
	err := errors.New("the netstack has already served its link")
	n.served.Do(func() { err = n.serve(ctx, conn) })
	return err
}

func (n *Netstack) serve(ctx context.Context, conn net.Conn) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	dhcpDone := make(chan error, 1)
	go func() { dhcpDone <- n.dhcp.Serve() }()
	go func() {
		<-ctx.Done()
		_ = conn.Close()
	}()
	n.log.Info("netstack serving", "gateway", GatewayIP, "guest", GuestIP, "guestMAC", n.guestMAC.String())
	err := n.sw.Accept(ctx, &frameFilter{Conn: conn, guest: n.guestMAC, counters: n.counters}, types.VfkitProtocol)
	cancel()
	_ = n.dhcp.Underlying.Close()
	<-dhcpDone
	n.stack.Close()
	n.stack.Wait()
	if ctx.Err() != nil && errors.Is(err, net.ErrClosed) {
		return nil
	}
	return err
}

// frameFilter passes on only frames classifyFrame lets through. The switch
// reads the header without checking its length, so a short frame must never
// reach it.
type frameFilter struct {
	net.Conn
	guest    net.HardwareAddr
	counters *Counters
}

func (f *frameFilter) Read(b []byte) (int, error) {
	for {
		count, err := f.Conn.Read(b)
		if err != nil {
			return count, err
		}
		if count > len(b) {
			count = len(b)
		}
		kind := classifyFrame(b[:count], f.guest)
		if kind == "" {
			return count, nil
		}
		f.counters.Add(kind)
	}
}
