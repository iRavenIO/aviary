package netstack_test

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/netip"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/miekg/dns"
	"gitlab.com/koushamad/aviary/gateway/internal/dnsgate"
	"gitlab.com/koushamad/aviary/gateway/internal/netstack"
	"gitlab.com/koushamad/aviary/gateway/internal/netstack/handoff"
	"gitlab.com/koushamad/aviary/gateway/internal/netstack/netstacktest"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
)

// fakeProxy stands in for av-proxy: it echoes every stream back, unless
// hold is set, and keeps the headers it was given.
type fakeProxy struct {
	mu      sync.Mutex
	headers []handoff.Header
	hold    chan struct{} // when set, Open waits on it
	fail    bool
	errs    []error // returned in turn by the first calls, before the rest succeed
}

func (p *fakeProxy) Open(h handoff.Header) (net.Conn, error) {
	if p.hold != nil {
		<-p.hold
	}
	p.mu.Lock()
	p.headers = append(p.headers, h)
	fail := p.fail
	var next error
	if len(p.errs) > 0 {
		next, p.errs = p.errs[0], p.errs[1:]
	}
	p.mu.Unlock()
	if fail {
		return nil, handoff.ErrChannelDown
	}
	if next != nil {
		return nil, next
	}
	local, remote := net.Pipe()
	go func() {
		defer func() { _ = remote.Close() }()
		_, _ = io.Copy(remote, remote)
	}()
	return local, nil
}

func (p *fakeProxy) seen() []handoff.Header {
	p.mu.Lock()
	defer p.mu.Unlock()
	return append([]handoff.Header(nil), p.headers...)
}

type sink struct {
	mu   sync.Mutex
	recs []wire.Message
}

func (s *sink) add(m wire.Message) {
	if err := m.Validate(); err != nil {
		panic("an invalid record: " + err.Error())
	}
	s.mu.Lock()
	s.recs = append(s.recs, m)
	s.mu.Unlock()
}

func (s *sink) connections() []wire.Connection {
	s.mu.Lock()
	defer s.mu.Unlock()
	var out []wire.Connection
	for _, m := range s.recs {
		if c, ok := m.(wire.Connection); ok {
			out = append(out, c)
		}
	}
	return out
}

type rig struct {
	n     *netstack.Netstack
	gw    *netstack.Gateway
	conn  net.Conn
	proxy *fakeProxy
	recs  *sink
	dns   *dnsgate.Gate
}

func startGateway(t *testing.T, cfg netstack.GatewayConfig) *rig {
	t.Helper()
	r := &rig{proxy: &fakeProxy{}, recs: &sink{}, dns: dnsgate.New(time.Now)}
	if p, ok := cfg.Proxy.(*fakeProxy); ok {
		r.proxy = p
	}
	if cfg.DNS != nil {
		r.dns = cfg.DNS
	}
	cfg.DNS, cfg.Proxy, cfg.Records = r.dns, r.proxy, r.recs.add
	r.n, r.conn = netstacktest.Start(t, func(n *netstack.Netstack) {
		gw, err := netstack.Install(n, cfg)
		if err != nil {
			t.Fatal(err)
		}
		r.gw = gw
		t.Cleanup(func() {
			gw.Close()
			gw.Wait()
		})
	})
	return r
}

func query(t *testing.T, name string, qtype uint16) []byte {
	t.Helper()
	m := new(dns.Msg)
	m.SetQuestion(name, qtype)
	b, err := m.Pack()
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func resolve(t *testing.T, g *netstacktest.Guest, server, name string) netip.Addr {
	t.Helper()
	b, err := g.ExchangeUDP(server+":53", query(t, name, dns.TypeA), 30*time.Second)
	if err != nil {
		t.Fatalf("DNS to %s: %v", server, err)
	}
	var m dns.Msg
	if err := m.Unpack(b); err != nil || len(m.Answer) != 1 {
		t.Fatalf("DNS reply %v, %v", m.Answer, err)
	}
	a, _ := netip.AddrFromSlice(m.Answer[0].(*dns.A).A.To4())
	return a
}

func echo(t *testing.T, c net.Conn) {
	t.Helper()
	_ = c.SetDeadline(time.Now().Add(30 * time.Second))
	if _, err := c.Write([]byte("hello")); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 5)
	if _, err := io.ReadFull(c, buf); err != nil || string(buf) != "hello" {
		t.Fatalf("echo gave %q, %v", buf, err)
	}
}

