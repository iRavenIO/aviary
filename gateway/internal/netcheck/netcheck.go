// Package netcheck holds the dial guard of the gateway: av-netstack's
// development relay and av-injector, which checks the real address just
// before it connects (spec 10.4, amendment A7).
//
// The guard checks the real address of every outbound connection just before
// it is made. It refuses the always-blocked list of amendment A7, the private
// ranges of spec 10.4 unless the project opens them with allowPrivate, and the
// Mac's own addresses, read again at each connect.
//
// This is a copy of imagebuilder/internal/netcheck. The gateway and the image
// builder are separate Go modules, and a package both could import would be a
// new module, so each keeps its own copy. Everything below the package clause,
// comments included, must stay identical in both; TestSameAsImageBuilder fails
// when the copies drift.
package netcheck

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"syscall"
	"time"
)

// ErrBlocked is wrapped by every refusal of the guard.
var ErrBlocked = errors.New("address is blocked")

// ErrNotPrivate is wrapped when an allowPrivate entry is not inside one of the
// private ranges that allowPrivate may open.
var ErrNotPrivate = errors.New("allowPrivate entry is not inside a private range")

// DialTimeout and DialKeepAlive are starting values (plan ruling G17).
const (
	DialTimeout   = 30 * time.Second
	DialKeepAlive = 30 * time.Second
)

// alwaysBlocked is the exact list of amendment A7. allowPrivate never opens
// an address in it.
var alwaysBlocked = mustPrefixes(
	"0.0.0.0/8",
	"127.0.0.0/8",
	"169.254.0.0/16",
	"224.0.0.0/4",
	"240.0.0.0/4",
	"255.255.255.255/32",
	"::/128",
	"::1/128",
	"fe80::/10",
	"ff00::/8",
)

// openablePrivate are the private ranges of spec 10.4 that a project may open
// with allowPrivate. With no allowPrivate entry they are blocked; the image
// builder and the development relay have no project, so they pass none.
var openablePrivate = mustPrefixes(
	"10.0.0.0/8",
	"172.16.0.0/12",
	"192.168.0.0/16",
	"fc00::/7",
)

// Spec is silent: whether allowPrivate may open the shared address space of
// RFC 6598 (CGNAT). The stricter reading is taken: it is always blocked.
var sharedAddressSpace = netip.MustParsePrefix("100.64.0.0/10")

var (
	nat64WellKnown = netip.MustParsePrefix("64:ff9b::/96")
	nat64LocalUse  = netip.MustParsePrefix("64:ff9b:1::/48")
	sixToFour      = netip.MustParsePrefix("2002::/16")
)

func mustPrefixes(s ...string) []netip.Prefix {
	out := make([]netip.Prefix, 0, len(s))
	for _, v := range s {
		out = append(out, netip.MustParsePrefix(v))
	}
	return out
}

// Guard refuses connections to blocked addresses. The zero value blocks every
// private range and reads the Mac's addresses from its network interfaces.
type Guard struct {
	// LocalAddrs returns the Mac's own addresses. It is called at every check.
	// Nil means the addresses of every network interface.
	LocalAddrs func() ([]netip.Addr, error)

	// AllowPrivate lists the private ranges the project opens
	// (run.network.allowPrivate). Each entry must lie inside 10.0.0.0/8,
	// 172.16.0.0/12, 192.168.0.0/16 or fc00::/7. An entry outside them makes
	// every check fail, so a bad setting never opens anything. An entry opens
	// only the plain form of an address: an IPv4 address carried inside an
	// IPv6 address (mapped, compatible, NAT64, 6to4) stays blocked.
	AllowPrivate []netip.Prefix

	// LookupNetIP resolves a host name for DialContext. Nil means
	// net.DefaultResolver.LookupNetIP.
	LookupNetIP func(ctx context.Context, network, host string) ([]netip.Addr, error)

	// dial connects to one checked address. Nil means the guarded dialer of
	// Dialer. Tests replace it.
	dial func(ctx context.Context, network, address string) (net.Conn, error)
}

