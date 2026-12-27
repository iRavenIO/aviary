package httpcanon

import (
	"crypto/tls"
	"io"
	"log"
	"net"
	"net/http"
	"sort"
	"strings"
	"sync"
)

// newHTTP2Server returns an HTTP/2-only server with the limits of this
// package. It is the HTTP/2 server of net/http, which golang.org/x/net/http2
// wraps from Go 1.27 on (its own Server type is deprecated there). Before
// any handler runs it refuses: upper-case header names, malformed or
// unknown pseudo-headers, connection-specific fields, and a header list
// over H2MaxHeaderListBytes.
func newHTTP2Server(handler http.Handler, c net.Conn) *http.Server {
	p := new(http.Protocols)
	if _, ok := c.(*tls.Conn); ok {
		p.SetHTTP2(true)
	} else {
		// A stream with no TLS speaks HTTP/2 with prior knowledge. av-proxy
		// never passes one (plain http streams go to ReadRequest); the
		// tests use it over in-memory pipes.
		p.SetUnencryptedHTTP2(true)
	}
	return &http.Server{
		Handler:        handler,
		Protocols:      p,
		MaxHeaderBytes: H2MaxHeaderListBytes,
		// Without this net/http answers "OPTIONS *" itself, so the request
		// would bypass FromHTTP2 and the record.
		DisableGeneralOptionsHandler: true,
		// IdleTimeout ends a connection with no open stream. The HTTP/2
		// server does not use ReadHeaderTimeout for its streams; net/http
		// uses it to bound a TLS handshake that has not yet run. A
		// connection with open streams and no frames is ended by the PING
		// timeouts below. A guest that answers PINGs but sends no data on
		// an open stream keeps the connection; it then holds one of the
		// guest's own connection slots and at most
		// H2MaxUploadBufferPerConnection of upload data.
		IdleTimeout:       H2IdleTimeout,
		ReadHeaderTimeout: H2ReadHeaderTimeout,
		HTTP2: &http.HTTP2Config{
			MaxConcurrentStreams:          H2MaxConcurrentStreams,
			MaxReadFrameSize:              H2MaxFrameBytes,
			MaxDecoderHeaderTableSize:     H2HeaderTableBytes,
			MaxEncoderHeaderTableSize:     H2HeaderTableBytes,
			MaxReceiveBufferPerStream:     H2MaxUploadBufferPerStream,
			MaxReceiveBufferPerConnection: H2MaxUploadBufferPerConnection,
			SendPingTimeout:               H2ReadIdleTimeout,
			PingTimeout:                   H2PingTimeout,
		},
		// The server's own log lines go nowhere; av-proxy records each
		// refusal itself.
		ErrorLog: log.New(io.Discard, "", 0),
	}
}

// ServeHTTP2 serves one HTTP/2 connection: a *tls.Conn whose ALPN chose
// "h2". Every stream reaches handler, which must call FromHTTP2 before it
// acts on the request. It returns when the connection has ended and the
// server has stopped.
func ServeHTTP2(c net.Conn, handler http.Handler) {
	ended := make(chan struct{})
	var once sync.Once
	srv := newHTTP2Server(handler, c)
	srv.ConnState = func(_ net.Conn, s http.ConnState) {
		if s == http.StateClosed || s == http.StateHijacked {
			once.Do(func() { close(ended) })
		}
	}
	l := &oneConnListener{conn: c, closed: make(chan struct{})}
	served := make(chan struct{})
	go func() {
		_ = srv.Serve(l)
		close(served)
	}()
	<-ended
	_ = srv.Close()
	<-served
}

// oneConnListener hands out one connection, then blocks until closed.
type oneConnListener struct {
	conn      net.Conn
	mu        sync.Mutex
	taken     bool
	closeOnce sync.Once
	closed    chan struct{}
}

func (l *oneConnListener) Accept() (net.Conn, error) {
	l.mu.Lock()
	if !l.taken {
		l.taken = true
		l.mu.Unlock()
		return l.conn, nil
	}
	l.mu.Unlock()
	<-l.closed
	return nil, net.ErrClosed
}

func (l *oneConnListener) Close() error {
	l.closeOnce.Do(func() { close(l.closed) })
	return nil
}

func (l *oneConnListener) Addr() net.Addr { return l.conn.LocalAddr() }

