package netstack

import (
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/dnsgate"
	"gitlab.com/koushamad/aviary/gateway/internal/netcheck"
	"gitlab.com/koushamad/aviary/gateway/internal/netstack/handoff"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/checksum"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
	"gvisor.dev/gvisor/pkg/waiter"
)

// Per-VM limits (plan ruling G17). Over a limit the packet or stream is
// dropped and counted.
const (
	// MaxConnections is the TCP connections open at once (spec 6.3: 512).
	MaxConnections = 512
	// MaxPendingHandshakes is the TCP handshakes in progress at once.
	// Spec is silent: 64, the value of the M1 development relay.
	MaxPendingHandshakes = 64
	// MaxDNSFlows is the DNS replies over UDP in flight at once. v1 relays
	// no UDP flow (ADR 0006), so the 256 UDP flows of spec 6.3 bound these.
	MaxDNSFlows = 256
	// MaxBufferBytes is the buffer space of all connections (spec 6.3: 64 MB).
	MaxBufferBytes = 64 << 20
	// copyBufferBytes is each direction's copy buffer of a handed-off stream.
	copyBufferBytes = 16 << 10
	// tcpBufferBytes is each TCP connection's send and receive buffer, so
	// MaxConnections connections with their copy buffers fit MaxBufferBytes.
	tcpBufferBytes = (MaxBufferBytes/MaxConnections - 2*copyBufferBytes) / 2
	// dnsTCPIdle closes a DNS stream with no query. Spec is silent: 10 s.
	dnsTCPIdle = 10 * time.Second
	// dnsPort is answered on every address, UDP and TCP (spec 10.3).
	dnsPort = 53
	// BlockedRecordsPerSecond and BlockedRecordBurst bound the records the
	// guest can cause without being let through: blocked streams, streams
	// av-proxy did not take, and names refused because the name table is
	// full. Over the bound a record is not written and is counted as
	// record-rate-limit, so a flood of refused SYNs cannot push the records
	// of real traffic out of the record queue (review B1-5). Spec is silent:
	// half the DNS query rate, with a burst a tenth of the record queue.
	BlockedRecordsPerSecond = 50
	BlockedRecordBurst      = 100
	// HandoffFailureLogEvery limits the Error line for a stream av-proxy did
	// not take (review W11 L3): the first is logged, then one line for each
	// further HandoffFailureLogEvery, with the count so far. A stalled
	// av-proxy refuses every new stream, and the guest chooses how many.
	HandoffFailureLogEvery = 100
)

// Reasons of a blocked TCP record.
const (
	// ReasonProtocolNotSupported is the reason of ruling G3.
	ReasonProtocolNotSupported = "protocol not supported in this version"
	ReasonGatewayService       = "the gateway offers no TCP service on this port"
	ReasonVMNetwork            = "address inside the VM network"
	ReasonNotHandedOut         = "address in the synthetic pool that this run's DNS did not hand out"
	ReasonAddressBlocked       = "address is blocked"
	// ReasonHandoffFailed is the reason of a stream av-proxy did not take
	// (review B1-7).
	ReasonHandoffFailed = "the hand-off to av-proxy failed"
)

// httpPorts are the ports a stream to a direct address may use (ruling G3).
var httpPorts = map[uint16]bool{80: true, 443: true}

// Proxy hands one stream to av-proxy and returns the local end.
// handoff.Sender is the real one.
type Proxy interface {
	Open(handoff.Header) (net.Conn, error)
}

// Limits overrides the per-VM limits, for tests. Zero means the constant.
type Limits struct {
	Connections       int
	PendingHandshakes int
	DNSFlows          int
	// BlockedRecordRate and BlockedRecordBurst are BlockedRecordsPerSecond
	// and BlockedRecordBurst.
	BlockedRecordRate  int
	BlockedRecordBurst int
}

// GatewayConfig is what Install needs.
type GatewayConfig struct {
	// DNS answers every query. Nil is refused.
	DNS *dnsgate.Gate
	// Proxy takes every stream av-proxy handles. Nil is refused.
	Proxy Proxy
	// Records takes every record. It must not block. Nil is refused.
	Records func(wire.Message)
	// AllowPrivate is run.network.allowPrivate.
	AllowPrivate []netip.Prefix
	// Limits overrides the constants. The zero value keeps them.
	Limits Limits
	// ProxyDown is called once, from any goroutine, when the channel to
	// av-proxy is gone for good (handoff.ErrChannelDown). The caller ends
	// the run. Nil means only the log line and the counters.
	ProxyDown func(error)
}

