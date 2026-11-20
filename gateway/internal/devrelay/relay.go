//go:build aviary_devrelay

// Package devrelay is the development relay of av-netstack (plan ruling Q1).
//
// It exists only in builds made with the Go build tag aviary_devrelay, which
// only Debug builds of Aviary use. A build without the tag has no relay at
// all, and its netstack answers DHCP and nothing else. The release guard
// (tests/security/release-network.sh) fails when a Release av-netstack holds
// this package.
//
// The relay lets a build VM reach the internet in M1, before the build
// network policy of M3. It allows DNS and TCP to ports 80 and 443, and it
// refuses every destination the address guard refuses: the always-blocked
// list of amendment A7, the private ranges and the Mac's own addresses.
//
// It does not filter by host name: the hosts a base build needs are
// ports.ubuntu.com, nodejs.org and downloads.claude.ai (plan section 1), and
// any public host on those ports is reached. Policy by name is M3.
//
// Against amendment B17 the relay does more than av-netstack will in M3:
// DNS answers carry the real addresses the Mac resolves instead of the
// synthetic ones of B4, and TCP is relayed straight to the destination instead
// of through av-proxy. M3 replaces both with the build network policy.
package devrelay

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/netip"
	"slices"
	"sync"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/netcheck"
	"gitlab.com/koushamad/aviary/gateway/internal/netstack"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
	"gvisor.dev/gvisor/pkg/waiter"
)

// TCPPorts are the only TCP ports the relay connects to. Spec is silent: a
// base or Golden build in M1 needs HTTP and HTTPS only.
var TCPPorts = []uint16{80, 443}

// DNSPort is answered on every address, as spec 10.3 asks, so changing the
// guest's resolver does not bypass the relay.
const DNSPort = 53

// Spec is silent on these limits.
const (
	// connectTimeout bounds one outbound connect.
	connectTimeout = 30 * time.Second
	// maxInFlight bounds the connects waiting at the same time.
	maxInFlight = 64
	// dnsIdle is how long a DNS flow stays open without a query.
	dnsIdle = 10 * time.Second
	// resolveTimeout bounds one lookup on the Mac.
	resolveTimeout = 5 * time.Second
)

// Relay relays DNS and TCP from one VM's netstack to the internet.
type Relay struct {
	// Guard checks every destination. Nil means a guard on the Mac's real
	// interface addresses.
	Guard *netcheck.Guard
	// Dial makes the outbound connection after the guard allowed the
	// destination. Nil means Guard.DialContext, which checks the address once
	// more just before the connect. Tests give another dialer here; that is
	// the only allowance a test gets, and the guard still decides first.
	Dial func(ctx context.Context, network, address string) (net.Conn, error)
	// Resolve looks a name up on the Mac and returns its IPv4 addresses. Nil
	// means the Mac's resolver.
	Resolve func(ctx context.Context, name string) ([]netip.Addr, error)
	// Logger receives one line per decision. Nil discards them.
	Logger *slog.Logger

	drops *netstack.Drops
	wg    sync.WaitGroup
}

