package httpcanon

import (
	"bufio"
	"errors"
	"io"
	"strconv"
	"strings"

	"github.com/iRavenIO/aviary/gateway/internal/policy"
)

// Request is one request in canonical form. It is what the policy decides
// on and what WriteRequest sends to the next hop; nothing else of the
// original bytes passes.
type Request struct {
	// Proto is the protocol the guest spoke: "HTTP/1.1" or "HTTP/2.0".
	Proto string
	// Method is the method token, in capitals.
	Method string
	// Scheme is the scheme of the stream: "http" or "https".
	Scheme string
	// Host is the canonical host (policy.CanonicalHost). An IPv6 address is
	// written without brackets.
	Host string
	// Port is the destination port.
	Port int
	// Target is the request target in origin form, a path and an optional
	// query, as the guest sent it after strict validation. It is what the
	// next hop receives. An absolute-form target is sent
	// in origin form.
	Target string
	// Path is the canonical path the policy matches (policy.CheckTarget).
	// An encoded slash stays in it as %2F.
	Path string
	// Query is the raw query after '?', not decoded. Empty when none.
	Query string
	// Header holds the end-to-end fields with lower-case names: no Host,
	// no framing field, no hop-by-hop field and none Connection named.
	Header Header
	// ContentLength is the body length, or UnknownLength for a chunked
	// body (or an HTTP/2 body with no content-length).
	ContentLength int64
	// BodyDeclared is true when the guest sent a Content-Length or a
	// Transfer-Encoding, so the writer keeps a "content-length: 0".
	BodyDeclared bool
	// ExpectContinue is true when the guest sent "Expect: 100-continue".
	// The field is not forwarded; the caller may answer 100 itself.
	ExpectContinue bool
	// WebSocket is set for a checked WebSocket upgrade request.
	WebSocket *WebSocketOffer
	// Body yields exactly the body bytes: decoded when chunked, and an
	// error with ReasonTruncated when the stream ends early. It must be
	// read to its end before the next request on the same reader.
	Body io.Reader
}

// Policy returns the request in the form policy.Decide takes.
func (r *Request) Policy() policy.Request {
	host := r.Host
	if strings.Contains(host, ":") {
		host = "[" + host + "]"
	}
	return policy.Request{
		Scheme:    r.Scheme,
		Host:      host,
		Port:      r.Port,
		Method:    r.Method,
		Path:      r.Target,
		BodyBytes: r.ContentLength,
		WebSocket: r.WebSocket != nil,
	}
}

// Authority is the Host value the next hop receives.
func (r *Request) Authority() string {
	return authority(r.Scheme, r.Host, r.Port)
}

// validMethod uses the method rule of the policy: one to MaxMethodBytes
// capital letters.
func validMethod(m string) bool {
	if m == "" || len(m) > MaxMethodBytes {
		return false
	}
	for i := 0; i < len(m); i++ {
		if m[i] < 'A' || m[i] > 'Z' {
			return false
		}
	}
	return true
}

// ReadRequest reads one HTTP/1.1 request. It returns io.EOF when the stream
// ends cleanly before a request starts. Any refusal is an *Error whose
// Status is 400; after a refusal the stream must be closed, since its
// framing can no longer be trusted.
func ReadRequest(br *bufio.Reader, c Conn) (*Request, error) {
	connHost, err := c.check()
	if err != nil {
		return nil, err
	}
	line, err := readLine(br, MaxRequestLineBytes)
	if errors.Is(err, errLineTooLong) {
		return nil, refuse(ReasonLineTooLong, "request line")
	}
	if err != nil {
		return nil, err
	}
	budget := MaxHeaderBlockBytes - len(line) - 2

	parts := strings.Split(string(line), " ")
	if len(parts) != 3 || parts[1] == "" {
		return nil, refuse(ReasonBadRequestLine, "")
	}
	method, target, version := parts[0], parts[1], parts[2]
	if !validMethod(method) {
		return nil, refuse(ReasonBadMethod, "")
	}
	if method == "CONNECT" {
		return nil, refuse(ReasonConnect, "")
	}
	// HTTP/1.0 is not handled. Only HTTP/1.1 is read: every client in
	// scope speaks it, and 1.0 has other connection rules.
	if version != "HTTP/1.1" {
		return nil, refuse(ReasonBadVersion, "")
	}
	absolute := false
	if !strings.HasPrefix(target, "/") {
		target, err = absoluteTarget(target, c, connHost)
		if err != nil {
			return nil, err
		}
		absolute = true
	}

	h, err := readHeader(br, budget)
	if err != nil {
		return nil, err
	}

	req := &Request{
		Proto:  "HTTP/1.1",
		Method: method,
		Scheme: c.Scheme,
		Host:   connHost,
		Port:   c.Port,
	}
	if err := req.setTarget(target); err != nil {
		return nil, err
	}

	hosts := h.Values("host")
	switch {
	case len(hosts) == 0:
		return nil, refuse(ReasonNoHost, "")
	case len(hosts) > 1:
		return nil, refuse(ReasonMultipleHost, "")
	}
	mismatch := ReasonHostMismatch
	if absolute {
		// The absolute-form authority already equals the server name, so
		// a Host that differs differs from the target too.
		mismatch = ReasonAbsoluteMismatch
	}
	if err := matchAuthority(hosts[0], c, connHost, mismatch); err != nil {
		return nil, err
	}

	if err := req.setFraming(h, br); err != nil {
		return nil, err
	}
	if err := req.setExpect(h.Values("expect")); err != nil {
		return nil, err
	}
	if err := req.setUpgrade(h); err != nil {
		return nil, err
	}
	extra := map[string]bool{}
	if req.WebSocket != nil {
		for _, n := range webSocketOfferFields {
			extra[n] = true
		}
	}
	req.Header = endToEnd(h, extra)
	return req, nil
}