// refused dials addr and expects a reset, not a timeout.
func refused(t *testing.T, g *netstacktest.Guest, addr string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	c, err := g.DialTCP(ctx, addr)
	if err == nil {
		_ = c.Close()
		t.Fatalf("a TCP connection to %s was made", addr)
	}
	if ctx.Err() != nil {
		t.Fatalf("TCP to %s timed out; want a reset", addr)
	}
}

func waitFor(t *testing.T, what string, ok func() bool) {
	t.Helper()
	deadline := time.Now().Add(30 * time.Second)
	for !ok() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestInstallRefusesAMissingPart(t *testing.T) {
	n, err := netstack.New(netstack.Config{GuestMAC: netstacktest.GuestMAC})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := netstack.Install(n, netstack.GatewayConfig{}); err == nil {
		t.Fatal("Install took a config without DNS, proxy or records")
	}
	bad := netstack.GatewayConfig{
		DNS: dnsgate.New(nil), Proxy: &fakeProxy{}, Records: func(wire.Message) {},
		AllowPrivate: []netip.Prefix{netip.MustParsePrefix("0.0.0.0/0")},
	}
	if _, err := netstack.Install(n, bad); err == nil {
		t.Fatal("Install took allowPrivate 0.0.0.0/0")
	}
}

// TestDNSAnswersOnAnyAddress: every A query gets a synthetic address, from
// any server address, and the query never leaves (there is nowhere for it
// to go: the test has no network).
func TestDNSAnswersOnAnyAddress(t *testing.T) {
	r := startGateway(t, netstack.GatewayConfig{})
	g := netstacktest.NewGuest(t, r.conn)
	a := resolve(t, g, netstack.GatewayIP, "api.example.com.")
	b := resolve(t, g, "8.8.8.8", "api.example.com.")
	if a != b || !dnsgate.InPool(a) {
		t.Fatalf("addresses %s and %s", a, b)
	}
	waitFor(t, "two DNS records", func() bool { return len(r.recs.connections()) >= 2 })
	for _, c := range r.recs.connections() {
		if c.Protocol != "dns" || c.Name != "api.example.com" || c.Port != 53 || c.Status != wire.StatusCompleted {
			t.Errorf("record %+v", c)
		}
	}
	// AAAA gets an empty answer.
	reply, err := g.ExchangeUDP("8.8.8.8:53", query(t, "api.example.com.", dns.TypeAAAA), 30*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	var m dns.Msg
	if err := m.Unpack(reply); err != nil || len(m.Answer) != 0 || m.Rcode != dns.RcodeSuccess {
		t.Fatalf("AAAA reply %v, %v", m.Answer, err)
	}
}

func TestDNSOverTCP(t *testing.T) {
	r := startGateway(t, netstack.GatewayConfig{})
	g := netstacktest.NewGuest(t, r.conn)
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	c, err := g.DialTCP(ctx, "1.1.1.1:53")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = c.Close() }()
	q := query(t, "tcp.example.com.", dns.TypeA)
	_ = c.SetDeadline(time.Now().Add(30 * time.Second))
	if _, err := c.Write(append(binary.BigEndian.AppendUint16(nil, uint16(len(q))), q...)); err != nil {
		t.Fatal(err)
	}
	var lb [2]byte
	if _, err := io.ReadFull(c, lb[:]); err != nil {
		t.Fatal(err)
	}
	body := make([]byte, binary.BigEndian.Uint16(lb[:]))
	if _, err := io.ReadFull(c, body); err != nil {
		t.Fatal(err)
	}
	var m dns.Msg
	if err := m.Unpack(body); err != nil || len(m.Answer) != 1 {
		t.Fatalf("reply %v, %v", m.Answer, err)
	}
	if len(r.proxy.seen()) != 0 {
		t.Error("DNS over TCP went to av-proxy")
	}
	// A length over the limit ends the stream and is counted.
	if _, err := c.Write([]byte{0xff, 0xff}); err != nil {
		t.Fatal(err)
	}
	if _, err := io.ReadFull(c, lb[:]); err == nil {
		t.Fatal("the stream stayed open after an oversized query")
	}
	if r.n.Counters().Get(dnsgate.DropMalformed) == 0 {
		t.Error("the oversized query was not counted")
	}
}

// TestSyntheticAddressIsHandedOffWithItsName: G2 and G6.
func TestSyntheticAddressIsHandedOffWithItsName(t *testing.T) {
	r := startGateway(t, netstack.GatewayConfig{})
	g := netstacktest.NewGuest(t, r.conn)
	a := resolve(t, g, netstack.GatewayIP, "api.example.com.")
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	// Any port: av-proxy decides by the first bytes.
	c, err := g.DialTCP(ctx, netip.AddrPortFrom(a, 8443).String())
	if err != nil {
		t.Fatal(err)
	}
	echo(t, c)
	_ = c.Close()
	hs := r.proxy.seen()
	if len(hs) != 1 || hs[0].Name != "api.example.com" || hs[0].Addr != a || hs[0].Port != 8443 || hs[0].ID == 0 {
		t.Fatalf("headers %+v", hs)
	}
}

func TestDirectAddressOnHTTPPortsIsHandedOffWithoutAName(t *testing.T) {
	r := startGateway(t, netstack.GatewayConfig{})
	g := netstacktest.NewGuest(t, r.conn)
	for _, addr := range []string{"203.0.113.10:80", "203.0.113.10:443"} {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		c, err := g.DialTCP(ctx, addr)
		cancel()
		if err != nil {
			t.Fatal(err)
		}
		echo(t, c)
		_ = c.Close()
	}
	for _, h := range r.proxy.seen() {
		if h.Name != "" || h.Addr != netip.MustParseAddr("203.0.113.10") {
			t.Errorf("header %+v", h)
		}
	}
}

// TestOtherStreamsAreResetAndRecorded: ruling G3, and the guest addressing
// the gateway's own services or its own network.
func TestOtherStreamsAreResetAndRecorded(t *testing.T) {
	r := startGateway(t, netstack.GatewayConfig{})
	g := netstacktest.NewGuest(t, r.conn)
	cases := map[string]string{
		"203.0.113.10:22":          netstack.ReasonProtocolNotSupported,
		"203.0.113.10:8080":        netstack.ReasonProtocolNotSupported,
		netstack.GatewayIP + ":80": netstack.ReasonGatewayService,
		netstack.GatewayIP + ":22": netstack.ReasonGatewayService,
		"192.168.127.9:443":        netstack.ReasonVMNetwork,
		"198.18.9.9:443":           netstack.ReasonNotHandedOut,
		"10.0.0.1:443":             netstack.ReasonAddressBlocked,
		"169.254.169.254:80":       netstack.ReasonAddressBlocked,
		"192.168.1.1:443":          netstack.ReasonAddressBlocked,
		"100.64.0.1:80":            netstack.ReasonAddressBlocked,
	}
	for addr := range cases {
		refused(t, g, addr)
	}
	if len(r.proxy.seen()) != 0 {
		t.Fatalf("blocked streams reached av-proxy: %+v", r.proxy.seen())
	}
	waitFor(t, "the blocked records", func() bool { return len(r.recs.connections()) >= len(cases) })
	got := map[string]string{}
	for _, c := range r.recs.connections() {
		if c.Protocol != "tcp" || c.Status != wire.StatusBlocked || c.Visibility != wire.VisibilityBlocked {
			t.Errorf("record %+v", c)
		}
		got[netip.AddrPortFrom(netip.MustParseAddr(c.Address), uint16(c.Port)).String()] = c.Reason
	}
	for addr, reason := range cases {
		if got[addr] != reason {
			t.Errorf("%s: reason %q, want %q", addr, got[addr], reason)
		}
	}
}

func TestAllowPrivateOpensADirectAddress(t *testing.T) {
	r := startGateway(t, netstack.GatewayConfig{AllowPrivate: []netip.Prefix{netip.MustParsePrefix("10.0.0.0/24")}})
	g := netstacktest.NewGuest(t, r.conn)
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	c, err := g.DialTCP(ctx, "10.0.0.1:443")
	if err != nil {
		t.Fatal(err)
	}
	echo(t, c)
	_ = c.Close()
	refused(t, g, "10.0.1.1:443")
}

func TestUDPOtherThanDNSIsDroppedAndCounted(t *testing.T) {
	r := startGateway(t, netstack.GatewayConfig{})
	g := netstacktest.NewGuest(t, r.conn)
	for _, addr := range []string{"203.0.113.10:123", "203.0.113.10:443"} {
		if _, err := g.ExchangeUDP(addr, []byte("x"), 300*time.Millisecond); !errors.Is(err, os.ErrDeadlineExceeded) {
			t.Errorf("%s: %v, want no answer", addr, err)
		}
	}
	c := r.n.Counters()
	waitFor(t, "the UDP and QUIC drops", func() bool { return c.Get(netstack.KindUDP) >= 1 && c.Get(netstack.KindQUIC) >= 1 })
	if len(r.recs.connections()) != 0 {
		t.Error("a dropped datagram was recorded")
	}
}

func TestProxyFailureResetsAndCounts(t *testing.T) {
	r := startGateway(t, netstack.GatewayConfig{Proxy: &fakeProxy{fail: true}})
	g := netstacktest.NewGuest(t, r.conn)
	refused(t, g, "203.0.113.10:443")
	if r.n.Counters().Get(netstack.KindProxyUnavailable) == 0 {
		t.Error("the failed hand-off was not counted")
	}
	if r.gw.Active() != 0 {
		t.Errorf("%d connections still counted", r.gw.Active())
	}
}

// TestConnectionLimit: over the limit a SYN is dropped and counted, and a
// slot comes back when a connection ends.
func TestConnectionLimit(t *testing.T) {
	r := startGateway(t, netstack.GatewayConfig{Limits: netstack.Limits{Connections: 1}})
	g := netstacktest.NewGuest(t, r.conn)
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	first, err := g.DialTCP(ctx, "203.0.113.10:443")
	if err != nil {
		t.Fatal(err)
	}
	echo(t, first)
	ctx2, cancel2 := context.WithTimeout(context.Background(), 700*time.Millisecond)
	defer cancel2()
	if c, err := g.DialTCP(ctx2, "203.0.113.10:80"); err == nil {
		_ = c.Close()
		t.Fatal("a second connection was made over the limit of one")
	}
	if r.n.Counters().Get(netstack.KindConnectionLimit) == 0 {
		t.Fatal("the connection over the limit was not counted")
	}
	_ = first.Close()
	waitFor(t, "the slot to come back", func() bool { return r.gw.Active() == 0 })
}

// TestPendingHandshakeLimit: raw SYNs while av-proxy does not answer fill the
// handshake slots; the rest are dropped and counted.
func TestPendingHandshakeLimit(t *testing.T) {
	hold := make(chan struct{})
	r := startGateway(t, netstack.GatewayConfig{Proxy: &fakeProxy{hold: hold}, Limits: netstack.Limits{PendingHandshakes: 2}})
	t.Cleanup(func() { close(hold) })
	guest, _ := net.ParseMAC(netstacktest.GuestMAC)
	gw, _ := net.ParseMAC(netstack.GatewayMAC)
	dst := netip.MustParseAddrPort("203.0.113.10:443")
	for i := 0; i < 6; i++ {
		src := netip.AddrPortFrom(netip.MustParseAddr(netstack.GuestIP), uint16(40000+i))
		if _, err := r.conn.Write(netstacktest.TCPSynFrame(guest, gw, src, dst)); err != nil {
			t.Fatal(err)
		}
	}
	waitFor(t, "the pending-limit counter", func() bool {
		d, _ := r.gw.DropCounters()
		for _, c := range d.Counters {
			if c.Kind == netstack.KindPendingLimit && c.Packets >= 4 {
				return true
			}
		}
		return false
	})
}

func TestDNSRateLimit(t *testing.T) {
	now := time.Unix(1_800_000_000, 0)
	gate := dnsgate.New(func() time.Time { return now })
	gate.Limiter = dnsgate.NewLimiter(1, 1, func() time.Time { return now })
	r := startGateway(t, netstack.GatewayConfig{DNS: gate})
	g := netstacktest.NewGuest(t, r.conn)
	resolve(t, g, netstack.GatewayIP, "one.example.com.")
	if _, err := g.ExchangeUDP(netstack.GatewayIP+":53", query(t, "two.example.com.", dns.TypeA), 300*time.Millisecond); !errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("a query over the rate got %v", err)
	}
	// The count may land after the guest's deadline on a loaded machine.
	waitFor(t, "the count of the query over the rate", func() bool {
		return r.n.Counters().Get(dnsgate.DropRateLimit) == 1
	})
}