// Gateway is the M3 gateway inside one netstack.
type Gateway struct {
	n        *Netstack
	dns      *dnsgate.Gate
	proxy    Proxy
	records  func(wire.Message)
	guard    netcheck.Guard
	limits   Limits
	ids      atomic.Uint64
	active   atomic.Int64
	dnsFlows chan struct{}
	pending  atomic.Uint64 // the stack's in-flight drops already counted
	blocked  *dnsgate.Limiter
	down     func(error)
	downOnce sync.Once
	wg       sync.WaitGroup

	// handoffFailures counts streams av-proxy did not take, for the log limit.
	handoffFailures atomic.Uint64

	mu     sync.Mutex
	conns  map[net.Conn]struct{}
	closed bool
}

// Install puts the gateway into n. Call it before n.Serve.
func Install(n *Netstack, cfg GatewayConfig) (*Gateway, error) {
	if cfg.DNS == nil || cfg.Proxy == nil || cfg.Records == nil {
		return nil, errors.New("the gateway needs DNS, a proxy and a record sink")
	}
	if err := netcheck.ValidateAllowPrivate(cfg.AllowPrivate); err != nil {
		return nil, err
	}
	l := cfg.Limits
	if l.Connections <= 0 {
		l.Connections = MaxConnections
	}
	if l.PendingHandshakes <= 0 {
		l.PendingHandshakes = MaxPendingHandshakes
	}
	if l.DNSFlows <= 0 {
		l.DNSFlows = MaxDNSFlows
	}
	if l.BlockedRecordRate <= 0 {
		l.BlockedRecordRate = BlockedRecordsPerSecond
	}
	if l.BlockedRecordBurst <= 0 {
		l.BlockedRecordBurst = BlockedRecordBurst
	}
	g := &Gateway{
		n: n, dns: cfg.DNS, proxy: cfg.Proxy, records: cfg.Records, limits: l,
		blocked: dnsgate.NewLimiter(l.BlockedRecordRate, l.BlockedRecordBurst, n.now),
		down:    cfg.ProxyDown,
		// The netstack reads no interface list, so its sandbox can deny
		// it: av-injector checks the Mac's own addresses just before it
		// connects (ruling G3). Here the guard refuses the fixed blocks
		// and the private ranges the run does not open.
		guard: netcheck.Guard{
			LocalAddrs:   func() ([]netip.Addr, error) { return nil, nil },
			AllowPrivate: cfg.AllowPrivate,
		},
		dnsFlows: make(chan struct{}, l.DNSFlows),
		conns:    map[net.Conn]struct{}{},
	}
	s := n.Stack()
	// The guest connects to and queries addresses the netstack does not
	// own, so the NIC takes every destination and answers from it. The
	// frame filter has already dropped every packet not from the guest.
	if terr := s.SetPromiscuousMode(n.NIC(), true); terr != nil {
		return nil, errors.New(terr.String())
	}
	if terr := s.SetSpoofing(n.NIC(), true); terr != nil {
		return nil, errors.New(terr.String())
	}
	fwd := tcp.NewForwarder(s, tcpBufferBytes, l.PendingHandshakes, g.handleTCP)
	n.SetTCPHandler(fwd.HandlePacket)
	n.SetUDPHandler(g.handleUDP)
	return g, nil
}

// Close closes every open stream. Call it after Serve returned.
func (g *Gateway) Close() {
	g.mu.Lock()
	g.closed = true
	for c := range g.conns {
		_ = c.Close()
	}
	g.mu.Unlock()
}

// Wait waits until every stream and DNS reply has ended.
func (g *Gateway) Wait() { g.wg.Wait() }

// DropCounters returns the run's drop counters, with the handshakes the
// stack refused over the limit, and whether anything changed.
func (g *Gateway) DropCounters() (wire.DropCounters, bool) {
	total := g.n.Stack().Stats().TCP.ForwardMaxInFlightDrop.Value()
	if prev := g.pending.Swap(total); total > prev {
		g.n.Counters().AddN(KindPendingLimit, total-prev)
	}
	return g.n.Counters().Snapshot()
}