// Install puts the relay into n. Call it before n.Serve.
func (r *Relay) Install(n *netstack.Netstack) error {
	if r.Guard == nil {
		r.Guard = &netcheck.Guard{}
	}
	if r.Dial == nil {
		r.Dial = r.Guard.DialContext
	}
	if r.Resolve == nil {
		r.Resolve = func(ctx context.Context, name string) ([]netip.Addr, error) {
			return net.DefaultResolver.LookupNetIP(ctx, "ip4", name)
		}
	}
	if r.Logger == nil {
		r.Logger = slog.New(slog.DiscardHandler)
	}
	r.drops = n.Drops()
	s := n.Stack()
	// The guest connects to addresses the netstack does not own, so the NIC
	// takes every destination and answers from it.
	if err := s.SetPromiscuousMode(n.NIC(), true); err != nil {
		return errors.New(err.String())
	}
	if err := s.SetSpoofing(n.NIC(), true); err != nil {
		return errors.New(err.String())
	}
	tcpForwarder := tcp.NewForwarder(s, 0, maxInFlight, r.handleTCP)
	n.SetTCPHandler(tcpForwarder.HandlePacket)
	udpForwarder := udp.NewForwarder(s, r.handleUDP)
	n.SetUDPHandler(func(id stack.TransportEndpointID, pkt *stack.PacketBuffer) bool {
		if id.LocalPort == DNSPort {
			return udpForwarder.HandlePacket(id, pkt)
		}
		// Spec is silent for M1: other UDP is dropped, as without the relay.
		r.drops.UDP.Add(1)
		return true
	})
	r.Logger.Info("development relay installed", "tcpPorts", TCPPorts, "dnsPort", DNSPort)
	return nil
}

// Wait waits until every relayed connection and DNS flow has ended.
func (r *Relay) Wait() { r.wg.Wait() }

// Allowed returns nil when the relay may connect to dst, or why not.
func (r *Relay) Allowed(dst netip.AddrPort) error {
	if !slices.Contains(TCPPorts, dst.Port()) {
		return errors.New("port is not 80 or 443")
	}
	return r.Guard.Check(dst.Addr())
}

func addrPort(a tcpip.Address, port uint16) netip.AddrPort {
	addr, _ := netip.AddrFromSlice(a.AsSlice())
	return netip.AddrPortFrom(addr.Unmap(), port)
}

func (r *Relay) handleTCP(req *tcp.ForwarderRequest) {
	id := req.ID()
	dst := addrPort(id.LocalAddress, id.LocalPort)
	if err := r.Allowed(dst); err != nil {
		r.Logger.Info("tcp refused", "destination", dst.String(), "reason", err.Error())
		req.Complete(true)
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), connectTimeout)
	out, err := r.Dial(ctx, "tcp4", dst.String())
	cancel()
	if err != nil {
		r.Logger.Info("tcp connect failed", "destination", dst.String(), "reason", err.Error())
		req.Complete(true)
		return
	}
	var wq waiter.Queue
	ep, terr := req.CreateEndpoint(&wq)
	if terr != nil {
		_ = out.Close()
		r.Logger.Info("tcp handshake with the guest failed", "destination", dst.String(), "reason", terr.String())
		req.Complete(true)
		return
	}
	req.Complete(false)
	in := gonet.NewTCPConn(&wq, ep)
	r.Logger.Info("tcp relayed", "destination", dst.String())
	r.wg.Add(1)
	go func() {
		defer r.wg.Done()
		pipe(in, out)
	}()
}

// halfCloser is a connection whose sending side can be closed alone.
type halfCloser interface {
	net.Conn
	CloseWrite() error
}

// pipe copies both ways until both sides have finished, passing each side's
// end of stream on to the other, then closes both.
func pipe(a, b net.Conn) {
	var wg sync.WaitGroup
	copyHalf := func(dst, src net.Conn) {
		defer wg.Done()
		_, _ = io.Copy(dst, src)
		if hc, ok := dst.(halfCloser); ok {
			_ = hc.CloseWrite()
		} else {
			_ = dst.Close()
		}
	}
	wg.Add(2)
	go copyHalf(a, b)
	go copyHalf(b, a)
	wg.Wait()
	_ = a.Close()
	_ = b.Close()
}

func (r *Relay) handleUDP(req *udp.ForwarderRequest) bool {
	var wq waiter.Queue
	ep, err := req.CreateEndpoint(&wq)
	if err != nil {
		r.Logger.Info("dns flow refused", "reason", err.String())
		r.drops.UDP.Add(1)
		return true
	}
	conn := gonet.NewUDPConn(&wq, ep)
	r.wg.Add(1)
	go func() {
		defer r.wg.Done()
		r.serveDNS(conn)
	}()
	return true
}
