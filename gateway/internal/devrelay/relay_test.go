//go:build aviary_devrelay

package devrelay

import (
	"context"
	"errors"
	"io"
	"net"
	"net/netip"
	"os"
	"slices"
	"sync"
	"testing"
	"time"

	"github.com/miekg/dns"
	"gitlab.com/koushamad/aviary/gateway/internal/netcheck"
	"gitlab.com/koushamad/aviary/gateway/internal/netstack"
	"gitlab.com/koushamad/aviary/gateway/internal/netstack/netstacktest"
)

// macOwn stands for one of the Mac's own addresses. It is a public-looking
// address, so only the own-address check can refuse it.
var macOwn = netip.MustParseAddr("198.51.100.7")

// publicTarget is a public-looking destination. The test dialer sends what
// the relay connects to there to a local echo server instead.
const publicTarget = "203.0.113.10"

// fixture is a relay in a netstack with a guest stack, a fake resolver and a
// dialer that records every outbound connect.
type fixture struct {
	relay *Relay
	n     *netstack.Netstack
	conn  net.Conn
	echo  net.Listener

	mu     sync.Mutex
	dialed []string
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	echo, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = echo.Close() })
	go func() {
		for {
			c, err := echo.Accept()
			if err != nil {
				return
			}
			go func() {
				_, _ = io.Copy(c, c)
				_ = c.Close()
			}()
		}
	}()
	f := &fixture{echo: echo}
	f.relay = &Relay{
		Guard: &netcheck.Guard{LocalAddrs: func() ([]netip.Addr, error) {
			return []netip.Addr{macOwn}, nil
		}},
		// The test allowance: the guard has already passed the destination,
		// and this dialer reaches the local echo server in its place.
		Dial: func(ctx context.Context, network, address string) (net.Conn, error) {
			f.mu.Lock()
			f.dialed = append(f.dialed, address)
			f.mu.Unlock()
			var d net.Dialer
			return d.DialContext(ctx, network, echo.Addr().String())
		},
		Resolve: func(_ context.Context, name string) ([]netip.Addr, error) {
			switch name {
			case "ports.ubuntu.com":
				return []netip.Addr{
					netip.MustParseAddr("185.125.190.36"),
					netip.MustParseAddr("127.0.0.1"),
					netip.MustParseAddr("10.1.1.1"),
					macOwn,
					netip.MustParseAddr("2620:2d:4000:1::16"),
				}, nil
			case "nodejs.org":
				return []netip.Addr{netip.MustParseAddr("104.20.22.46")}, nil
			case "broken.example":
				return nil, errors.New("resolver failed")
			default:
				return nil, &net.DNSError{Err: "no such host", Name: name, IsNotFound: true}
			}
		},
	}
	// Runs after the netstack has stopped: every relayed connection and DNS
	// flow must have ended with it.
	t.Cleanup(func() {
		done := make(chan struct{})
		go func() {
			f.relay.Wait()
			close(done)
		}()
		select {
		case <-done:
		case <-time.After(5 * time.Second):
			t.Error("relayed connections were still open 5 s after the netstack stopped")
		}
	})
	n, conn := netstacktest.Start(t, func(n *netstack.Netstack) {
		if err := f.relay.Install(n); err != nil {
			t.Fatal(err)
		}
	})
	f.n = n
	f.conn = conn
	return f
}

// withGuest returns the fixture and a guest stack on its link.
func withGuest(t *testing.T) (*fixture, *netstacktest.Guest) {
	t.Helper()
	f := newFixture(t)
	return f, netstacktest.NewGuest(t, f.conn)
}

func (f *fixture) dials() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return slices.Clone(f.dialed)
}

func TestTCPToAPublicAddressIsRelayed(t *testing.T) {
	f, guest := withGuest(t)
	for _, port := range []string{"443", "80"} {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		c, err := guest.DialTCP(ctx, publicTarget+":"+port)
		cancel()
		if err != nil {
			t.Fatalf("port %s: %v", port, err)
		}
		msg := []byte("GET / HTTP/1.1\r\n\r\n")
		if _, err := c.Write(msg); err != nil {
			t.Fatal(err)
		}
		got := make([]byte, len(msg))
		_ = c.SetReadDeadline(time.Now().Add(5 * time.Second))
		if _, err := io.ReadFull(c, got); err != nil {
			t.Fatalf("port %s: no echo: %v", port, err)
		}
		if string(got) != string(msg) {
			t.Fatalf("port %s: echo %q, want %q", port, got, msg)
		}
		_ = c.Close()
	}
	want := []string{publicTarget + ":443", publicTarget + ":80"}
	if got := f.dials(); !slices.Equal(got, want) {
		t.Fatalf("dialed %v, want %v", got, want)
	}
}

