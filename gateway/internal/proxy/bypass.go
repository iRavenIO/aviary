package proxy

import (
	"errors"
	"io"
	"net"
	"os"
	"sync/atomic"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/policy"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// The bypass list (run.network.tlsPassthrough, ruling M7, amendment C43).
//
// For a host on the list, on port 443 only, av-proxy does not end TLS. It
// reads the client hello with the sniffer's bounds (one TLS record of at most
// 16 KiB, within HandshakeTimeout or Config.HelloTimeout), requires its one
// SNI to equal the name av-netstack handed out, decides on that name, and
// then relays the bytes, the client hello first and unchanged, to
// av-injector. av-injector decides again, dials through netcheck.Guard and
// the run's firewall like every other connection, answers one verdict byte,
// injects nothing and relays the bytes. Each side records metadata only:
// name, address, bytes each way and time, with the reason "bypass".
const (
	// SchemeBypass is the InjectorHeader scheme of a relayed stream. It is
	// never a request scheme and never a record protocol.
	SchemeBypass = "tls"
	// BypassPort is the only port a bypass host is relayed on. Any other
	// port takes the normal path.
	BypassPort = 443
	// ReasonBypass is the record reason of a relayed connection.
	ReasonBypass = "bypass"
	// ReasonBypassRefused starts the reason of a bypass the policy refused.
	ReasonBypassRefused = "bypass refused"
	// ReasonBypassUpstream is the reason when av-injector refused or could
	// not dial; its own record names the cause.
	ReasonBypassUpstream = "bypass refused by the network gateway"
	// BypassVerdictTimeout bounds the wait for av-injector's verdict: its
	// dial timeout (30 seconds, resolve and connect) and a margin.
	BypassVerdictTimeout = 45 * time.Second
)

// The verdict byte av-injector writes on a bypass stream before any upstream
// byte: open (dialled, relay follows) or refused (the stream ends).
const (
	BypassOpen    byte = 'O'
	BypassRefused byte = 'X'
)

// OnBypassList reports whether host is on the bypass list. A pattern has the
// meaning it has as the host of an allow rule, through the same code
// (policy.HostMayBeAllowed), so it never matches more than a rule would: an
// exact name matches itself, *.example.com every name under example.com but
// not example.com, and no address or blocked name ever matches.
func OnBypassList(list []string, host string) bool {
	if len(list) == 0 {
		return false
	}
	p := policy.Policy{Mode: policy.ModeAllowlist, Rules: make([]policy.Rule, 0, len(list))}
	for _, h := range list {
		p.Rules = append(p.Rules, policy.Rule{ID: "bypass", Protocol: policy.ProtocolHTTP, Host: h, Port: BypassPort})
	}
	return policy.HostMayBeAllowed(p, "https", host, BypassPort)
}

// Bypassed reports whether a stream to host and port takes the bypass path:
// the host is on the list and the port is 443.
func Bypassed(list []string, host string, port int) bool {
	return port == BypassPort && OnBypassList(list, host)
}

// BypassRefusal decides on the name of a bypass stream. It returns "" when
// the stream may be relayed and the record reason otherwise. deny and the
// blocked names win over the list in every mode; mode blocked refuses every
// bypass stream (amendment C65); in allowlist mode a rule
// must also allow the host on port 443, as the live switch to allowlist
// requires of an open TLS stream (stream.allowedBy).
func BypassRefusal(p policy.Policy, host string) string {
	names := p
	names.Mode = policy.ModeOpen
	// Spec is silent: a bypassed stream has no method and no path, so the
	// method, path and body limits of a rule cannot hold inside it. Decide
	// runs without rules on the plainest request, GET /, which leaves only
	// its name checks (deny, blocked names, the policy's own form). A rule
	// then only decides whether the host may be reached at all (allowlist
	// mode below); the plan refuses a credential rule for a bypass host.
	names.Rules = nil
	d := policy.Decide(names, policy.Request{Scheme: "https", Host: host, Port: BypassPort, Method: "GET", Path: "/"})
	if !d.Allowed {
		return ReasonBypassRefused + ": " + decisionReason(d)
	}
	switch p.Mode {
	case policy.ModeOpen:
		return ""
	case policy.ModeBlocked, policy.ModeAgentMcp:
		// Amendment C65: the bypass list does not hold while blocked, also
		// for a host an agent rule names; nor in agent-mcp (amendment C71).
		return ReasonBypassRefused + ": " + ReasonBlockedMode
	case policy.ModeAllowlist:
		if policy.HostMayBeAllowed(p, "https", host, BypassPort) {
			return ""
		}
		return ReasonBypassRefused + ": " + string(policy.ReasonNoRule)
	default:
		return ReasonBypassRefused + ": " + string(policy.ReasonInvalidMode)
	}
}

// ReasonBlockedMode is the reason of a bypass stream refused in mode blocked.
// Mode agent-mcp gives the same reason: it is blocked plus the MCP hosts.
const ReasonBlockedMode = "the network mode is blocked"

func decisionReason(d policy.Decision) string {
	if d.Detail == "" {
		return string(d.Reason)
	}
	return string(d.Reason) + ": " + d.Detail
}

// serveBypass relays a bypass stream. prefix holds every byte the sniffer
// read, the whole client hello and nothing after it.
func (st *stream) serveBypass(prefix []byte, sni string) {
	s := st.s
	st.set(func(r *wire.Connection) { r.Protocol = "https"; r.SNI = sni })
	if sni != st.h.Name {
		st.end(wire.StatusReset, ReasonTLSNameDiffers)
		return
	}
	// relayed is set before the decision, so a removeRule that swaps the
	// policy after it sees this stream, and one before it is seen here.
	st.mu.Lock()
	st.relayed = true
	st.mu.Unlock()
	if why := BypassRefusal(s.policy(), st.h.Name); why != "" {
		st.end(wire.StatusBlocked, why)
		return
	}
	inj, err := s.cfg.Injector.Open()
	if err != nil {
		if errors.Is(err, ErrStreamUnavailable) {
			st.end(wire.StatusRefused, ReasonNoStream)
			return
		}
		st.end(wire.StatusReset, ReasonInjector)
		s.fatal(ErrInjectorLost)
		return
	}
	if !s.track(inj) {
		_ = inj.Close()
		return
	}
	defer func() {
		_ = inj.Close()
		s.untrack(inj)
	}()
	head, err := InjectorHeader{
		RunID: s.cfg.RunID, Scheme: SchemeBypass, Host: st.h.Name, Port: BypassPort,
	}.Marshal()
	if err == nil {
		_ = inj.SetWriteDeadline(time.Now().Add(BypassVerdictTimeout))
		_, err = inj.Write(head)
	}
	if err != nil {
		st.end(wire.StatusReset, ReasonInjector)
		return
	}
	// No byte of the guest goes to av-injector before its verdict.
	_ = inj.SetReadDeadline(time.Now().Add(BypassVerdictTimeout))
	var verdict [1]byte
	if _, err := io.ReadFull(inj, verdict[:]); err != nil || (verdict[0] != BypassOpen && verdict[0] != BypassRefused) {
		// No verdict: av-injector did not take the stream as a bypass (or
		// ended), so it wrote no record of it and this one stays. It is a
		// fault of the gateway, not a decision of the policy.
		st.end(wire.StatusReset, ReasonInjector)
		return
	}
	// av-injector recorded the stream, with the address it dialled or the
	// reason it refused (review 3, A-L2).
	st.mu.Lock()
	st.injectorRecords = true
	st.mu.Unlock()
	if verdict[0] != BypassOpen {
		st.end(wire.StatusBlocked, ReasonBypassUpstream)
		return
	}
	_ = inj.SetDeadline(time.Time{})
	if _, err := inj.Write(prefix); err != nil {
		st.end(wire.StatusReset, ReasonInjector)
		return
	}
	st.set(func(r *wire.Connection) {
		r.Visibility = wire.VisibilityMetadataOnly
		r.Reason = ReasonBypass
	})
	if err := Relay(st.raw.Conn, inj, IdleTimeout, &st.raw.up, &st.raw.down); err != nil {
		if isTimeout(err) {
			st.end(wire.StatusTimedOut, ReasonBypass)
		} else {
			st.end(wire.StatusReset, ReasonBypass)
		}
	}
}

func isTimeout(err error) bool {
	var ne net.Error
	return errors.Is(err, os.ErrDeadlineExceeded) || (errors.As(err, &ne) && ne.Timeout())
}

// Relay copies bytes both ways between a and b, unread, until both
// directions end. The end of one direction half-closes the write side of the
// other connection when it can, and closes it otherwise. An error ends both.
// The relay ends when no byte moves either way for idle. aToB and bToA count
// the bytes written each way; either may be nil.
func Relay(a, b net.Conn, idle time.Duration, aToB, bToA *atomic.Uint64) error {
	var last atomic.Int64
	last.Store(time.Now().UnixNano())
	// closed is set when one direction ended cleanly and its peer could not
	// be half-closed, so it was closed: the other direction then ends on
	// "closed", which is not an error.
	var closed atomic.Bool
	errc := make(chan error, 2)
	pipe := func(dst, src net.Conn, n *atomic.Uint64) {
		buf := make([]byte, 32<<10)
		var err error
		for {
			_ = src.SetReadDeadline(time.Now().Add(idle))
			k, rerr := src.Read(buf)
			if k > 0 {
				last.Store(time.Now().UnixNano())
				_ = dst.SetWriteDeadline(time.Now().Add(idle))
				w, werr := dst.Write(buf[:k])
				if n != nil {
					n.Add(uint64(w))
				}
				if werr != nil {
					err = werr
					break
				}
			}
			if rerr != nil {
				// A quiet direction is not idle while the other one moves.
				if isTimeout(rerr) && time.Since(time.Unix(0, last.Load())) < idle {
					continue
				}
				if !errors.Is(rerr, io.EOF) && !closed.Load() {
					err = rerr
				}
				break
			}
		}
		if err != nil {
			_ = a.Close()
			_ = b.Close()
		} else if cw, ok := dst.(interface{ CloseWrite() error }); !ok || cw.CloseWrite() != nil {
			closed.Store(true)
			_ = dst.Close()
		}
		errc <- err
	}
	go pipe(b, a, aToB)
	go pipe(a, b, bToA)
	err := <-errc
	if err2 := <-errc; err == nil {
		err = err2
	}
	return err
}
