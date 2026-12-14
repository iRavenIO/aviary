package inject

import (
	"bufio"
	"context"
	"crypto/tls"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/httpcanon"
	"gitlab.com/koushamad/aviary/gateway/internal/netcheck"
	"gitlab.com/koushamad/aviary/gateway/internal/policy"
	"gitlab.com/koushamad/aviary/gateway/internal/proxy"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// exchange is one request from av-proxy and its upstream connection.
type exchange struct {
	s   *Server
	c   net.Conn
	rec wire.Connection
	// recordable is set once the host is known; before that no record is
	// written, since a record needs a host or an address.
	recordable bool
	slot       string
	// br is the reader the request came through. Frames that follow a
	// WebSocket upgrade may already be in its buffer.
	br        *bufio.Reader
	up        net.Conn
	upBytes   atomic.Uint64
	downBytes atomic.Uint64
}

// serve handles one stream from av-proxy. The caller closes c.
func (s *Server) serve(c net.Conn) {
	ex := &exchange{s: s, c: c, rec: wire.Connection{
		ID: s.ids.Add(1), StartTs: s.micros(),
		Visibility: wire.VisibilityBlocked, Status: wire.StatusRefused,
	}}
	defer ex.finish()

	st := s.st.Load()
	if st == nil {
		ex.refuse(http.StatusServiceUnavailable, ReasonNotConfigured)
		return
	}
	_ = c.SetReadDeadline(time.Now().Add(RequestHeadTimeout))
	h, err := proxy.ReadInjectorHeader(c)
	if err != nil {
		ex.refuse(http.StatusBadRequest, ReasonBadHeader)
		return
	}
	if h.RunID != s.cfg.RunID {
		ex.refuse(http.StatusBadRequest, ReasonOtherRun)
		return
	}
	if h.Scheme == proxy.SchemeBypass {
		ex.serveBypass(st, h)
		return
	}
	ex.setHost(h)
	ex.br = bufio.NewReader(c)
	req, err := httpcanon.ReadRequest(ex.br, httpcanon.Conn{Scheme: h.Scheme, ServerName: h.Host, Port: h.Port})
	if err != nil {
		reason := ReasonRequestFailed
		if r, ok := httpcanon.ReasonOf(err); ok {
			reason = string(r)
		}
		ex.refuse(http.StatusBadRequest, reason)
		return
	}
	_ = c.SetReadDeadline(time.Time{})
	if req.Scheme != h.Scheme || req.Host != h.Host || req.Port != h.Port {
		ex.refuse(http.StatusForbidden, ReasonDecisionDiffers)
		return
	}

	// Decide again. The proxy's rule and slot are only what to compare with.
	d := policy.Decide(st.pol, req.Policy())
	if !d.Allowed {
		ex.refuse(http.StatusForbidden, decisionText(d))
		return
	}
	if d.RuleID != h.RuleID || d.Credential != h.Slot {
		ex.refuse(http.StatusForbidden, ReasonDecisionDiffers)
		return
	}
	ex.rec.RuleID = d.RuleID
	ex.slot = d.Credential

	// The swap and the mask copy the secret under one read lock, so a
	// set-credential between them cannot leave an answer unmasked (task R1).
	s.secretMu.RLock()
	v := s.checkCredentials(st, req, d)
	var mk *mask
	if v.status == 0 {
		mk = s.maskFor(v.swap)
	}
	s.secretMu.RUnlock()
	if v.status != 0 {
		ex.refuse(v.status, v.reason)
		if v.alert != "" {
			ex.alert(v.alert)
		}
		return
	}
	if v.swap != nil {
		// B2-2: the answer to a request that carries a secret must be
		// readable by the mask, so it asks for no compression, whatever the
		// guest asked for.
		hdr := make(httpcanon.Header, 0, len(req.Header)+1)
		for i, f := range req.Header {
			switch {
			case i == v.swap.index:
				f.Value = v.swap.value
			case f.Name == "accept-encoding":
				continue
			}
			hdr = append(hdr, f)
		}
		req.Header = append(hdr, httpcanon.Field{Name: "accept-encoding", Value: "identity"})
	}
	// Spec 7.8: a placeholder in the body is refused like one in the head,
	// unless the verdict swapped the slot's header: then the request goes over
	// https to the slot's own host, which gets the secret anyway, so its body
	// passes unchanged (a placeholder in it is never swapped). Otherwise the
	// guard closes the upstream connection before a whole placeholder leaves.
	if v.swap == nil {
		req.Body = newPlaceholderGuard(req.Body, s.needles)
	}
	if d.MaxRequestBytes != policy.NoLimit && req.ContentLength == httpcanon.UnknownLength {
		req.Body = &limitReader{r: req.Body, left: d.MaxRequestBytes}
	}
	ex.forward(req, mk, v.swap != nil)
}

// compressed reports whether an answer carries a content-encoding other than
// identity.
func compressed(h httpcanon.Header) bool {
	for _, v := range h.Values("content-encoding") {
		for _, tok := range strings.Split(v, ",") {
			tok = strings.ToLower(strings.TrimSpace(tok))
			if tok != "" && tok != "identity" {
				return true
			}
		}
	}
	return false
}

// decisionText is the policy's reason and its detail, both fixed texts or
// canonical names.
func decisionText(d policy.Decision) string {
	if d.Detail == "" {
		return string(d.Reason)
	}
	return string(d.Reason) + ": " + d.Detail
}

// setHost fills the record's name or address from the checked header.
func (ex *exchange) setHost(h proxy.InjectorHeader) {
	ex.rec.Protocol = h.Scheme
	ex.rec.Port = h.Port
	if a, err := netip.ParseAddr(h.Host); err == nil {
		ex.rec.Address = a.String()
	} else {
		ex.rec.Name = h.Host
		if h.Scheme == "https" {
			ex.rec.SNI = h.Host
		}
	}
	ex.recordable = true
}

// forward dials upstream, sends the request and streams the answer back.
func (ex *exchange) forward(req *httpcanon.Request, m *mask, swapped bool) {
	s := ex.s
	up, reason, status := ex.dial(req)
	if up == nil {
		ex.refuse(status, reason)
		return
	}
	ex.up = up
	if !s.trackUpstream(up) {
		_ = up.Close()
		ex.refuse(http.StatusServiceUnavailable, ReasonNotConfigured)
		return
	}
	defer func() {
		_ = up.Close()
		s.untrack(up)
	}()
	upc := &countConn{Conn: up, n: &ex.upBytes, idle: IdleTimeout}

	if err := httpcanon.WriteRequest(upc, req); err != nil {
		// Close upstream first, so the server never gets the rest.
		_ = up.Close()
		switch {
		case errors.Is(err, errPlaceholder):
			ex.refuse(http.StatusForbidden, ReasonPlaceholder)
			ex.alert(wire.AlertPlaceholderMisuse)
		case errors.Is(err, errBodyTooLarge):
			ex.refuse(http.StatusForbidden, ReasonBodyTooLarge)
		case isTimeout(err):
			ex.refuse(http.StatusGatewayTimeout, ReasonUpstreamTimeout)
		default:
			ex.refuse(http.StatusBadGateway, ReasonRequestFailed)
		}
		return
	}

	_ = up.SetReadDeadline(time.Now().Add(ResponseHeaderTimeout))
	upBR := bufio.NewReader(&countReader{r: up, n: &ex.downBytes})
	resp, err := httpcanon.ReadResponse(upBR, req)
	if err != nil {
		reason := ReasonUpstreamAnswer
		if isTimeout(err) {
			ex.refuse(http.StatusGatewayTimeout, ReasonUpstreamTimeout)
			return
		}
		if r, ok := httpcanon.ReasonOf(err); ok {
			reason += ": " + string(r)
		}
		ex.refuse(http.StatusBadGateway, reason)
		return
	}
	_ = up.SetReadDeadline(time.Time{})
	if swapped && compressed(resp.Header) {
		// The mask cannot see into a compressed answer, so none of it is
		// relayed (B2-2).
		_ = up.Close()
		ex.refuse(http.StatusBadGateway, ReasonCompressedAnswer)
		ex.alertDetail(wire.AlertPlaceholderMisuse, detailCompressed)
		return
	}

	// The answer is untrusted and passes as it is: redirects are not
	// followed. Every secret of the run is masked out of it.
	resp.Status = m.text(resp.Status)
	resp.Header = m.header(resp.Header)
	resp.Body = newMaskReader(&idleReader{r: resp.Body, c: up, idle: IdleTimeout}, m)
	ex.rec.Visibility = wire.VisibilityInspected
	ex.rec.Status = wire.StatusCompleted
	ex.rec.Reason = ""
	down := &deadlineWriter{c: ex.c, idle: IdleTimeout}
	if err := httpcanon.WriteResponse(down, resp); err != nil {
		ex.ended(err)
		return
	}
	if resp.WebSocket != nil {
		ex.relayWebSocket(ex.br, upBR, upc, m)
	}
}

// ended marks an exchange whose answer stopped part way.
func (ex *exchange) ended(err error) {
	ex.rec.Status = wire.StatusReset
	ex.rec.Reason = ReasonAnswerEndedEarly
	if isTimeout(err) {
		ex.rec.Status = wire.StatusTimedOut
	}
}

// dial connects upstream through the guard and, for https, verifies the
// server: TLS 1.2 or later, the chain against the roots, and the name. It
// returns the connection, or the reason and status of a refusal.
func (ex *exchange) dial(req *httpcanon.Request) (net.Conn, string, int) {
	s := ex.s
	ctx, cancel := context.WithTimeout(context.Background(), DialTimeout)
	defer cancel()
	if policy.IsLoopbackName(req.Host) {
		return ex.dialLoopback(ctx, req)
	}
	if policy.IsRegistryName(req.Host) {
		return ex.dialRegistry(ctx, req)
	}
	addr := net.JoinHostPort(req.Host, strconv.Itoa(req.Port))
	raw, err := s.dialUpstream(ctx, req.Host, strconv.Itoa(req.Port), addr)
	if err != nil {
		var fe *firewallError
		if errors.As(err, &fe) {
			ex.rec.Address = fe.addr.String()
			s.log.Info("upstream refused by the firewall", "host", req.Host, "reason", fe.verdict.Text())
			return nil, fe.verdict.Text(), http.StatusForbidden
		}
		if errors.Is(err, netcheck.ErrBlocked) {
			s.log.Info("upstream refused", "host", req.Host, "reason", err.Error())
			return nil, ReasonUpstreamRefused, http.StatusForbidden
		}
		s.log.Info("upstream dial failed", "host", req.Host, "reason", err.Error())
		return nil, ReasonUpstreamDial, http.StatusBadGateway
	}
	if ap, perr := netip.ParseAddrPort(raw.RemoteAddr().String()); perr == nil {
		ex.rec.Address = ap.Addr().Unmap().String()
	}
	if req.Scheme != "https" {
		return raw, "", 0
	}
	tc := tls.Client(raw, &tls.Config{
		ServerName: req.Host,
		RootCAs:    s.cfg.Roots,
		MinVersion: tls.VersionTLS12,
		NextProtos: []string{"http/1.1"},
	})
	hctx, hcancel := context.WithTimeout(context.Background(), HandshakeTimeout)
	defer hcancel()
	if err := tc.HandshakeContext(hctx); err != nil {
		_ = raw.Close()
		s.log.Info("upstream TLS refused", "host", req.Host, "reason", err.Error())
		return nil, ReasonUpstreamTLS, http.StatusBadGateway
	}
	ex.rec.ALPN = tc.ConnectionState().NegotiatedProtocol
	return tc, "", 0
}

// dialLoopback connects the Mac loopback forward (amendment C71) to
// 127.0.0.1 on the request's port. It never resolves a name and never takes
// another address. Decide has already allowed the request for this port; the
// check here is the second one, so no other path reaches the Mac loopback.
func (ex *exchange) dialLoopback(ctx context.Context, req *httpcanon.Request) (net.Conn, string, int) {
	if req.Scheme != "http" || ex.rec.RuleID != policy.LoopbackRuleID(req.Port) {
		return nil, ReasonDecisionDiffers, http.StatusForbidden
	}
	target := netip.AddrPortFrom(netip.AddrFrom4([4]byte{127, 0, 0, 1}), uint16(req.Port))
	var d net.Dialer
	raw, err := d.DialContext(ctx, "tcp4", target.String())
	if err != nil {
		ex.s.log.Info("loopback forward dial failed", "port", req.Port, "reason", err.Error())
		return nil, ReasonUpstreamDial, http.StatusBadGateway
	}
	ex.rec.Address = target.Addr().String()
	conn, ok := ex.s.trackLoopback(raw, req.Port)
	if !ok {
		ex.s.log.Info("loopback forward dropped: the mode changed during the dial", "port", req.Port)
		return nil, ReasonDecisionDiffers, http.StatusForbidden
	}
	return conn, "", 0
}

// dialRegistry connects the Mac registry cache forward (task K2) to
// 127.0.0.1 on the policy's registry port. Decide has already allowed the
// request; this is the second check, so no other path reaches the cache. It
// never resolves a name and never takes another address.
func (ex *exchange) dialRegistry(ctx context.Context, req *httpcanon.Request) (net.Conn, string, int) {
	port := ex.s.st.Load().pol.RegistryPort
	if req.Scheme != "http" || req.Port != policy.RegistryVMPort || ex.rec.RuleID != policy.RegistryRuleID ||
		port < policy.MinLoopbackPort || port > 65535 {
		return nil, ReasonDecisionDiffers, http.StatusForbidden
	}
	target := netip.AddrPortFrom(netip.AddrFrom4([4]byte{127, 0, 0, 1}), uint16(port))
	var d net.Dialer
	raw, err := d.DialContext(ctx, "tcp4", target.String())
	if err != nil {
		ex.s.log.Info("registry forward dial failed", "reason", err.Error())
		return nil, ReasonUpstreamDial, http.StatusBadGateway
	}
	ex.rec.Address = target.Addr().String()
	return raw, "", 0
}

// relayWebSocket relays frames both ways after a 101 answer. A frame from
// av-proxy that carries a placeholder ends the relay before it is written;
// a frame from upstream has every secret masked.
func (ex *exchange) relayWebSocket(fromProxy io.Reader, upBR *bufio.Reader, upc net.Conn, m *mask) {
	s := ex.s
	var misuse atomic.Bool
	guard := &refusingWriter{w: upc, refuse: &misuse}
	errc := make(chan error, 2)
	go func() {
		errc <- httpcanon.RelayFrames(guard, fromProxy, true, httpcanon.WebSocketMaxFramePayload, func(f *httpcanon.Frame) {
			if s.containsNeedle(f.Payload) {
				misuse.Store(true)
			}
		})
	}()
	go func() {
		down := &deadlineWriter{c: ex.c, idle: IdleTimeout}
		fm := &frameMasker{m: m}
		errc <- httpcanon.RelayFrames(down, &idleReader{r: upBR, c: upc, idle: IdleTimeout}, false,
			httpcanon.WebSocketMaxFramePayload, func(f *httpcanon.Frame) { fm.frame(f.Payload) })
	}()
	err := <-errc
	_ = ex.c.Close()
	_ = upc.Close()
	<-errc
	if misuse.Load() {
		ex.rec.Status = wire.StatusBlocked
		ex.rec.Reason = ReasonPlaceholder
		ex.alert(wire.AlertPlaceholderMisuse)
		return
	}
	if err != nil && !errors.Is(err, io.EOF) {
		ex.ended(err)
	}
}

// refusingWriter fails every write once refuse is set, so a frame the
// observer refused is never written.
type refusingWriter struct {
	w      io.Writer
	refuse *atomic.Bool
}

var errRefusedFrame = errors.New("inject: frame refused")

func (r *refusingWriter) Write(p []byte) (int, error) {
	if r.refuse.Load() {
		return 0, errRefusedFrame
	}
	return r.w.Write(p)
}

// refuse answers av-proxy with a fixed text and marks the record.
func (ex *exchange) refuse(status int, reason string) {
	ex.rec.Visibility = wire.VisibilityBlocked
	ex.rec.Status = wire.StatusRefused
	if status == http.StatusForbidden || status == http.StatusUnauthorized {
		ex.rec.Status = wire.StatusBlocked
	}
	if status == http.StatusGatewayTimeout {
		ex.rec.Status = wire.StatusTimedOut
	}
	ex.rec.Reason = cleanReason(reason)
	body := "Aviary refused this request in the network gateway: " + cleanReason(reason) + "\n"
	resp := &httpcanon.Response{
		StatusCode:    status,
		Status:        http.StatusText(status),
		Header:        httpcanon.Header{{Name: "content-type", Value: "text/plain; charset=utf-8"}},
		ContentLength: int64(len(body)),
		Body:          stringReader(body),
	}
	_ = ex.c.SetWriteDeadline(time.Now().Add(RequestHeadTimeout))
	_ = httpcanon.WriteResponse(ex.c, resp)
	ex.s.log.Info("request refused", "host", ex.rec.Name, "address", ex.rec.Address,
		"rule", ex.rec.RuleID, "status", status, "reason", ex.rec.Reason)
}

func stringReader(s string) io.Reader { return &onceReader{b: []byte(s)} }

type onceReader struct{ b []byte }

func (o *onceReader) Read(p []byte) (int, error) {
	if len(o.b) == 0 {
		return 0, io.EOF
	}
	n := copy(p, o.b)
	o.b = o.b[n:]
	return n, nil
}

// alert records a blocked misuse of a credential (ruling G5).
func (ex *exchange) alert(kind string) {
	detail := detailPlaceholder
	if kind == wire.AlertForeignCredential {
		detail = detailForeign
	}
	ex.alertDetail(kind, detail)
}

// alertDetail records an alert with a fixed detail sentence.
func (ex *exchange) alertDetail(kind, detail string) {
	host := ex.rec.Name
	if host == "" {
		host = ex.rec.Address
	}
	a := wire.Alert{
		Ts: ex.s.micros(), Kind: kind, Host: host, Slot: ex.slot,
		ConnectionID: ex.rec.ID, Detail: detail,
	}
	if a.Validate() != nil {
		ex.s.log.Error("alert not recordable", "kind", kind, "rule", ex.rec.RuleID)
		return
	}
	ex.s.log.Info("alert", "kind", kind, "host", host, "slot", ex.slot)
	ex.s.record(a)
}

// finish writes the connection record.
func (ex *exchange) finish() {
	if !ex.recordable {
		return
	}
	ex.rec.EndTs = max(ex.s.micros(), ex.rec.StartTs)
	ex.rec.BytesUp = ex.upBytes.Load()
	ex.rec.BytesDown = ex.downBytes.Load()
	if ex.rec.Validate() != nil {
		// A name the record check refuses (localhost) is written without
		// it; the reason still says what happened.
		ex.rec.Name, ex.rec.SNI = "", ""
	}
	ex.s.record(ex.rec)
}

// cleanReason keeps a reason inside the record limits: printable ASCII.
func cleanReason(s string) string {
	b := []byte(s)
	for i, c := range b {
		if c < 0x20 || c >= 0x7f {
			b[i] = '?'
		}
	}
	if len(b) > wire.MaxReasonBytes {
		b = b[:wire.MaxReasonBytes]
	}
	return string(b)
}

func isTimeout(err error) bool {
	var ne net.Error
	return errors.Is(err, os.ErrDeadlineExceeded) || (errors.As(err, &ne) && ne.Timeout())
}

// countConn counts the bytes written upstream and moves the write deadline
// on every write.
type countConn struct {
	net.Conn
	n    *atomic.Uint64
	idle time.Duration
}

func (c *countConn) Write(p []byte) (int, error) {
	_ = c.SetWriteDeadline(time.Now().Add(c.idle))
	n, err := c.Conn.Write(p)
	c.n.Add(uint64(n))
	return n, err
}

// countReader counts the bytes read from upstream.
type countReader struct {
	r io.Reader
	n *atomic.Uint64
}

func (c *countReader) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	c.n.Add(uint64(n))
	return n, err
}

// idleReader moves the read deadline of c before every read, so an upstream
// that sends nothing for idle ends the exchange.
type idleReader struct {
	r    io.Reader
	c    net.Conn
	idle time.Duration
}

func (i *idleReader) Read(p []byte) (int, error) {
	_ = i.c.SetReadDeadline(time.Now().Add(i.idle))
	return i.r.Read(p)
}

// deadlineWriter moves the write deadline of c before every write, so an
// av-proxy that stops reading ends the exchange.
type deadlineWriter struct {
	c    net.Conn
	idle time.Duration
}

func (d *deadlineWriter) Write(p []byte) (int, error) {
	_ = d.c.SetWriteDeadline(time.Now().Add(d.idle))
	return d.c.Write(p)
}
