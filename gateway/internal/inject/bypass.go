package inject

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"strconv"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/netcheck"
	"gitlab.com/koushamad/aviary/gateway/internal/proxy"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// serveBypass relays one stream of the bypass list (ruling M7). It decides
// again on the name, as for every request: the host must be on the run's
// bypass list and pass the policy. It dials through dialUpstream, so the
// address guard and the firewall hold, answers one verdict byte, and then
// relays the bytes unread. Nothing is added to them: no credential, no
// header. The record is metadata only. It is the one record of the
// connection: av-proxy writes none once this side answered (review 3, A-L2).
func (ex *exchange) serveBypass(st *state, h proxy.InjectorHeader) {
	s := ex.s
	ex.rec.Protocol = "https"
	ex.rec.Port = h.Port
	ex.rec.Name = h.Host
	ex.rec.SNI = h.Host
	ex.recordable = true

	if !proxy.Bypassed(s.bypass, h.Host, h.Port) {
		ex.refuseBypass(proxy.ReasonBypassRefused + ": not on the bypass list")
		return
	}
	if why := proxy.BypassRefusal(st.pol, h.Host); why != "" {
		ex.refuseBypass(why)
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), DialTimeout)
	port := strconv.Itoa(h.Port)
	// The name of the header is the only name dialled: the SNI equals it
	// (av-proxy checked), and whatever Host the guest sends inside TLS is
	// never read, so domain fronting reaches only the address of this name.
	up, err := s.dialUpstream(ctx, h.Host, port, net.JoinHostPort(h.Host, port))
	cancel()
	if err != nil {
		var fe *firewallError
		switch {
		case errors.As(err, &fe):
			ex.rec.Address = fe.addr.String()
			ex.refuseBypass(fe.verdict.Text())
		case errors.Is(err, netcheck.ErrBlocked):
			ex.refuseBypass(ReasonUpstreamRefused)
		default:
			// A dial that failed is not a decision of the policy, so the
			// record is not "blocked": metadata only, ended reset (review 3,
			// A-L2).
			ex.rec.Visibility = wire.VisibilityMetadataOnly
			ex.rec.Status = wire.StatusReset
			ex.rec.Reason = cleanReason(ReasonUpstreamDial)
			ex.verdict(proxy.BypassRefused)
			s.log.Info("bypass dial failed", "host", h.Host, "reason", err.Error())
		}
		return
	}
	if ap, perr := netip.ParseAddrPort(up.RemoteAddr().String()); perr == nil {
		ex.rec.Address = ap.Addr().Unmap().String()
	}
	ex.up = up
	if !s.trackUpstream(up) {
		_ = up.Close()
		ex.refuseBypass(ReasonNotConfigured)
		return
	}
	defer func() {
		_ = up.Close()
		s.untrack(up)
	}()
	if !ex.verdict(proxy.BypassOpen) {
		ex.rec.Visibility = wire.VisibilityMetadataOnly
		ex.rec.Status = wire.StatusReset
		ex.rec.Reason = proxy.ReasonBypass
		return
	}
	ex.rec.Visibility = wire.VisibilityMetadataOnly
	ex.rec.Status = wire.StatusCompleted
	ex.rec.Reason = proxy.ReasonBypass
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

// refuseBypass marks the record blocked and tells av-proxy. It writes no
// HTTP answer: the guest speaks TLS on this stream.
func (ex *exchange) refuseBypass(reason string) {
	ex.rec.Visibility = wire.VisibilityBlocked
	ex.rec.Status = wire.StatusBlocked
	ex.rec.Reason = cleanReason(reason)
	ex.verdict(proxy.BypassRefused)
	ex.s.log.Info("bypass refused", "host", ex.rec.Name, "address", ex.rec.Address, "reason", ex.rec.Reason)
}
