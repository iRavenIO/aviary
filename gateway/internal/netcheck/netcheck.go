// Package netcheck holds the dial guard of av-netstack's development relay.
//
// The guard checks the real address of every outbound connection just before
// it is made. It refuses the always-blocked list of amendment A7, the private
// ranges of spec 10.4 and the Mac's own addresses, read again at each connect.
//
// This is a copy of imagebuilder/internal/netcheck. The gateway and the image
// builder are separate Go modules, and a package both could import would be a
// new module, so each keeps its own copy. Everything below the package clause,
// comments included, must stay identical in both; TestSameAsImageBuilder fails
// when the copies drift. Like the image builder, the M1 relay has no project,
// so the private ranges are always blocked.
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

// alwaysBlocked is the exact list of amendment A7.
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

// privateRanges are the ranges spec 10.4 blocks unless a project lists them.
// The image builder has no project, so they are always blocked here.
var privateRanges = mustPrefixes(
	"10.0.0.0/8",
	"172.16.0.0/12",
	"192.168.0.0/16",
	"100.64.0.0/10",
	"fc00::/7",
)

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

// Guard refuses connections to blocked addresses.
type Guard struct {
	// LocalAddrs returns the Mac's own addresses. It is called at every check.
	// Nil means the addresses of every network interface.
	LocalAddrs func() ([]netip.Addr, error)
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

// Check returns an error wrapping ErrBlocked when a connection to addr must
// not be made. It fails closed: if the Mac's own addresses cannot be read,
// every address is refused.
func (g *Guard) Check(addr netip.Addr) error {
	if !addr.IsValid() {
		return fmt.Errorf("%w: invalid address", ErrBlocked)
	}
	orig := addr
	addr = addr.WithZone("")
	for _, a := range candidates(addr) {
		if reason := blockedReason(a); reason != "" {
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
	for _, a := range candidates(addr) {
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

func blockedReason(a netip.Addr) string {
	for _, p := range alwaysBlocked {
		if p.Contains(a) {
			return "in the always-blocked range " + p.String()
		}
	}
	for _, p := range privateRanges {
		if p.Contains(a) {
			return "in the private range " + p.String()
		}
	}
	// Spec is silent: the local-use NAT64 prefix of RFC 8215 can embed IPv4
	// at several offsets, so the whole prefix is refused instead of decoded.
	if nat64LocalUse.Contains(a) {
		return "in the local-use NAT64 range " + nat64LocalUse.String()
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

// Dialer returns a dialer that checks every address with the guard.
func (g *Guard) Dialer() *net.Dialer {
	return &net.Dialer{
		Timeout:   30 * time.Second,
		KeepAlive: 30 * time.Second,
		Control:   g.Control,
	}
}

// DialContext dials through the guard. It has the signature of
// http.Transport.DialContext.
func (g *Guard) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	return g.Dialer().DialContext(ctx, network, address)
}