// TestRefusedNamesGetNXDOMAINAndABlockedRecord.
func TestRefusedNamesGetNXDOMAINAndABlockedRecord(t *testing.T) {
	r := startGateway(t, netstack.GatewayConfig{})
	g := netstacktest.NewGuest(t, r.conn)
	b, err := g.ExchangeUDP("8.8.8.8:53", query(t, "localhost.", dns.TypeA), 30*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	var m dns.Msg
	if err := m.Unpack(b); err != nil || m.Rcode != dns.RcodeNameError || len(m.Answer) != 0 {
		t.Fatalf("reply %v rcode %d, %v", m.Answer, m.Rcode, err)
	}
	waitFor(t, "a record", func() bool { return len(r.recs.connections()) == 1 })
	c := r.recs.connections()[0]
	if c.Status != wire.StatusRefused || c.Visibility != wire.VisibilityBlocked || c.Name != "" {
		t.Fatalf("record %+v", c)
	}
}

// TestSpoofedAndMalformedFramesFromTheGuest: the stack never answers them
// and counts each.
func TestSpoofedAndMalformedFramesFromTheGuest(t *testing.T) {
	r := startGateway(t, netstack.GatewayConfig{})
	guest, _ := net.ParseMAC(netstacktest.GuestMAC)
	gw, _ := net.ParseMAC(netstack.GatewayMAC)
	other, _ := net.ParseMAC("02:00:00:aa:bb:99")
	q := query(t, "spoof.example.com.", dns.TypeA)
	dnsTo := netip.MustParseAddrPort("8.8.8.8:53")
	frames := map[string][]byte{
		netstack.KindSpoofedSource: netstacktest.UDPFrame(guest, gw, netip.MustParseAddrPort("192.168.127.9:5000"), dnsTo, q),
		netstack.KindForeignFrame:  netstacktest.UDPFrame(other, gw, netip.MustParseAddrPort(netstack.GuestIP+":5000"), dnsTo, q),
	}
	bad := netstacktest.UDPFrame(guest, gw, netip.MustParseAddrPort(netstack.GuestIP+":5000"), dnsTo, q)
	bad[14+10] ^= 0xff // the IPv4 checksum
	frames[netstack.KindMalformed] = bad
	for _, f := range frames {
		if _, err := r.conn.Write(f); err != nil {
			t.Fatal(err)
		}
	}
	_ = r.conn.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
	buf := make([]byte, 2048)
	for {
		n, err := r.conn.Read(buf)
		if err != nil {
			break
		}
		if n > 14+20+8 && buf[14+9] == 17 {
			t.Fatal("a spoofed or malformed query got a UDP reply")
		}
	}
	for kind := range frames {
		// The stack may count a frame after the read above gave up on a loaded machine.
		waitFor(t, "the count of "+kind, func() bool { return r.n.Counters().Get(kind) == 1 })
		if r.n.Counters().Get(kind) != 1 {
			t.Errorf("%s counted %d", kind, r.n.Counters().Get(kind))
		}
	}
	if r.dns.Table.Len() != 0 {
		t.Error("a dropped query reached the name table")
	}
}

// TestLoopbackAndThisNetworkAreDroppedAndCounted: the stack would drop these
// silently; the filter counts them, and nothing reaches av-proxy.
func TestLoopbackAndThisNetworkAreDroppedAndCounted(t *testing.T) {
	r := startGateway(t, netstack.GatewayConfig{AllowPrivate: []netip.Prefix{netip.MustParsePrefix("10.0.0.0/8")}})
	guest, _ := net.ParseMAC(netstacktest.GuestMAC)
	gw, _ := net.ParseMAC(netstack.GatewayMAC)
	src := netip.MustParseAddrPort(netstack.GuestIP + ":40000")
	for _, addr := range []string{"127.0.0.1:443", "0.0.0.0:80"} {
		if _, err := r.conn.Write(netstacktest.TCPSynFrame(guest, gw, src, netip.MustParseAddrPort(addr))); err != nil {
			t.Fatal(err)
		}
	}
	waitFor(t, "the martian drops", func() bool { return r.n.Counters().Get(netstack.KindMartian) >= 2 })
	if len(r.proxy.seen()) != 0 {
		t.Fatal("a stream to loopback reached av-proxy")
	}
}

// TestConcurrentDNSQueriesFromOneSocketAllGetReplies: review B1-6. A
// resolver that sends several queries from one socket at once gets every
// reply.
func TestConcurrentDNSQueriesFromOneSocketAllGetReplies(t *testing.T) {
	r := startGateway(t, netstack.GatewayConfig{})
	g := netstacktest.NewGuest(t, r.conn)
	server := tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4(netip.MustParseAddr("8.8.8.8").As4()), Port: 53}
	for round := 0; round < 5; round++ {
		conn, err := gonet.DialUDP(g.Stack, nil, &server, ipv4.ProtocolNumber)
		if err != nil {
			t.Fatal(err)
		}
		want := map[uint16]bool{}
		for i := 0; i < 8; i++ {
			m := new(dns.Msg)
			qtype := dns.TypeA
			if i%2 == 1 {
				qtype = dns.TypeAAAA
			}
			m.SetQuestion(fmt.Sprintf("q%d.example.com.", i/2), qtype)
			m.Id = uint16(round*100 + i + 1)
			b, err := m.Pack()
			if err != nil {
				t.Fatal(err)
			}
			if _, err := conn.Write(b); err != nil {
				t.Fatal(err)
			}
			want[m.Id] = true
		}
		_ = conn.SetReadDeadline(time.Now().Add(30 * time.Second))
		buf := make([]byte, 2048)
		for len(want) > 0 {
			k, err := conn.Read(buf)
			if err != nil {
				t.Fatalf("round %d: %d of 8 replies missing: %v", round, len(want), err)
			}
			var m dns.Msg
			if err := m.Unpack(buf[:k]); err != nil {
				t.Fatal(err)
			}
			delete(want, m.Id)
		}
		_ = conn.Close()
	}
	c := r.n.Counters()
	if c.Get(netstack.KindDNSFlowLimit) != 0 || c.Get(netstack.KindDNSReplyFailed) != 0 {
		t.Errorf("replies counted as lost: flow limit %d, failed %d", c.Get(netstack.KindDNSFlowLimit), c.Get(netstack.KindDNSReplyFailed))
	}
}

