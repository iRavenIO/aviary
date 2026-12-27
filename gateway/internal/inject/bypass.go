package inject

import (
	"context"
	"errors"
	"net/netip"
	"strconv"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/netcheck"
	"github.com/iRavenIO/aviary/gateway/internal/proxy"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// serveRelay relays one stream unread: a host of the bypass list
// or SSH. It decides again on the name, as for every
// request: the policy must allow it, and for the bypass list the host must be
// on the run's list. It dials through dialUpstream, so the address guard and
// the firewall hold, answers one verdict byte, and then relays the bytes.
// Nothing is added to them: no credential, no header. The record is metadata
// only. It is the one record of the connection: av-proxy writes none once
// this side answered.
func (ex *exchange) serveRelay(st *state, h proxy.InjectorHeader) {
	s := ex.s
	ex.rec.Port = h.Port
	ex.rec.Name = h.Host
	ex.recordable = true

	// kind is the record reason of the relay and names it in the log.
	var kind, why string
	if h.Scheme == proxy.SchemeSSH {
		kind = proxy.ReasonSSH
		ex.rec.Protocol = "ssh"
		why = proxy.SSHRefusal(st.pol, h.Host)
	} else {
		kind = proxy.ReasonBypass
		ex.rec.Protocol = "https"
		ex.rec.SNI = h.Host
		if proxy.Bypassed(s.bypass, h.Host, h.Port) {
			why = proxy.BypassRefusal(st.pol, h.Host)
		} else {
			why = proxy.ReasonBypassRefused + ": not on the bypass list"
		}
	}
	if why != "" {
		ex.refuseRelay(kind, why)
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), s.dialTimeout)
	port := strconv.Itoa(h.Port)
	// The name of the header is the only name dialled: a bypass SNI equals it
	// (av-proxy checked), and whatever Host the guest sends inside TLS is
	// never read, so domain fronting reaches only the address of this name.
	up, err := s.dialUpstream(ctx, h.Host, port)
	cancel()
	if err != nil {
		var fe *firewallError
		switch {
		case errors.As(err, &fe):
			ex.rec.Address = fe.addr.String()
			ex.refuseRelay(kind, fe.verdict.Text())
		case errors.Is(err, netcheck.ErrBlocked):
			ex.refuseRelay(kind, ReasonUpstreamRefused)
		default:
			// A dial that failed is not a decision of the policy, so the
			// record is not "blocked": metadata only, ended reset.
			ex.rec.Visibility = wire.VisibilityMetadataOnly
			ex.rec.Status = wire.StatusReset
			ex.rec.Reason = cleanReason(ReasonUpstreamDial)
			ex.verdict(proxy.BypassRefused)
			s.log.Info(kind+" dial failed", "host", h.Host, "reason", err.Error())
		}
		return
	}
	if ap, perr := netip.ParseAddrPort(up.RemoteAddr().String()); perr == nil {
		ex.rec.Address = ap.Addr().Unmap().String()
	}
	ex.up = up
	if !s.trackUpstream(up) {
		_ = up.Close()
		ex.refuseRelay(kind, ReasonNotConfigured)
		return
	}
	defer func() {
		_ = up.Close()
		s.untrack(up)
	}()
	if !ex.verdict(proxy.BypassOpen) {
		ex.rec.Visibility = wire.VisibilityMetadataOnly
		ex.rec.Status = wire.StatusReset
		ex.rec.Reason = kind
		return
	}
	ex.rec.Visibility = wire.VisibilityMetadataOnly
	ex.rec.Status = wire.StatusCompleted
	ex.rec.Reason = kind
	if err := proxy.Relay(ex.c, up, IdleTimeout, &ex.upBytes, &ex.downBytes); err != nil {
		ex.rec.Status = wire.StatusReset
		if isTimeout(err) {
			ex.rec.Status = wire.StatusTimedOut
		}
	}
}

// verdict writes the one verdict byte to av-proxy.
func (ex *exchange) verdict(b byte) bool {
	_ = ex.c.SetWriteDeadline(time.Now().Add(RequestHeadTimeout))
	_, err := ex.c.Write([]byte{b})
	_ = ex.c.SetWriteDeadline(time.Time{})
	return err == nil
}

// refuseRelay marks the record blocked and tells av-proxy. It writes no HTTP
// answer: the guest does not speak HTTP on this stream.
func (ex *exchange) refuseRelay(kind, reason string) {
	ex.rec.Visibility = wire.VisibilityBlocked
	ex.rec.Status = wire.StatusBlocked
	ex.rec.Reason = cleanReason(reason)
	ex.verdict(proxy.BypassRefused)
	ex.s.log.Info(kind+" refused", "host", ex.rec.Name, "address", ex.rec.Address, "reason", ex.rec.Reason)
}