// h2ConnectionFields may not appear in HTTP/2 (RFC 9113, 8.2.2).
var h2ConnectionFields = []string{"Connection", "Keep-Alive", "Proxy-Connection", "Transfer-Encoding", "Upgrade"}

// FromHTTP2 maps one HTTP/2 stream to the canonical request, with the same
// rules as ReadRequest. The effective authority (:authority, or Host when
// :authority is absent) must equal the TLS name; a Host field must equal
// it; CONNECT, extended CONNECT included, is refused, so WebSocket over
// HTTP/2 is not relayed.
//
// The checks the HTTP/2 server already made are made again where the
// request still shows them, so this function holds on its own.
func FromHTTP2(r *http.Request, c Conn) (*Request, error) {
	connHost, err := c.check()
	if err != nil {
		return nil, err
	}
	if r.ProtoMajor != 2 {
		return nil, refuse(ReasonBadVersion, "")
	}
	if r.Method == "CONNECT" {
		return nil, refuse(ReasonConnect, "")
	}
	if !validMethod(r.Method) {
		return nil, refuse(ReasonBadMethod, "")
	}
	count := 0
	for k, vv := range r.Header {
		if strings.HasPrefix(k, ":") {
			return nil, refuse(ReasonH2Pseudo, "")
		}
		if !isToken(k) {
			return nil, refuse(ReasonBadHeaderName, "")
		}
		for _, v := range vv {
			if !validValue(v) {
				return nil, refuse(ReasonControlInValue, "")
			}
		}
		count += len(vv)
	}
	if count > MaxHeaderCount {
		return nil, refuse(ReasonTooManyHeaders, "")
	}
	for _, k := range h2ConnectionFields {
		if _, ok := r.Header[k]; ok {
			return nil, refuse(ReasonH2ConnectionHeader, "")
		}
	}
	if te, ok := r.Header["Te"]; ok && (len(te) != 1 || te[0] != "trailers") {
		return nil, refuse(ReasonH2ConnectionHeader, "te")
	}

	if r.Host == "" {
		return nil, refuse(ReasonNoHost, "")
	}
	if err := matchAuthority(r.Host, c, connHost, ReasonHostMismatch); err != nil {
		return nil, err
	}
	hosts := r.Header["Host"]
	if len(hosts) > 1 {
		return nil, refuse(ReasonMultipleHost, "")
	}
	if len(hosts) == 1 {
		if err := matchAuthority(hosts[0], c, connHost, ReasonHostMismatch); err != nil {
			return nil, err
		}
	}

	req := &Request{
		Proto:  "HTTP/2.0",
		Method: r.Method,
		Scheme: c.Scheme,
		Host:   connHost,
		Port:   c.Port,
		Body:   r.Body,
	}
	if !strings.HasPrefix(r.RequestURI, "/") {
		return nil, refuse(ReasonBadTarget, "")
	}
	if err := req.setTarget(r.RequestURI); err != nil {
		return nil, err
	}

	if cl, ok := r.Header["Content-Length"]; ok {
		n, err := parseContentLength(cl)
		if err != nil {
			return nil, err
		}
		req.ContentLength = n
		req.BodyDeclared = true
	} else if r.ContentLength == 0 || r.Body == nil || r.Body == http.NoBody {
		req.ContentLength = 0
	} else {
		req.ContentLength = UnknownLength
		req.BodyDeclared = true
	}
	if req.Body == nil {
		req.Body = eofReader{}
	}
	if err := req.setExpect(r.Header["Expect"]); err != nil {
		return nil, err
	}
	req.Header = h2Fields(r.Header)
	return req, nil
}

// h2Fields turns the stream's fields into end-to-end fields in a stable
// order. Cookie fields, which HTTP/2 may split, are joined with "; " (RFC
// 9113, 8.2.3).
func h2Fields(h http.Header) Header {
	keys := make([]string, 0, len(h))
	for k := range h {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	var out Header
	for _, k := range keys {
		name := strings.ToLower(k)
		if hopByHop[name] {
			continue
		}
		if name == "cookie" {
			out = append(out, Field{Name: name, Value: strings.Join(h[k], "; ")})
			continue
		}
		for _, v := range h[k] {
			out = append(out, Field{Name: name, Value: strings.Trim(v, " \t")})
		}
	}
	if out == nil {
		out = Header{}
	}
	return out
}