// TestBlockedRecordsAreRateLimited: review B1-5. A flood of refused SYNs
// writes at most the bucket's records; the rest are counted, not queued.
func TestBlockedRecordsAreRateLimited(t *testing.T) {
	r := startGateway(t, netstack.GatewayConfig{Limits: netstack.Limits{BlockedRecordRate: 1, BlockedRecordBurst: 3}})
	guest, _ := net.ParseMAC(netstacktest.GuestMAC)
	gw, _ := net.ParseMAC(netstack.GatewayMAC)
	dst := netip.MustParseAddrPort("203.0.113.10:22")
	const syns = 20
	start := time.Now()
	for i := 0; i < syns; i++ {
		src := netip.AddrPortFrom(netip.MustParseAddr(netstack.GuestIP), uint16(41000+i))
		if _, err := r.conn.Write(netstacktest.TCPSynFrame(guest, gw, src, dst)); err != nil {
			t.Fatal(err)
		}
	}
	c := r.n.Counters()
	waitFor(t, "every SYN recorded or counted", func() bool {
		return uint64(len(r.recs.connections()))+c.Get(netstack.KindRecordRateLimit) == syns
	})
	allowed := 3 + int(time.Since(start).Seconds()) + 1
	if got := len(r.recs.connections()); got > allowed || got == 0 {
		t.Fatalf("%d blocked records written, want 1 to %d", got, allowed)
	}
}