func TestTCPToBlockedDestinationsIsRefused(t *testing.T) {
	f, guest := withGuest(t)
	for _, dst := range []string{
		"169.254.169.254:80",       // link-local
		"10.0.0.1:443",             // private
		"172.16.0.1:80",            // private
		"192.168.1.1:443",          // private
		netstack.GatewayIP + ":80", // the netstack's own address, private
		"100.64.0.1:443",           // shared address space
		macOwn.String() + ":443",   // the Mac's own address
		publicTarget + ":22",       // a public address on another port
		publicTarget + ":8080",     // a public address on another port
	} {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		c, err := guest.DialTCP(ctx, dst)
		timedOut := ctx.Err() != nil
		cancel()
		if err == nil {
			_ = c.Close()
			t.Errorf("%s: a connection was made", dst)
			continue
		}
		if timedOut {
			t.Errorf("%s: no reset came; want the relay to refuse at once", dst)
		}
	}
	if got := f.dials(); len(got) != 0 {
		t.Fatalf("the relay connected out for refused destinations: %v", got)
	}
}

// TestTCPToLoopbackIsNeverRelayed sends SYN segments for 127.0.0.1 straight
// onto the link, as a root guest could with a raw socket; a guest's own stack
// does not route them. The netstack's stack drops them as martians or the
// relay refuses them; either way nothing is dialed and no SYN-ACK comes.
func TestTCPToLoopbackIsNeverRelayed(t *testing.T) {
	f := newFixture(t)
	guestMAC, err := net.ParseMAC(netstacktest.GuestMAC)
	if err != nil {
		t.Fatal(err)
	}
	gatewayMAC, err := net.ParseMAC(netstack.GatewayMAC)
	if err != nil {
		t.Fatal(err)
	}
	src := netip.MustParseAddrPort(netstack.GuestIP + ":40000")
	arp := netstacktest.ARPRequestFrame(guestMAC, src.Addr(), netip.MustParseAddr(netstack.GatewayIP))
	if _, err := f.conn.Write(arp); err != nil {
		t.Fatal(err)
	}
	for _, dst := range []string{"127.0.0.1:80", "127.0.0.1:443", "127.1.2.3:443"} {
		frame := netstacktest.TCPSynFrame(guestMAC, gatewayMAC, src, netip.MustParseAddrPort(dst))
		if _, err := f.conn.Write(frame); err != nil {
			t.Fatal(err)
		}
	}
	// A control SYN to a public address shows that the frames are well
	// formed: it gets a SYN-ACK.
	public := netip.MustParseAddrPort(publicTarget + ":443")
	if _, err := f.conn.Write(netstacktest.TCPSynFrame(guestMAC, gatewayMAC, src, public)); err != nil {
		t.Fatal(err)
	}
	var synAcks []netip.AddrPort
	deadline := time.Now().Add(2 * time.Second)
	buf := make([]byte, 65536)
	for time.Now().Before(deadline) {
		_ = f.conn.SetReadDeadline(deadline)
		count, err := f.conn.Read(buf)
		if err != nil {
			break
		}
		// The SYN-ACK comes again while no ACK answers it; each source counts once.
		if from, ok := netstacktest.SynAckFrom(buf[:count]); ok && !slices.Contains(synAcks, from) {
			synAcks = append(synAcks, from)
		}
	}
	if !slices.Equal(synAcks, []netip.AddrPort{public}) {
		t.Fatalf("SYN-ACKs from %v, want only from %s", synAcks, public)
	}
	if got, want := f.dials(), []string{public.String()}; !slices.Equal(got, want) {
		t.Fatalf("dialed %v, want %v", got, want)
	}
}

func TestOtherUDPIsDropped(t *testing.T) {
	f, guest := withGuest(t)
	before := f.n.Drops().UDP.Load()
	if _, err := guest.ExchangeUDP(publicTarget+":123", []byte("ntp"), 500*time.Millisecond); !errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("NTP: got %v, want no answer", err)
	}
	if f.n.Drops().UDP.Load() == before {
		t.Fatal("the dropped datagram was not counted")
	}
}

func query(t *testing.T, guest *netstacktest.Guest, server, name string, qtype uint16) *dns.Msg {
	t.Helper()
	q := new(dns.Msg)
	q.SetQuestion(dns.Fqdn(name), qtype)
	raw, err := q.Pack()
	if err != nil {
		t.Fatal(err)
	}
	answer, err := guest.ExchangeUDP(server+":53", raw, 5*time.Second)
	if err != nil {
		t.Fatalf("%s %s at %s: %v", name, dns.TypeToString[qtype], server, err)
	}
	reply := new(dns.Msg)
	if err := reply.Unpack(answer); err != nil {
		t.Fatal(err)
	}
	if reply.Id != q.Id {
		t.Fatalf("reply id %d, want %d", reply.Id, q.Id)
	}
	return reply
}

