package inject

import (
	"context"
	"fmt"
	"net/netip"
	"slices"
	"strconv"
	"strings"

	"github.com/iRavenIO/aviary/gateway/internal/netcheck"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// inside holds the services in the cluster that the administrator opened for runs. An exception is a name and a port. It
// takes the place of the address checks for the cluster's own ranges only: the rules of the run have allowed the request
// already, and the closed addresses, the machine's own and the fixed blocks of netcheck stay refused.
type inside struct {
	open   []wire.Exception
	closed []netip.Prefix
	guard  *netcheck.Guard // opens every private range, for a name in open alone
}

// privateRanges are all that allowPrivate may open.
var privateRanges = []netip.Prefix{
	netip.MustParsePrefix("10.0.0.0/8"), netip.MustParsePrefix("172.16.0.0/12"),
	netip.MustParsePrefix("192.168.0.0/16"), netip.MustParsePrefix("fc00::/7"),
}

// newInside takes a message that Validate has passed.
func (s *Server) newInside(m wire.InjectorConfig) *inside {
	if len(m.Exceptions) == 0 {
		return nil
	}
	in := &inside{open: slices.Clone(m.Exceptions), guard: &netcheck.Guard{
		AllowPrivate: privateRanges, LookupNetIP: s.cfg.LookupNetIP, LocalAddrs: s.cfg.LocalAddrs,
	}}
	for _, c := range m.Closed {
		in.closed = append(in.closed, netip.MustParsePrefix(c))
	}
	return in
}

func (in *inside) names(host, port string) bool {
	return in != nil && slices.ContainsFunc(in.open, func(e wire.Exception) bool {
		return strings.EqualFold(e.Host, strings.TrimSuffix(host, ".")) && strconv.Itoa(e.Port) == port
	})
}

// wayTo resolves host once and gives the addresses that may be dialled, with the guard for the dial. A name with an
// exception may lead into the cluster when all of its answers do; every other answer goes the usual way.
func (s *Server) wayTo(ctx context.Context, host, port string) ([]netip.Addr, *netcheck.Guard, error) {
	if !s.inside.names(host, port) {
		addrs, err := s.upstreamAddrs(ctx, host)
		return addrs, s.guard, err
	}
	addrs, err := s.resolve(ctx, host)
	if err != nil {
		return nil, nil, err
	}
	own := func(a netip.Addr) bool {
		return a.IsPrivate() || !s.fw.Empty() && s.fw.CheckVia(a, nil).Blocked
	}
	if len(addrs) == 0 || slices.ContainsFunc(addrs, func(a netip.Addr) bool { return !own(a) }) {
		addrs, err = s.checkAddrs(ctx, host, addrs)
		return addrs, s.guard, err
	}
	for _, a := range addrs {
		if a.Is4In6() || slices.ContainsFunc(s.inside.closed, func(p netip.Prefix) bool { return p.Contains(a.WithZone("")) }) {
			return nil, nil, fmt.Errorf("%w: %s stays closed for every exception", netcheck.ErrBlocked, a)
		}
		if err := s.inside.guard.Check(a); err != nil {
			return nil, nil, err
		}
	}
	return addrs, s.inside.guard, nil
}