// TestFullNameTableAnswersServfailAndRecords: review B1-3.
func TestFullNameTableAnswersServfailAndRecords(t *testing.T) {
	gate := dnsgate.New(time.Now)
	gate.Table = dnsgate.NewTable(1)
	r := startGateway(t, netstack.GatewayConfig{DNS: gate})
	g := netstacktest.NewGuest(t, r.conn)
	resolve(t, g, netstack.GatewayIP, "one.example.com.")
	b, err := g.ExchangeUDP(netstack.GatewayIP+":53", query(t, "two.example.com.", dns.TypeA), 30*time.Second)
	if err != nil {
		t.Fatalf("a query with the table full got no reply: %v", err)
	}
	var m dns.Msg
	if err := m.Unpack(b); err != nil || m.Rcode != dns.RcodeServerFailure || len(m.Answer) != 0 {
		t.Fatalf("reply %v rcode %d, %v", m.Answer, m.Rcode, err)
	}
	if r.n.Counters().Get(dnsgate.DropTableFull) != 1 {
		t.Error("the full table was not counted")
	}
	waitFor(t, "the table-full record", func() bool { return len(r.recs.connections()) == 2 })
	c := r.recs.connections()[1]
	if c.Name != "two.example.com" || c.Status != wire.StatusRefused || c.Reason != dnsgate.ReasonTableFull {
		t.Fatalf("record %+v", c)
	}
}

