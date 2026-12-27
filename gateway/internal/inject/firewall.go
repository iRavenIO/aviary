package inject

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"slices"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/firewall"
	"github.com/iRavenIO/aviary/gateway/internal/netcheck"
)

// firewallError is a refusal by the run's firewall: every
// address of the host is blocked. addr is the address that named the
// reason.
type firewallError struct {
	addr    netip.Addr
	verdict firewall.Verdict
}

func (e *firewallError) Error() string {
	return "inject: blocked by the firewall: " + e.verdict.Text()
}

// dialUpstream connects to host and port: it takes the addresses
// upstreamAddrs allows and dials them one after the other, each as a
// literal, until one connects. After a failed IPv6 address the IPv4 ones
// come next. The bypass path uses it: the guest's own TLS runs
// end to end, so only the connect can fall back there.
func (s *Server) dialUpstream(ctx context.Context, host, port string) (net.Conn, error) {
	allowed, guard, err := s.wayTo(ctx, host, port)
	if err != nil {
		return nil, err
	}
	var lastErr error
	rest := slices.Clone(allowed)
	for len(rest) > 0 {
		a := rest[0]
		rest = rest[1:]
		conn, err := s.dialAttempt(ctx, guard, a, port, len(rest) > 0)
		if err == nil {
			return conn, nil
		}
		lastErr = err
		if errors.Is(err, netcheck.ErrBlocked) || ctx.Err() != nil {
			break
		}
		s.log.Info("upstream address failed", "host", host, "address", a.String(), "reason", err.Error())
		rest = ipv4After(a, rest)
	}
	return nil, lastErr
}

// dialAttempt dials one address as a literal. While more addresses wait
// (more), the connect gets at most dialAttempt of what is left of ctx, so a lost SYN leaves time for the next address; the last
// address gets all of it. The end of ctx itself stays final.
func (s *Server) dialAttempt(ctx context.Context, guard *netcheck.Guard, a netip.Addr, port string, more bool) (net.Conn, error) {
	actx := ctx
	if more {
		var cancel context.CancelFunc
		actx, cancel = context.WithTimeout(ctx, s.dialAttemptTimeout)
		defer cancel()
	}
	return s.cfg.Dial(actx, guard, "tcp", net.JoinHostPort(a.String(), port))
}

// upstreamAddrs returns the addresses of host that may be dialled, in the
// resolver's order. Without firewall ranges it resolves the name once
// and checks every answer with netcheck.Guard; one blocked answer refuses
// the whole connection, as Guard.DialContext does. With them it decides on
// the real addresses:
//
//  1. resolve the name once (a literal is its own answer);
//  2. check every answer with netcheck.Guard, and refuse the whole
//     connection when one is blocked, as Guard.DialContext does; an answer
//     inside a NAT64 prefix of the network is checked as the IPv4 address
//     it carries too;
//  3. drop every answer the firewall blocks; when none is left, refuse with
//     the firewall's reason, an address rule before a country rule;
//  4. return only the answers that are left; the caller dials each as a
//     literal, so the dial never resolves again and never reaches a blocked
//     address, also not on a retry.
//
// NAT64: on an IPv6-only network a DNS64 resolver gives a
// synthesised IPv6 answer that carries the IPv4 address after the
// network's own prefix (RFC 6052), and the NAT64 gateway connects to that
// IPv4 address. So, when an answer is plain IPv6:
//   - the network's prefixes are learned from ipv4only.arpa (RFC 7050) with
//     the same resolver, and an answer inside one is checked as its IPv4;
//   - when the prefixes cannot be learned (the lookup failed), plain IPv6
//     answers are dropped: fail closed;
//   - when any answer of the name was blocked, every other plain IPv6
//     answer is also checked as the IPv4 address it would carry at each
//     length of RFC 6052, for a prefix the lookup did not show.
func (s *Server) upstreamAddrs(ctx context.Context, host string) ([]netip.Addr, error) {
	addrs, err := s.resolve(ctx, host)
	if err != nil {
		return nil, err
	}
	return s.checkAddrs(ctx, host, addrs)
}