// absoluteTarget checks an absolute-form target against the stream and
// returns it in origin form. Asterisk and authority form are refused.
func absoluteTarget(target string, c Conn, connHost string) (string, error) {
	i := strings.Index(target, "://")
	if i <= 0 {
		return "", refuse(ReasonBadTarget, "")
	}
	scheme := strings.ToLower(target[:i])
	if scheme != "http" && scheme != "https" {
		return "", refuse(ReasonBadTarget, "scheme")
	}
	rest := target[i+3:]
	end := strings.IndexAny(rest, "/?#")
	if end < 0 {
		end = len(rest)
	}
	auth, origin := rest[:end], rest[end:]
	if strings.ContainsRune(auth, '@') {
		return "", refuse(ReasonAbsoluteMismatch, "user information")
	}
	if scheme != c.Scheme {
		return "", refuse(ReasonAbsoluteMismatch, "scheme")
	}
	if err := matchAuthority(auth, c, connHost, ReasonAbsoluteMismatch); err != nil {
		return "", err
	}
	if origin == "" {
		origin = "/"
	} else if origin[0] == '?' {
		origin = "/" + origin
	}
	return origin, nil
}

// setTarget checks an origin-form target with the policy path rules. A path
// with an encoded slash passes here; policy.Decide judges both its readings.
func (r *Request) setTarget(target string) error {
	path, err := policy.CheckTarget(target)
	if err != nil {
		return refuse(ReasonBadPath, err.Error())
	}
	r.Target = target
	r.Path = path
	if i := strings.IndexByte(target, '?'); i >= 0 {
		r.Query = target[i+1:]
	}
	return nil
}

// parseContentLength reads one Content-Length value: one to 18 digits.
func parseContentLength(values []string) (int64, error) {
	if len(values) > 1 {
		return 0, refuse(ReasonRepeatedCL, "")
	}
	v := values[0]
	if strings.ContainsRune(v, ',') {
		return 0, refuse(ReasonRepeatedCL, "list")
	}
	if v == "" || len(v) > 18 {
		return 0, refuse(ReasonBadCL, "")
	}
	for i := 0; i < len(v); i++ {
		if v[i] < '0' || v[i] > '9' {
			return 0, refuse(ReasonBadCL, "")
		}
	}
	n, err := strconv.ParseInt(v, 10, 64)
	if err != nil {
		return 0, refuse(ReasonBadCL, "")
	}
	return n, nil
}

// checkChunked accepts exactly one Transfer-Encoding field whose value is
// exactly "chunked".
//
// Nothing else settles letter case or other codings. The strictest reading
// is taken: "Chunked", "chunked, identity", "gzip, chunked" and two fields
// are refused, since each is a known way to make two parsers disagree.
func checkChunked(values []string) error {
	if len(values) != 1 || values[0] != "chunked" {
		return refuse(ReasonBadTE, "")
	}
	return nil
}

func (r *Request) setFraming(h Header, br *bufio.Reader) error {
	cl := h.Values("content-length")
	te := h.Values("transfer-encoding")
	switch {
	case len(cl) > 0 && len(te) > 0:
		return refuse(ReasonCLAndTE, "")
	case len(te) > 0:
		if err := checkChunked(te); err != nil {
			return err
		}
		r.ContentLength = UnknownLength
		r.BodyDeclared = true
		r.Body = NewChunkedReader(br, NoLimit)
	case len(cl) > 0:
		n, err := parseContentLength(cl)
		if err != nil {
			return err
		}
		r.ContentLength = n
		r.BodyDeclared = true
		r.Body = &exactReader{r: br, left: n}
	default:
		r.Body = &exactReader{r: br}
	}
	return nil
}

func (r *Request) setExpect(values []string) error {
	switch {
	case len(values) == 0:
		return nil
	case len(values) == 1 && strings.EqualFold(values[0], "100-continue"):
		r.ExpectContinue = true
		return nil
	}
	return refuse(ReasonBadExpect, "")
}

// exactReader yields exactly left bytes and reports a stream that ends
// early as ReasonTruncated.
type exactReader struct {
	r    io.Reader
	left int64
}

func (e *exactReader) Read(p []byte) (int, error) {
	if e.left <= 0 {
		return 0, io.EOF
	}
	if int64(len(p)) > e.left {
		p = p[:e.left]
	}
	n, err := e.r.Read(p)
	e.left -= int64(n)
	if errors.Is(err, io.EOF) && e.left > 0 {
		return n, refuse(ReasonTruncated, "inside the body")
	}
	if err != nil && !errors.Is(err, io.EOF) {
		return n, err
	}
	if e.left == 0 {
		return n, io.EOF
	}
	return n, nil
}