// TestOneFailedHandoffIsRecordedAndTheNextStreamGoes: review B1-7. A
// passing hand-off failure resets only its stream, with a record, and does
// not end the run.
func TestOneFailedHandoffIsRecordedAndTheNextStreamGoes(t *testing.T) {
	var downs atomic.Int32
	r := startGateway(t, netstack.GatewayConfig{
		Proxy:     &fakeProxy{errs: []error{handoff.ErrSendFailed}},
		ProxyDown: func(error) { downs.Add(1) },
	})
	g := netstacktest.NewGuest(t, r.conn)
	refused(t, g, "203.0.113.10:443")
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	c, err := g.DialTCP(ctx, "203.0.113.10:443")
	if err != nil {
		t.Fatalf("the stream after a failed hand-off: %v", err)
	}
	echo(t, c)
	_ = c.Close()
	if downs.Load() != 0 {
		t.Error("a passing failure ended the run")
	}
	waitFor(t, "the hand-off record", func() bool { return len(r.recs.connections()) >= 1 })
	rec := r.recs.connections()[0]
	if rec.Reason != netstack.ReasonHandoffFailed || rec.Status != wire.StatusReset || rec.Address != "203.0.113.10" || rec.Port != 443 {
		t.Fatalf("record %+v", rec)
	}
}