// Active returns the number of open TCP connections.
func (g *Gateway) Active() int { return int(g.active.Load()) }

func (g *Gateway) newID() uint64 { return g.ids.Add(1) }

func (g *Gateway) micros() int64 { return g.n.now().UnixMicro() }

func (g *Gateway) track(c net.Conn) bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.closed {
		return false
	}
	g.conns[c] = struct{}{}
	return true
}

func (g *Gateway) untrack(c net.Conn) {
	g.mu.Lock()
	delete(g.conns, c)
	g.mu.Unlock()
	_ = c.Close()
}

func addrPort(a tcpip.Address, port uint16) netip.AddrPort {
	addr, _ := netip.AddrFromSlice(a.AsSlice())
	return netip.AddrPortFrom(addr.Unmap(), port)
}

// tcpDecision is what happens to one TCP stream.
type tcpDecision struct {
	dns    bool   // answered here as DNS over TCP
	name   string // the name of a synthetic address
	reason string // non-empty: reset and recorded as blocked
}

// decideTCP applies ruling G3 to a destination. A stream to a synthetic
// address goes to av-proxy on any port, since av-proxy identifies the
// protocol by its first bytes; a stream to a direct address only on an
// HTTP or HTTPS port. Everything else is reset.
func (g *Gateway) decideTCP(dst netip.AddrPort) tcpDecision {
	a := dst.Addr()
	switch {
	case dst.Port() == dnsPort:
		return tcpDecision{dns: true}
	case a == netip.MustParseAddr(GatewayIP):
		return tcpDecision{reason: ReasonGatewayService}
	case inSubnet(a):
		return tcpDecision{reason: ReasonVMNetwork}
	case dnsgate.InPool(a):
		name, ok := g.dns.Table.Name(a)
		if !ok {
			return tcpDecision{reason: ReasonNotHandedOut}
		}
		return tcpDecision{name: name}
	case !httpPorts[dst.Port()]:
		return tcpDecision{reason: ReasonProtocolNotSupported}
	}
	if err := g.guard.Check(a); err != nil {
		return tcpDecision{reason: ReasonAddressBlocked}
	}
	return tcpDecision{}
}

func (g *Gateway) handleTCP(req *tcp.ForwarderRequest) {
	id := req.ID()
	dst := addrPort(id.LocalAddress, id.LocalPort)
	d := g.decideTCP(dst)
	if d.reason != "" {
		req.Complete(true)
		g.recordBlockedTCP(dst, d.name, d.reason)
		return
	}
	if g.active.Add(1) > int64(g.limits.Connections) {
		g.active.Add(-1)
		req.Complete(false)
		g.n.Counters().Add(KindConnectionLimit)
		return
	}
	release := func() { g.active.Add(-1) }
	var out net.Conn
	if !d.dns {
		var err error
		hid := g.newID()
		out, err = g.proxy.Open(handoff.Header{ID: hid, Name: d.name, Addr: dst.Addr(), Port: dst.Port()})
		if err != nil {
			req.Complete(true)
			release()
			g.n.Counters().Add(KindProxyUnavailable)
			ts := g.micros()
			g.recordLimited(wire.Connection{
				ID: hid, StartTs: ts, EndTs: ts, Protocol: "tcp",
				Visibility: wire.VisibilityDropped, Name: d.name,
				Address: dst.Addr().String(), Port: int(dst.Port()),
				PacketsUp: 1, Status: wire.StatusReset, Reason: ReasonHandoffFailed,
			})
			if errors.Is(err, handoff.ErrChannelDown) {
				g.proxyDown(err)
			} else {
				if n := g.handoffFailures.Add(1); n == 1 || n%HandoffFailureLogEvery == 0 {
					g.n.log.Error("cannot hand a stream to av-proxy", "reason", err.Error(), "refused", n)
				}
			}
			return
		}
	}
	var wq waiter.Queue
	ep, terr := req.CreateEndpoint(&wq)
	if terr != nil {
		req.Complete(true)
		if out != nil {
			_ = out.Close()
		}
		release()
		return
	}
	req.Complete(false)
	in := gonet.NewTCPConn(&wq, ep)
	if !g.track(in) {
		_ = in.Close()
		if out != nil {
			_ = out.Close()
		}
		release()
		return
	}
	if out != nil && !g.track(out) {
		g.untrack(in)
		_ = out.Close()
		release()
		return
	}
	g.wg.Add(1)
	go func() {
		defer g.wg.Done()
		defer release()
		defer g.untrack(in)
		if d.dns {
			g.serveDNSTCP(in, dst)
			return
		}
		defer g.untrack(out)
		pipe(in, out)
	}()
}