// InterfaceAddrs returns the addresses of every network interface of the Mac.
func InterfaceAddrs() ([]netip.Addr, error) {
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		return nil, err
	}
	out := make([]netip.Addr, 0, len(addrs))
	for _, a := range addrs {
		var ip net.IP
		switch v := a.(type) {
		case *net.IPNet:
			ip = v.IP
		case *net.IPAddr:
			ip = v.IP
		default:
			continue
		}
		if p, ok := netip.AddrFromSlice(ip); ok {
			out = append(out, p.Unmap().WithZone(""))
		}
	}
	return out, nil
}

// ValidateAllowPrivate returns an error wrapping ErrNotPrivate when an entry
// is not inside one of the private ranges allowPrivate may open.
func ValidateAllowPrivate(entries []netip.Prefix) error {
	for _, p := range entries {
		if !insideOpenable(p) {
			return fmt.Errorf("%w: %s", ErrNotPrivate, p)
		}
	}
	return nil
}

// ParseAllowPrivate parses allowPrivate entries. An entry is a prefix in CIDR
// form or a single address. Every entry is checked by ValidateAllowPrivate.
func ParseAllowPrivate(entries []string) ([]netip.Prefix, error) {
	out := make([]netip.Prefix, 0, len(entries))
	for _, s := range entries {
		p, err := netip.ParsePrefix(s)
		if err != nil {
			a, aerr := netip.ParseAddr(s)
			if aerr != nil || a.Zone() != "" {
				return nil, fmt.Errorf("%w: cannot parse %q", ErrNotPrivate, s)
			}
			p = netip.PrefixFrom(a, a.BitLen())
		}
		out = append(out, p.Masked())
	}
	if err := ValidateAllowPrivate(out); err != nil {
		return nil, err
	}
	return out, nil
}

func insideOpenable(p netip.Prefix) bool {
	if !p.IsValid() || p.Addr().Is4In6() {
		return false
	}
	for _, r := range openablePrivate {
		if p.Bits() >= r.Bits() && r.Contains(p.Addr()) {
			return true
		}
	}
	return false
}

// Check returns an error wrapping ErrBlocked when a connection to addr must
// not be made. It fails closed: if the Mac's own addresses cannot be read, or
// an allowPrivate entry is invalid, every address is refused.
func (g *Guard) Check(addr netip.Addr) error {
	if !addr.IsValid() {
		return fmt.Errorf("%w: invalid address", ErrBlocked)
	}
	if err := ValidateAllowPrivate(g.AllowPrivate); err != nil {
		return fmt.Errorf("%w: %v", ErrBlocked, err)
	}
	orig := addr
	addr = addr.WithZone("")
	cands := candidates(addr)
	for i, a := range cands {
		// Only the address itself may be opened by allowPrivate.
		var allow []netip.Prefix
		if i == 0 {
			allow = g.AllowPrivate
		}
		if reason := blockedReason(a, allow); reason != "" {
			return fmt.Errorf("%w: %s is %s", ErrBlocked, orig, reason)
		}
	}
	local := g.LocalAddrs
	if local == nil {
		local = InterfaceAddrs
	}
	own, err := local()
	if err != nil {
		return fmt.Errorf("%w: cannot read the Mac's own addresses: %v", ErrBlocked, err)
	}
	for _, a := range cands {
		for _, o := range own {
			if o.Unmap().WithZone("") == a {
				return fmt.Errorf("%w: %s is one of the Mac's own addresses", ErrBlocked, orig)
			}
		}
	}
	return nil
}

// candidates returns the address itself and every IPv4 address it carries:
// IPv4-mapped and IPv4-compatible forms, NAT64 and 6to4.
func candidates(addr netip.Addr) []netip.Addr {
	out := []netip.Addr{addr}
	if addr.Is4() {
		return out
	}
	if addr.Is4In6() {
		return append(out, addr.Unmap())
	}
	b := addr.As16()
	compatible := true
	for _, v := range b[:12] {
		if v != 0 {
			compatible = false
			break
		}
	}
	if compatible {
		out = append(out, netip.AddrFrom4([4]byte{b[12], b[13], b[14], b[15]}))
	}
	if nat64WellKnown.Contains(addr) {
		out = append(out, netip.AddrFrom4([4]byte{b[12], b[13], b[14], b[15]}))
	}
	if sixToFour.Contains(addr) {
		out = append(out, netip.AddrFrom4([4]byte{b[2], b[3], b[4], b[5]}))
	}
	return out
}