// TestGoneProxyChannelEndsTheRunOnce: with av-proxy's end gone the gateway
// tells its caller once, and still records each refused stream.
func TestGoneProxyChannelEndsTheRunOnce(t *testing.T) {
	var downs atomic.Int32
	r := startGateway(t, netstack.GatewayConfig{
		Proxy: &fakeProxy{fail: true},
		ProxyDown: func(err error) {
			if !errors.Is(err, handoff.ErrChannelDown) {
				t.Errorf("ProxyDown with %v", err)
			}
			downs.Add(1)
		},
	})
	g := netstacktest.NewGuest(t, r.conn)
	refused(t, g, "203.0.113.10:443")
	refused(t, g, "203.0.113.10:80")
	waitFor(t, "two hand-off records", func() bool { return len(r.recs.connections()) >= 2 })
	if downs.Load() != 1 {
		t.Errorf("ProxyDown called %d times, want 1", downs.Load())
	}
}

// lockedBuffer is a log sink safe for the gateway's goroutines.
type lockedBuffer struct {
	mu sync.Mutex
	b  strings.Builder
}

func (l *lockedBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}

func (l *lockedBuffer) lines(substr string) []string {
	l.mu.Lock()
	defer l.mu.Unlock()
	var out []string
	for _, line := range strings.Split(l.b.String(), "\n") {
		if strings.Contains(line, substr) {
			out = append(out, line)
		}
	}
	return out
}

