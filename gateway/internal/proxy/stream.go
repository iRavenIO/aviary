package proxy

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"errors"
	"io"
	"net"
	"net/http"
	"os"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/httpcanon"
	"github.com/iRavenIO/aviary/gateway/internal/netstack/handoff"
	"github.com/iRavenIO/aviary/gateway/internal/policy"
	"github.com/iRavenIO/aviary/gateway/internal/sniff"
	"github.com/iRavenIO/aviary/gateway/internal/tlsmint"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// stream is one guest stream and the connection record it ends with.
type stream struct {
	s     *Server
	h     handoff.Header
	raw   *countConn
	start int64

	// pmu guards pend and closed. pend counts the exchange records still
	// waiting for their capture records; the connection record follows
	// them. Once closed is set no exchange is added, so a late HTTP/2
	// handler never touches a counter that is being waited on.
	// inflight holds the policy request of each exchange running on the
	// stream (one per HTTP/2 stream), under mu. A switch to allowlist asks the
	// policy about each of them.
	inflight map[*policy.Request]struct{}

	pmu    sync.Mutex
	pend   int
	closed bool

	mu   sync.Mutex
	rec  wire.Connection
	hide bool // The record host check refused a request host
	// relayed is set when a stream takes the bypass path; removeRule then
	// decides on it again.
	relayed bool
	// ssh is set for a stream to port 22, which is relayed as SSH or reset.
	ssh bool
	// injectorRecords is set once av-injector answered a relayed stream with
	// a verdict byte. Its record, which holds the dialled address, is then
	// the one record of the connection, and this stream writes none, so the connection is one row and counts once.
	injectorRecords bool
}

// relayRefused reports whether the stream is relayed unread and p refuses it.
// An inspected stream is never refused here.
func (st *stream) relayRefused(p policy.Policy) bool {
	st.mu.Lock()
	relayed, ssh := st.relayed, st.ssh
	st.mu.Unlock()
	switch {
	case !relayed:
		return false
	case ssh:
		return SSHRefusal(p, st.h.Name) != ""
	default:
		return BypassRefusal(p, st.h.Name) != ""
	}
}

func (s *Server) serve(h handoff.Header, c net.Conn) {
	st := &stream{s: s, h: h, raw: &countConn{Conn: c}, start: s.micros()}
	st.rec = wire.Connection{
		ID: h.ID, StartTs: st.start, Protocol: "tcp", Visibility: wire.VisibilityBlocked,
		Name: h.Name, Address: h.Addr.String(), Port: int(h.Port), Status: wire.StatusCompleted,
	}
	s.mu.Lock()
	s.streams[st] = struct{}{}
	s.mu.Unlock()
	defer func() {
		s.mu.Lock()
		delete(s.streams, st)
		s.mu.Unlock()
	}()
	defer st.finish()

	if h.Port == policy.SSHPort {
		// Port 22 carries SSH or nothing, so it never
		// reaches the HTTP or TLS path.
		st.serveSSH()
		return
	}

	res, err := sniff.Sniff(st.raw, s.cfg.HelloTimeout)
	pc := &prefixConn{Conn: st.raw, r: io.MultiReader(bytes.NewReader(res.Prefix), st.raw)}
	ic := &idleConn{Conn: pc, idle: IdleTimeout}
	switch {
	case res.Kind == sniff.KindHTTP && err == nil:
		st.serveHTTP(ic)
	case res.Kind == sniff.KindTLS && err == nil && h.Name != "" && Bypassed(s.bypass, h.Name, int(h.Port)):
		// A host of the bypass list, on port 443 only. A hello
		// the sniffer refused (no SNI, more than one name, ECH, malformed,
		// too large, too slow) never gets here.
		st.serveBypass(res.Prefix, res.ServerName)
	case res.Kind == sniff.KindTLS && err == nil:
		st.serveTLS(ic, res.ServerName)
	case res.Kind == sniff.KindTLS:
		st.set(func(r *wire.Connection) { r.Protocol = "https" })
		st.end(wire.StatusReset, err.Error())
	case errors.Is(err, sniff.ErrTimeout):
		st.end(wire.StatusTimedOut, ReasonNotSupported)
	default:
		// Other protocols are blocked in v1.
		st.end(wire.StatusReset, ReasonNotSupported)
	}
}

func (st *stream) set(f func(*wire.Connection)) {
	st.mu.Lock()
	f(&st.rec)
	st.mu.Unlock()
}

// end sets the status and keeps the first reason.
func (st *stream) end(status, reason string) {
	st.set(func(r *wire.Connection) {
		if r.Status == wire.StatusCompleted {
			r.Status = status
		}
		if r.Reason == "" {
			r.Reason = cleanReason(reason)
		}
	})
}