func blockedReason(a netip.Addr, allow []netip.Prefix) string {
	for _, p := range alwaysBlocked {
		if p.Contains(a) {
			return "in the always-blocked range " + p.String()
		}
	}
	if sharedAddressSpace.Contains(a) {
		return "in the shared address range " + sharedAddressSpace.String()
	}
	// Spec is silent: the local-use NAT64 prefix of RFC 8215 can embed IPv4
	// at several offsets, so the whole prefix is refused instead of decoded.
	if nat64LocalUse.Contains(a) {
		return "in the local-use NAT64 range " + nat64LocalUse.String()
	}
	for _, p := range openablePrivate {
		if !p.Contains(a) {
			continue
		}
		for _, o := range allow {
			if o.Contains(a) {
				return ""
			}
		}
		return "in the private range " + p.String()
	}
	return ""
}

// Control is a net.Dialer Control function. The dialer calls it with the
// resolved address just before each connect, so a name that resolves to a
// blocked address is refused too.
func (g *Guard) Control(network, address string, _ syscall.RawConn) error {
	switch network {
	case "tcp4", "tcp6":
	default:
		return fmt.Errorf("%w: network %q is not allowed", ErrBlocked, network)
	}
	ap, err := netip.ParseAddrPort(address)
	if err != nil {
		return fmt.Errorf("%w: cannot parse %q: %v", ErrBlocked, address, err)
	}
	return g.Check(ap.Addr())
}

// Dialer returns a dialer that checks every address with the guard. It tries
// the next address of a name when one is refused; DialContext does not.
func (g *Guard) Dialer() *net.Dialer {
	return &net.Dialer{
		Timeout:   DialTimeout,
		KeepAlive: DialKeepAlive,
		Control:   g.Control,
	}
}

// DialContext dials through the guard. It has the signature of
// http.Transport.DialContext.
//
// A host name is resolved once. Every address of the answer is checked, and
// one blocked address refuses the whole connection, so a resolver that mixes
// public and private answers gets nothing. Only the checked addresses are
// dialled, as literals, so a name cannot be rebound between the check and the
// connect. The dialer's Control checks each address again just before the
// connect, with the Mac's own addresses read again.
func (g *Guard) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	var ipNetwork string
	switch network {
	case "tcp":
		ipNetwork = "ip"
	case "tcp4":
		ipNetwork = "ip4"
	case "tcp6":
		ipNetwork = "ip6"
	default:
		return nil, fmt.Errorf("%w: network %q is not allowed", ErrBlocked, network)
	}
	host, port, err := net.SplitHostPort(address)
	if err != nil {
		return nil, fmt.Errorf("%w: cannot parse %q: %v", ErrBlocked, address, err)
	}
	var addrs []netip.Addr
	if a, perr := netip.ParseAddr(host); perr == nil {
		addrs = []netip.Addr{a}
	} else {
		lookup := g.LookupNetIP
		if lookup == nil {
			lookup = net.DefaultResolver.LookupNetIP
		}
		answer, lerr := lookup(ctx, ipNetwork, host)
		if lerr != nil {
			return nil, fmt.Errorf("netcheck: cannot resolve %q: %w", host, lerr)
		}
		for _, a := range answer {
			// The resolver reports an A answer as an IPv4-mapped address.
			// The mapped form reaches the same IPv4 host, so it is checked
			// and dialled as that host.
			addrs = append(addrs, a.Unmap())
		}
	}
	if len(addrs) == 0 {
		return nil, fmt.Errorf("netcheck: %q has no address", host)
	}
	for _, a := range addrs {
		if err := g.Check(a); err != nil {
			return nil, err
		}
	}
	dial := g.dial
	if dial == nil {
		dial = g.Dialer().DialContext
	}
	var lastErr error
	for _, a := range addrs {
		conn, err := dial(ctx, network, net.JoinHostPort(a.String(), port))
		if err == nil {
			return conn, nil
		}
		lastErr = err
		if ctx.Err() != nil {
			break
		}
	}
	return nil, lastErr
}