// TestRefusedHandoffsAreLoggedWithALimit: review W11 L3. A stalled av-proxy
// refuses every new stream, and the guest chooses how many; the Error line
// is written for the first and then once per HandoffFailureLogEvery.
func TestRefusedHandoffsAreLoggedWithALimit(t *testing.T) {
	const refusals = netstack.HandoffFailureLogEvery + 1
	// More refusals are ready than dials are made: under load the guest sends a SYN again,
	// and each one is a further stream. Below twice the step the count of lines stays two.
	errs := make([]error, 2*netstack.HandoffFailureLogEvery-1)
	for i := range errs {
		errs[i] = handoff.ErrSendFailed
	}
	logs := &lockedBuffer{}
	n, err := netstack.New(netstack.Config{GuestMAC: netstacktest.GuestMAC, Logger: slog.New(slog.NewTextHandler(logs, nil))})
	if err != nil {
		t.Fatal(err)
	}
	gw, err := netstack.Install(n, netstack.GatewayConfig{
		DNS: dnsgate.New(time.Now), Proxy: &fakeProxy{errs: errs}, Records: (&sink{}).add,
	})
	if err != nil {
		t.Fatal(err)
	}
	host, guest := netstacktest.SocketPair(t)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- n.Serve(ctx, host) }()
	t.Cleanup(func() {
		cancel()
		<-done
		gw.Close()
		gw.Wait()
	})
	g := netstacktest.NewGuest(t, guest)
	for i := 0; i < refusals; i++ {
		refused(t, g, "203.0.113.10:443")
	}
	const msg = "cannot hand a stream to av-proxy"
	waitFor(t, "the line of the 100th refusal", func() bool {
		for _, l := range logs.lines(msg) {
			if strings.Contains(l, fmt.Sprintf("refused=%d", netstack.HandoffFailureLogEvery)) {
				return true
			}
		}
		return false
	})
	if got := logs.lines(msg); len(got) != 2 || !strings.Contains(got[0], "refused=1 ") && !strings.HasSuffix(got[0], "refused=1") {
		t.Fatalf("%d lines for %d refusals, want 2: %q", len(got), refusals, got)
	}
}
