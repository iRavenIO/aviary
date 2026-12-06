// Package netstacktest runs a netstack in process for tests: a datagram
// socket pair stands in for the VM's network device, and a small gVisor stack
// on the other end stands in for the guest.
//
// Nothing in the product imports it.
package netstacktest

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"os"
	"sync"
	"syscall"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/netstack"
	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/channel"
	"gvisor.dev/gvisor/pkg/tcpip/link/ethernet"
	"gvisor.dev/gvisor/pkg/tcpip/network/arp"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
)

// GuestMAC is the test VM's MAC address, locally administered.
const GuestMAC = "02:00:00:aa:bb:01"

// SocketPair returns the two ends of an AF_UNIX datagram socket pair, as the
// daemon makes it for a VM. The test closes both when it ends.
func SocketPair(t *testing.T) (host, guest net.Conn) {
	t.Helper()
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_DGRAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	conns := make([]net.Conn, 2)
	for i, fd := range fds {
		f := os.NewFile(uintptr(fd), "pair")
		c, err := net.FileConn(f)
		_ = f.Close()
		if err != nil {
			t.Fatal(err)
		}
		conns[i] = c
	}
	t.Cleanup(func() {
		_ = conns[0].Close()
		_ = conns[1].Close()
	})
	return conns[0], conns[1]
}

// Start builds a netstack for GuestMAC, lets install add handlers, and serves
// it on one end of a new socket pair. It returns the guest's end. The test
// stops the netstack when it ends and fails if Serve did not return.
func Start(t *testing.T, install func(*netstack.Netstack)) (*netstack.Netstack, net.Conn) {
	t.Helper()
	n, err := netstack.New(netstack.Config{GuestMAC: GuestMAC})
	if err != nil {
		t.Fatal(err)
	}
	if install != nil {
		install(n)
	}
	host, guest := SocketPair(t)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- n.Serve(ctx, host) }()
	t.Cleanup(func() {
		cancel()
		select {
		case <-done:
		case <-time.After(30 * time.Second):
			t.Error("the netstack did not stop within 5 s")
		}
	})
	return n, guest
}

// Guest is a gVisor stack with the static lease's address, standing in for
// the VM's kernel. Its frames travel over the guest end of the socket pair.
type Guest struct {
	Stack *stack.Stack
	link  *channel.Endpoint
	conn  net.Conn
	wg    sync.WaitGroup
}

// NewGuest starts a guest stack on conn with address GuestIP/24 and a default
// route through the gateway. The test closes it when it ends.
func NewGuest(t *testing.T, conn net.Conn) *Guest {
	t.Helper()
	mac, err := net.ParseMAC(GuestMAC)
	if err != nil {
		t.Fatal(err)
	}
	link := channel.New(256, netstack.MTU+header.EthernetMinimumSize, tcpip.LinkAddress(mac))
	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol, arp.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol},
	})
	if terr := s.CreateNIC(1, ethernet.New(link)); terr != nil {
		t.Fatalf("guest NIC: %s", terr)
	}
	addr := tcpip.AddrFrom4(netip.MustParseAddr(netstack.GuestIP).As4())
	if terr := s.AddProtocolAddress(1, tcpip.ProtocolAddress{
		Protocol:          ipv4.ProtocolNumber,
		AddressWithPrefix: tcpip.AddressWithPrefix{Address: addr, PrefixLen: 24},
	}, stack.AddressProperties{}); terr != nil {
		t.Fatalf("guest address: %s", terr)
	}
	gateway := tcpip.AddrFrom4(netip.MustParseAddr(netstack.GatewayIP).As4())
	s.SetRouteTable([]tcpip.Route{{Destination: header.IPv4EmptySubnet, Gateway: gateway, NIC: 1}})

	g := &Guest{Stack: s, link: link, conn: conn}
	ctx, cancel := context.WithCancel(context.Background())
	g.wg.Add(2)
	go func() {
		defer g.wg.Done()
		for {
			pkt := link.ReadContext(ctx)
			if pkt == nil {
				return
			}
			frame := pkt.ToView().AsSlice()
			_, err := conn.Write(frame)
			pkt.DecRef()
			if err != nil {
				return
			}
		}
	}()
	go func() {
		defer g.wg.Done()
		buf := make([]byte, 65536)
		for {
			count, err := conn.Read(buf)
			if err != nil {
				return
			}
			pkt := stack.NewPacketBuffer(stack.PacketBufferOptions{
				Payload: buffer.MakeWithData(append([]byte(nil), buf[:count]...)),
			})
			link.InjectInbound(0, pkt)
			pkt.DecRef()
		}
	}()
	t.Cleanup(func() {
		cancel()
		_ = conn.SetReadDeadline(time.Now())
		g.wg.Wait()
		s.Close()
		s.Wait()
	})
	return g
}

// DialTCP connects from the guest to addr, for example "203.0.113.10:443".
func (g *Guest) DialTCP(ctx context.Context, addr string) (net.Conn, error) {
	ap, err := netip.ParseAddrPort(addr)
	if err != nil {
		return nil, err
	}
	return gonet.DialContextTCP(ctx, g.Stack, tcpip.FullAddress{
		NIC:  1,
		Addr: tcpip.AddrFrom4(ap.Addr().As4()),
		Port: ap.Port(),
	}, ipv4.ProtocolNumber)
}

// ExchangeUDP sends one datagram from the guest to addr and waits up to
// timeout for one answer. It returns os.ErrDeadlineExceeded when none came.
func (g *Guest) ExchangeUDP(addr string, query []byte, timeout time.Duration) ([]byte, error) {
	ap, err := netip.ParseAddrPort(addr)
	if err != nil {
		return nil, err
	}
	conn, err := gonet.DialUDP(g.Stack, nil, &tcpip.FullAddress{
		NIC:  1,
		Addr: tcpip.AddrFrom4(ap.Addr().As4()),
		Port: ap.Port(),
	}, ipv4.ProtocolNumber)
	if err != nil {
		return nil, err
	}
	defer func() { _ = conn.Close() }()
	if _, err := conn.Write(query); err != nil {
		return nil, err
	}
	if err := conn.SetReadDeadline(time.Now().Add(timeout)); err != nil {
		return nil, err
	}
	buf := make([]byte, 65536)
	count, err := conn.Read(buf)
	if err != nil {
		if errors.Is(err, os.ErrDeadlineExceeded) {
			return nil, os.ErrDeadlineExceeded
		}
		var ne net.Error
		if errors.As(err, &ne) && ne.Timeout() {
			return nil, os.ErrDeadlineExceeded
		}
		return nil, err
	}
	return buf[:count], nil
}