// proxyDown logs once that the channel to av-proxy is gone and tells the
// caller, which ends the run.
func (g *Gateway) proxyDown(err error) {
	g.downOnce.Do(func() {
		g.n.log.Error("the channel to av-proxy is gone", "reason", err.Error())
		if g.down != nil {
			g.down(err)
		}
	})
}

// recordLimited writes a record the guest can cause at will, within the
// blocked-record bucket, and counts the rest (review B1-5).
func (g *Gateway) recordLimited(c wire.Connection) {
	if !g.blocked.Allow() {
		g.n.Counters().Add(KindRecordRateLimit)
		return
	}
	g.records(c)
}

func (g *Gateway) recordBlockedTCP(dst netip.AddrPort, name, reason string) {
	ts := g.micros()
	g.recordLimited(wire.Connection{
		ID: g.newID(), StartTs: ts, EndTs: ts, Protocol: "tcp",
		Visibility: wire.VisibilityBlocked, Name: name,
		Address: dst.Addr().String(), Port: int(dst.Port()),
		PacketsUp: 1, Status: wire.StatusBlocked, Reason: reason,
	})
}

func (g *Gateway) recordDNS(dst netip.Addr, o dnsgate.Outcome, up, packets int) {
	ts := g.micros()
	c := wire.Connection{
		ID: g.newID(), StartTs: ts, EndTs: ts, Protocol: "dns",
		Visibility: wire.VisibilityInspected, Name: o.Name,
		Address: dst.String(), Port: dnsPort,
		BytesUp: uint64(up), BytesDown: uint64(len(o.Reply)),
		PacketsUp: uint64(packets), PacketsDown: uint64(packets),
		Status: wire.StatusCompleted, Reason: o.Reason,
	}
	if o.Refused {
		c.Visibility, c.Status = wire.VisibilityBlocked, wire.StatusRefused
	}
	if o.TableFull {
		// Review B1-3: counted, and recorded with its name, within the
		// blocked-record bucket.
		g.n.Counters().Add(dnsgate.DropTableFull)
		g.recordLimited(c)
		return
	}
	g.records(c)
}

func (g *Gateway) handleUDP(id stack.TransportEndpointID, pkt *stack.PacketBuffer) bool {
	switch id.LocalPort {
	case dnsPort:
		g.serveDNSUDP(id, pkt)
	case 443:
		g.n.Counters().Add(KindQUIC)
	default:
		g.n.Counters().Add(KindUDP)
	}
	return true
}

// serveDNSUDP answers one query on any address. The reply goes out from
// the address the guest asked as one datagram written straight to the
// route, with no endpoint: an endpoint bound to the query's four-tuple
// would refuse, or swallow, a second query from the same guest socket while
// the first reply is still going out (review B1-6).
func (g *Gateway) serveDNSUDP(id stack.TransportEndpointID, pkt *stack.PacketBuffer) {
	query := pkt.Data().AsRange().ToSlice()
	o := g.dns.Answer(query, dnsgate.UDP)
	if o.Drop != "" {
		g.n.Counters().Add(o.Drop)
		return
	}
	dst := addrPort(id.LocalAddress, id.LocalPort).Addr()
	g.recordDNS(dst, o, len(query), 1)
	select {
	case g.dnsFlows <- struct{}{}:
	default:
		g.n.Counters().Add(KindDNSFlowLimit)
		return
	}
	g.wg.Add(1)
	go func() {
		defer g.wg.Done()
		defer func() { <-g.dnsFlows }()
		if terr := g.writeUDP(id, o.Reply); terr != nil {
			g.n.Counters().Add(KindDNSReplyFailed)
		}
	}()
}