// allowedBy reports whether the policy could let this stream's requests
// through. A stream not yet known as HTTP or TLS, and one with no name, is
// not: when in doubt the switch closes it.
func (st *stream) allowedBy(p policy.Policy) bool {
	st.mu.Lock()
	proto, relayed, ssh := st.rec.Protocol, st.relayed, st.ssh
	st.mu.Unlock()
	// A relayed SSH stream has no request: its name alone is decided. One
	// still waiting for its first bytes is closed, like any unplaced stream.
	if ssh {
		return relayed && SSHRefusal(p, st.h.Name) == ""
	}
	if st.h.Name == "" || (proto != "http" && proto != "https") {
		return false
	}
	if !policy.HostMayBeAllowed(p, proto, st.h.Name, int(st.h.Port)) {
		return false
	}
	// Mode blocked keeps only the agent's rules; the
	// in-flight check below then runs as allowlist on those rules. The Mac
	// loopback forward is no rule: Decide reads it from the
	// policy as it is.
	// The registry forward is no rule either.
	if !policy.IsLoopbackName(st.h.Name) && !policy.IsRegistryName(st.h.Name) {
		p = p.Effective()
		p.Mode = policy.ModeAllowlist
	}
	st.mu.Lock()
	defer st.mu.Unlock()
	for req := range st.inflight {
		if !policy.Decide(p, *req).Allowed {
			return false
		}
	}
	return true
}

// track notes an exchange in flight; the returned function ends it.
func (st *stream) track(req *policy.Request) func() {
	st.mu.Lock()
	if st.inflight == nil {
		st.inflight = map[*policy.Request]struct{}{}
	}
	st.inflight[req] = struct{}{}
	st.mu.Unlock()
	return func() {
		st.mu.Lock()
		delete(st.inflight, req)
		st.mu.Unlock()
	}
}

func (st *stream) inspected() {
	st.set(func(r *wire.Connection) { r.Visibility = wire.VisibilityInspected })
}

// addPending notes an exchange whose record waits for its capture. It
// refuses once the stream is closed. A taken slot also holds the server's
// wait group, which is safe: the stream's own goroutine still holds it.
func (st *stream) addPending() bool {
	st.pmu.Lock()
	defer st.pmu.Unlock()
	if st.closed {
		return false
	}
	st.pend++
	st.s.wg.Add(1)
	return true
}

func (st *stream) donePending() {
	st.pmu.Lock()
	st.pend--
	last := st.closed && st.pend == 0
	st.pmu.Unlock()
	if last {
		st.writeRecord()
	}
	st.s.wg.Done()
}

// finish closes the stream and writes its record. The record waits, off the
// stream's slot, for the exchange records that wait for their capture, so
// that it still follows them.
func (st *stream) finish() {
	_ = st.raw.Close()
	st.pmu.Lock()
	st.closed = true
	n := st.pend
	st.pmu.Unlock()
	if n == 0 {
		st.writeRecord()
	}
}

func (st *stream) writeRecord() {
	st.mu.Lock()
	r := st.rec
	if st.hide {
		r.Name = ""
	}
	skip := st.injectorRecords
	st.mu.Unlock()
	if skip {
		return
	}
	r.EndTs = st.s.micros()
	if r.EndTs < r.StartTs {
		r.EndTs = r.StartTs
	}
	r.BytesUp = st.raw.up.Load()
	r.BytesDown = st.raw.down.Load()
	if r.Validate() != nil && (r.Name != "" || r.SNI != "") {
		// A name the record check refuses (localhost) is left out, so
		// the stream is still recorded.
		r.Name, r.SNI = "", ""
		if r.Reason == "" {
			r.Reason = "name refused by the record check"
		}
	}
	st.s.record(r)
}

// serverName is the name every request on the stream must be for: the name av-netstack handed out, or the address for a stream to a
// direct address.
func (st *stream) serverName() string {
	if st.h.Name != "" {
		return st.h.Name
	}
	return st.h.Addr.String()
}

func (st *stream) serveHTTP(ic *idleConn) {
	st.set(func(r *wire.Connection) { r.Protocol = "http" })
	st.inspected()
	st.serveH1(ic, ic, httpcanon.Conn{Scheme: "http", ServerName: st.serverName(), Port: int(st.h.Port)})
}

