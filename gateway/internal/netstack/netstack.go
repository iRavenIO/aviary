// Package netstack is the core of av-netstack (spec 10.2, amendment B17).
//
// It serves one VM over a datagram socket, one Ethernet frame per datagram,
// with gVisor's network stack. From gvisor-tap-vsock it takes the switch, the
// frame handling and the DHCP server, and nothing else: no DNS server, no TCP
// or UDP forwarder, no NAT table and no port forwarding.
//
// On its own the core answers ARP and DHCP for the gateway address and drops
// every other TCP and UDP packet, counting each drop. A caller that wants more
// installs its own handlers with SetTCPHandler and SetUDPHandler before Serve.
// In M1 only the development relay of Debug builds does that (plan ruling Q1).
package netstack

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"sync"
	"sync/atomic"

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
}

// Netstack is one VM's network stack.
type Netstack struct {
	log      *slog.Logger
	guestMAC net.HardwareAddr
	stack    *stack.Stack
	sw       *tap.Switch
	dhcp     *dhcp.Server
	drops    Drops
	served   sync.Once
}

// Drops counts what the netstack dropped (spec 10.2: every drop is counted).
type Drops struct {
	// ShortFrames were shorter than an Ethernet header.
	ShortFrames atomic.Uint64
	// LongFrames were longer than the MTU and the header.
	LongFrames atomic.Uint64
	// ForeignFrames came from a source address that is not the VM's.
	ForeignFrames atomic.Uint64
	// TCP segments that no handler took.
	TCP atomic.Uint64
	// UDP datagrams that no endpoint and no handler took.
	UDP atomic.Uint64
}

// New builds the stack, the switch and the DHCP server. Nothing runs until
// Serve.
func New(cfg Config) (*Netstack, error) {
	logger := cfg.Logger
	if logger == nil {
		logger = slog.New(slog.DiscardHandler)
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
	n := &Netstack{log: logger, guestMAC: mac, stack: s, sw: sw}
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

// Stack is the gVisor stack, for a caller that installs handlers.
func (n *Netstack) Stack() *stack.Stack { return n.stack }

// NIC is the stack's one NIC.
func (n *Netstack) NIC() tcpip.NICID { return nicID }

// Drops is the netstack's drop counters.
func (n *Netstack) Drops() *Drops { return &n.drops }

// OtherDestinations counts the IPv4 packets the stack dropped because they
// were for an address it does not own. Without the relay that is every packet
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
			n.drops.TCP.Add(1)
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
			n.drops.UDP.Add(1)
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
	err := n.sw.Accept(ctx, &frameFilter{Conn: conn, guest: n.guestMAC, drops: &n.drops}, types.VfkitProtocol)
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

// frameFilter passes on only frames the switch can take safely: at least an
// Ethernet header, at most the MTU and the header, from the VM's own MAC
// address. The switch reads the header without checking its length, so a
// short frame must never reach it.
type frameFilter struct {
	net.Conn
	guest net.HardwareAddr
	drops *Drops
}

func (f *frameFilter) Read(b []byte) (int, error) {
	for {
		count, err := f.Conn.Read(b)
		if err != nil {
			return count, err
		}
		switch {
		case count < header.EthernetMinimumSize:
			f.drops.ShortFrames.Add(1)
		case count > maxFrame:
			f.drops.LongFrames.Add(1)
		case string(header.Ethernet(b[:count]).SourceAddress()) != string(f.guest):
			// Spec is silent: the VM has one network device with one MAC
			// address, so a frame from any other address is dropped.
			f.drops.ForeignFrames.Add(1)
		default:
			return count, nil
		}
	}
}