// writeUDP sends payload to the guest as one UDP datagram from the local
// end of id, the address and port the guest sent its query to.
func (g *Gateway) writeUDP(id stack.TransportEndpointID, payload []byte) tcpip.Error {
	r, terr := g.n.Stack().FindRoute(g.n.NIC(), id.LocalAddress, id.RemoteAddress, ipv4.ProtocolNumber, false)
	if terr != nil {
		return terr
	}
	defer r.Release()
	pkt := stack.NewPacketBuffer(stack.PacketBufferOptions{
		ReserveHeaderBytes: header.UDPMinimumSize + int(r.MaxHeaderLength()),
		Payload:            buffer.MakeWithData(payload),
	})
	defer pkt.DecRef()
	u := header.UDP(pkt.TransportHeader().Push(header.UDPMinimumSize))
	pkt.TransportProtocolNumber = udp.ProtocolNumber
	length := uint16(pkt.Size())
	u.Encode(&header.UDPFields{SrcPort: id.LocalPort, DstPort: id.RemotePort, Length: length})
	if r.RequiresTXTransportChecksum() {
		xsum := u.CalculateChecksum(checksum.Combine(r.PseudoHeaderChecksum(udp.ProtocolNumber, length), pkt.Data().Checksum()))
		// RFC 768: a sum of all ones is sent as is, never as zero.
		if xsum != math.MaxUint16 {
			xsum = ^xsum
		}
		u.SetChecksum(xsum)
	}
	return r.WritePacket(stack.NetworkHeaderParams{Protocol: udp.ProtocolNumber, TTL: r.DefaultTTL()}, pkt)
}

// serveDNSTCP answers queries on one stream, each with its two-byte length
// (RFC 1035 4.2.2), until the stream ends or is idle.
func (g *Gateway) serveDNSTCP(c net.Conn, dst netip.AddrPort) {
	var lb [2]byte
	for {
		_ = c.SetReadDeadline(time.Now().Add(dnsTCPIdle))
		if _, err := io.ReadFull(c, lb[:]); err != nil {
			return
		}
		size := int(binary.BigEndian.Uint16(lb[:]))
		if size == 0 || size > dnsgate.MaxQueryBytes {
			g.n.Counters().Add(dnsgate.DropMalformed)
			return
		}
		q := make([]byte, size)
		if _, err := io.ReadFull(c, q); err != nil {
			return
		}
		o := g.dns.Answer(q, dnsgate.TCP)
		if o.Drop != "" {
			g.n.Counters().Add(o.Drop)
			if o.Drop == dnsgate.DropMalformed {
				return
			}
			continue
		}
		g.recordDNS(dst.Addr(), o, size+2, 1)
		msg := binary.BigEndian.AppendUint16(make([]byte, 0, 2+len(o.Reply)), uint16(len(o.Reply)))
		_ = c.SetWriteDeadline(time.Now().Add(dnsTCPIdle))
		if _, err := c.Write(append(msg, o.Reply...)); err != nil {
			return
		}
	}
}

// halfCloser is a connection whose sending side can be closed alone.
type halfCloser interface {
	CloseWrite() error
}

// pipe copies both ways until both sides have finished, passing each side's
// end of stream on to the other. The caller closes both.
func pipe(a, b net.Conn) {
	var wg sync.WaitGroup
	copyHalf := func(dst, src net.Conn) {
		defer wg.Done()
		buf := make([]byte, copyBufferBytes)
		// The wrappers hide ReadFrom and WriteTo, so the copy uses buf and
		// stays inside the buffer budget.
		_, err := io.CopyBuffer(struct{ io.Writer }{dst}, struct{ io.Reader }{src}, buf)
		if hc, ok := dst.(halfCloser); ok && err == nil {
			_ = hc.CloseWrite()
			return
		}
		_ = dst.Close()
		_ = src.Close()
	}
	wg.Add(2)
	go copyHalf(a, b)
	go copyHalf(b, a)
	wg.Wait()
}

// String describes the limits, for the ready line.
func (l Limits) String() string {
	return fmt.Sprintf("connections=%d pendingHandshakes=%d dnsFlows=%d blockedRecords=%d/s,burst=%d",
		l.Connections, l.PendingHandshakes, l.DNSFlows, l.BlockedRecordRate, l.BlockedRecordBurst)
}

// Limits returns the limits in force.
func (g *Gateway) Limits() Limits { return g.limits }