// serveTLS terminates TLS when the proxy may mint for the name, and resets
// the stream otherwise.
func (st *stream) serveTLS(ic *idleConn, sni string) {
	st.set(func(r *wire.Connection) { r.Protocol = "https"; r.SNI = sni })
	if st.h.Name == "" {
		// The run CA excludes every address, so there is no leaf to mint.
		st.end(wire.StatusReset, ReasonTLSNoName)
		return
	}
	if sni != st.h.Name {
		st.end(wire.StatusReset, ReasonTLSNameDiffers)
		return
	}
	if policy.IsLoopbackName(sni) {
		// No leaf is minted for the forward's name.
		st.end(wire.StatusReset, ReasonLoopbackPlainOnly)
		return
	}
	if policy.IsRegistryName(sni) {
		// Nor for the registry forward's name.
		st.end(wire.StatusReset, ReasonRegistryPlainOnly)
		return
	}
	if _, addr, err := policy.CanonicalHost(sni); err != nil || addr.IsValid() {
		st.end(wire.StatusReset, ReasonTLSCannotMint)
		return
	}
	if _, err := tlsmint.CanonicalHostName(sni); err != nil {
		st.end(wire.StatusReset, ReasonTLSCannotMint)
		return
	}
	cfg, err := st.s.minter.ServerConfig(st.h.Name)
	if err != nil {
		st.end(wire.StatusReset, ReasonTLSCannotMint)
		return
	}
	tc := tls.Server(ic, cfg)
	ctx, cancel := context.WithTimeout(context.Background(), HandshakeTimeout)
	err = tc.HandshakeContext(ctx)
	cancel()
	if err != nil {
		st.end(wire.StatusReset, ReasonTLSRefused)
		return
	}
	alpn := tc.ConnectionState().NegotiatedProtocol
	st.set(func(r *wire.Connection) { r.ALPN = alpn })
	st.inspected()
	conn := httpcanon.Conn{Scheme: "https", ServerName: st.h.Name, Port: int(st.h.Port)}
	if alpn == "h2" {
		ic.on.Store(true)
		st.serveH2(tc, conn)
		return
	}
	st.serveH1(tc, ic, conn)
}

// serveH1 serves HTTP/1.1 requests one after another on c. ic is the idle
// layer under c; it is off while a request head is read, which has its own
// deadline.
func (st *stream) serveH1(c net.Conn, ic *idleConn, conn httpcanon.Conn) {
	br := bufio.NewReader(c)
	for {
		ic.on.Store(false)
		_ = c.SetReadDeadline(time.Now().Add(IdleTimeout))
		if _, err := br.Peek(1); err != nil {
			if errors.Is(err, os.ErrDeadlineExceeded) {
				st.end(wire.StatusTimedOut, "idle")
			}
			return
		}
		_ = c.SetReadDeadline(time.Now().Add(HeaderReadTimeout))
		req, err := httpcanon.ReadRequest(br, conn)
		if errors.Is(err, io.EOF) {
			return
		}
		if err != nil {
			st.refuseHead(c, err)
			return
		}
		_ = c.SetReadDeadline(time.Time{})
		ic.on.Store(true)
		if !st.handle(req, &h1Answer{c: c, br: br}) {
			return
		}
	}
}

// refuseHead answers a request head that httpcanon refused.
func (st *stream) refuseHead(c net.Conn, err error) {
	reason, ok := httpcanon.ReasonOf(err)
	if !ok {
		if errors.Is(err, os.ErrDeadlineExceeded) {
			st.end(wire.StatusTimedOut, ReasonHeaderTimeout)
		} else {
			st.end(wire.StatusReset, "stream ended inside a request head")
		}
		return
	}
	a := &h1Answer{c: c}
	_, _ = a.refuse(http.StatusBadRequest, refusedBody(string(reason)))
	st.end(wire.StatusRefused, string(reason))
}

func (st *stream) serveH2(tc *tls.Conn, conn httpcanon.Conn) {
	httpcanon.ServeHTTP2(tc, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		a := &h2Answer{w: w}
		// The run-wide cap comes first and never waits. A refusal
		// adds no exchange record: the counter counts it, and the
		// connection record keeps the reason once, so a flood of refused
		// streams writes no more records than one connection does.
		select {
		case st.s.h2Slots <- struct{}{}:
			defer func() { <-st.s.h2Slots }()
		default:
			st.s.h2Busy.Add(1)
			_, _ = a.refuse(http.StatusServiceUnavailable,
				"Aviary cannot take this request now: "+ReasonH2Busy+". Try again shortly.\n")
			st.end(wire.StatusRefused, ReasonH2Busy)
			return
		}
		req, err := httpcanon.FromHTTP2(r, conn)
		if err != nil {
			reason := "request refused"
			if rs, ok := httpcanon.ReasonOf(err); ok {
				reason = string(rs)
			}
			_, _ = a.refuse(http.StatusBadRequest, refusedBody(reason))
			st.end(wire.StatusRefused, reason)
			return
		}
		st.handle(req, a)
	}))
}