func (s *Server) checkAddrs(ctx context.Context, host string, addrs []netip.Addr) ([]netip.Addr, error) {
	if s.fw.Empty() {
		for _, a := range addrs {
			if err := s.guard.Check(a); err != nil {
				return nil, err
			}
		}
		return addrs, nil
	}
	var nat64 []netip.Prefix
	nat64Known := true
	var err error
	if slices.ContainsFunc(addrs, plainIPv6) {
		if nat64, err = s.nat64Prefixes(ctx); err != nil {
			nat64Known = false
			s.log.Info("NAT64 prefix not learned; IPv6 answers are refused", "reason", err.Error())
		}
	}
	for _, a := range addrs {
		if err := s.guard.Check(a); err != nil {
			return nil, err
		}
		for _, v4 := range firewall.Reached(a, nat64) {
			if err := s.guard.Check(v4); err != nil {
				return nil, err
			}
		}
	}
	verdicts := make([]firewall.Verdict, len(addrs))
	anyBlocked := false
	for i, a := range addrs {
		verdicts[i] = s.fw.CheckVia(a, nat64)
		anyBlocked = anyBlocked || verdicts[i].Blocked
	}
	var allowed []netip.Addr
	var refusal *firewallError
	unlearned := false
	for i, a := range addrs {
		v := verdicts[i]
		if !v.Blocked && anyBlocked {
			v = s.fw.CheckEmbedded(a)
		}
		if !v.Blocked {
			if !nat64Known && plainIPv6(a) {
				unlearned = true
				continue
			}
			allowed = append(allowed, a)
			continue
		}
		if refusal == nil || (v.Reason == firewall.ReasonAddress && refusal.verdict.Reason != firewall.ReasonAddress) {
			refusal = &firewallError{addr: a.Unmap(), verdict: v}
		}
	}
	if len(allowed) == 0 {
		if refusal != nil {
			return nil, refusal
		}
		if unlearned {
			return nil, fmt.Errorf("%w: the network's NAT64 prefix could not be learned, so the IPv6 answers of %q are refused while the firewall is on",
				netcheck.ErrBlocked, host)
		}
		return nil, fmt.Errorf("%w: %q has no address", netcheck.ErrBlocked, host)
	}
	return allowed, nil
}

// plainIPv6 reports whether a is IPv6 and not IPv4-mapped.
func plainIPv6(a netip.Addr) bool { return a.Is6() && !a.Is4In6() }

// nat64TTL is how long learned NAT64 prefixes are kept. A failed lookup is
// not kept, so the next request asks again.
const nat64TTL = time.Minute

// nat64Prefixes returns the network's NAT64 prefixes, learned from the
// IPv6 answers for ipv4only.arpa (RFC 7050). A name that has no IPv6
// answer means no DNS64 and no prefix. Any other failure is an error.
func (s *Server) nat64Prefixes(ctx context.Context) ([]netip.Prefix, error) {
	now := s.cfg.Now()
	s.nat64Mu.Lock()
	if now.Before(s.nat64Until) {
		p := s.nat64
		s.nat64Mu.Unlock()
		return p, nil
	}
	s.nat64Mu.Unlock()
	lookup := s.guard.LookupNetIP
	if lookup == nil {
		lookup = net.DefaultResolver.LookupNetIP
	}
	answers, err := lookup(ctx, "ip6", firewall.NAT64Name)
	if err != nil {
		var dnsErr *net.DNSError
		if !errors.As(err, &dnsErr) || !dnsErr.IsNotFound {
			return nil, fmt.Errorf("inject: cannot resolve %s: %w", firewall.NAT64Name, err)
		}
		answers = nil
	}
	p := firewall.NAT64Prefixes(answers)
	s.nat64Mu.Lock()
	s.nat64, s.nat64Until = p, now.Add(nat64TTL)
	s.nat64Mu.Unlock()
	return p, nil
}

// resolve returns the addresses of host: the literal itself, or the
// answers of the guard's resolver, each IPv4-mapped answer as IPv4.
func (s *Server) resolve(ctx context.Context, host string) ([]netip.Addr, error) {
	if a, err := netip.ParseAddr(host); err == nil {
		return []netip.Addr{a}, nil
	}
	lookup := s.guard.LookupNetIP
	if lookup == nil {
		lookup = net.DefaultResolver.LookupNetIP
	}
	answer, err := lookup(ctx, "ip", host)
	if err != nil {
		return nil, fmt.Errorf("inject: cannot resolve %q: %w", host, err)
	}
	out := make([]netip.Addr, 0, len(answer))
	for _, a := range answer {
		out = append(out, a.Unmap())
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("inject: %q has no address", host)
	}
	return out, nil
}