func addresses(m *dns.Msg) []string {
	var out []string
	for _, rr := range m.Answer {
		if a, ok := rr.(*dns.A); ok {
			out = append(out, a.A.String())
			if a.Hdr.Ttl != answerTTL {
				out = append(out, "bad TTL")
			}
		}
	}
	return out
}

func TestDNSIsAnsweredWithoutBlockedAddresses(t *testing.T) {
	_, guest := withGuest(t)
	reply := query(t, guest, netstack.GatewayIP, "ports.ubuntu.com", dns.TypeA)
	if reply.Rcode != dns.RcodeSuccess {
		t.Fatalf("rcode %s", dns.RcodeToString[reply.Rcode])
	}
	if got, want := addresses(reply), []string{"185.125.190.36"}; !slices.Equal(got, want) {
		t.Fatalf("answer %v, want %v (loopback, private, own and IPv6 left out)", got, want)
	}
}

func TestDNSOnAnyAddressIsAnsweredByTheNetstack(t *testing.T) {
	_, guest := withGuest(t)
	reply := query(t, guest, "8.8.8.8", "nodejs.org", dns.TypeA)
	if got, want := addresses(reply), []string{"104.20.22.46"}; !slices.Equal(got, want) {
		t.Fatalf("answer %v, want %v", got, want)
	}
}

func TestDNSOtherAnswers(t *testing.T) {
	_, guest := withGuest(t)
	if r := query(t, guest, netstack.GatewayIP, "missing.example", dns.TypeA); r.Rcode != dns.RcodeNameError {
		t.Errorf("missing name: rcode %s, want NXDOMAIN", dns.RcodeToString[r.Rcode])
	}
	if r := query(t, guest, netstack.GatewayIP, "broken.example", dns.TypeA); r.Rcode != dns.RcodeServerFailure {
		t.Errorf("failed lookup: rcode %s, want SERVFAIL", dns.RcodeToString[r.Rcode])
	}
	for _, qtype := range []uint16{dns.TypeAAAA, dns.TypeHTTPS, dns.TypeSVCB, dns.TypeMX, dns.TypeTXT} {
		r := query(t, guest, netstack.GatewayIP, "ports.ubuntu.com", qtype)
		if r.Rcode != dns.RcodeSuccess || len(r.Answer) != 0 {
			t.Errorf("%s: rcode %s with %d answers, want an empty answer",
				dns.TypeToString[qtype], dns.RcodeToString[r.Rcode], len(r.Answer))
		}
	}
}

func TestAnswerRefusesWhatIsNotAQuery(t *testing.T) {
	r := &Relay{Guard: &netcheck.Guard{LocalAddrs: func() ([]netip.Addr, error) { return nil, nil }}}
	if got := r.answer([]byte{1, 2, 3}); got != nil {
		t.Error("a malformed message got a reply")
	}
	resp := new(dns.Msg)
	resp.SetQuestion("nodejs.org.", dns.TypeA)
	resp.Response = true
	raw, _ := resp.Pack()
	if got := r.answer(raw); got != nil {
		t.Error("a response got a reply")
	}
	two := new(dns.Msg)
	two.SetQuestion("nodejs.org.", dns.TypeA)
	two.Question = append(two.Question, two.Question[0])
	raw, _ = two.Pack()
	reply := new(dns.Msg)
	if err := reply.Unpack(r.answer(raw)); err != nil || reply.Rcode != dns.RcodeFormatError {
		t.Errorf("two questions: %v, rcode %d, want FORMERR", err, reply.Rcode)
	}
	notify := new(dns.Msg)
	notify.SetNotify("nodejs.org.")
	raw, _ = notify.Pack()
	if err := reply.Unpack(r.answer(raw)); err != nil || reply.Rcode != dns.RcodeNotImplemented {
		t.Errorf("notify: %v, rcode %d, want NOTIMP", err, reply.Rcode)
	}
}

func TestAllowed(t *testing.T) {
	r := &Relay{Guard: &netcheck.Guard{LocalAddrs: func() ([]netip.Addr, error) { return []netip.Addr{macOwn}, nil }}}
	for dst, want := range map[string]bool{
		"185.125.190.36:443": true,
		"185.125.190.36:80":  true,
		"185.125.190.36:22":  false,
		"127.0.0.1:443":      false,
		"169.254.0.1:80":     false,
		"10.0.0.1:443":       false,
		"198.51.100.7:443":   false,
	} {
		err := r.Allowed(netip.MustParseAddrPort(dst))
		if (err == nil) != want {
			t.Errorf("%s: allowed %v, want %v (%v)", dst, err == nil, want, err)
		}
	}
	failing := &Relay{Guard: &netcheck.Guard{LocalAddrs: func() ([]netip.Addr, error) { return nil, errors.New("no interfaces") }}}
	if err := failing.Allowed(netip.MustParseAddrPort("185.125.190.36:443")); err == nil {
		t.Error("an address the guard cannot check was allowed")
	}
}
