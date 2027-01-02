package proxy

import (
	"bufio"
	"bytes"
	"errors"
	"io"
	"maps"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/iRavenIO/aviary/gateway/internal/anthropic"
	"github.com/iRavenIO/aviary/gateway/internal/httpcanon"
	"github.com/iRavenIO/aviary/gateway/internal/modelcheck"
	"github.com/iRavenIO/aviary/gateway/internal/policy"
	"github.com/iRavenIO/aviary/gateway/internal/streamread"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// answer writes the proxy's answer to one request, in HTTP/1.1 or HTTP/2.
type answer interface {
	// continue100 tells an HTTP/1.1 client that sent Expect: 100-continue
	// to send its body.
	continue100()
	// refuse writes a status and a plain text body. It returns the body
	// bytes written.
	refuse(status int, text string) (int64, error)
	// relay writes the upstream answer, streaming its body. It returns the
	// body bytes written.
	relay(resp *httpcanon.Response, inj net.Conn, injBR *bufio.Reader) (int64, error)
}

// blockedBody is the 403 body in the Aviary form: it names the host, says it is not allowed for this agent and asks
// the person to allow it in the app.
func blockedBody(host, why string) string {
	return "Aviary blocked this request: " + host + " is not allowed for this agent (" + why +
		"). To let it through, allow it in the Aviary app.\n"
}

// tooLongBody answers a model request whose body passes the limit. The limit
// may be the gateway's own, so it does not tell the person to allow the host.
func tooLongBody(host string, limit int64) string {
	return "Aviary blocked this request: the body for " + host + " is over the limit of " +
		strconv.FormatInt(limit, 10) + " bytes (" + string(policy.ReasonBodyTooLarge) + "). Send a smaller request.\n"
}

func refusedBody(reason string) string {
	return "Aviary refused this request: " + reason + ".\n"
}

func badGatewayBody(reason string) string {
	return "Aviary could not complete this request: " + reason + ".\n"
}

// errPlaceholder ends a body that carries a placeholder to a host whose rule
// names no credential.
var errPlaceholder = errors.New("proxy: placeholder in the body")

// exchange is one request in flight.
type exchange struct {
	st      *stream
	a       answer
	req     *httpcanon.Request
	d       policy.Decision
	rec     wire.Exchange
	started time.Time
	// bodyHeld is the body budget the buffered body holds.
	bodyHeld int64
	// tap copies the exchange to the capture and the decoder; nil when nothing is copied.
	tap *tap
	// folded is the folded body of a model request; its body is nil when
	// the request goes as it was sent.
	folded foldedBody
	// foldView is the thread view of a folded request, kept for its answer
	// after folded is released; nil when the request was not folded.
	foldView *anthropic.FoldView
}

// releaseBody gives the buffered body's budget back. It may run twice.
func (ex *exchange) releaseBody() {
	ex.folded = foldedBody{}
	if ex.bodyHeld > 0 {
		ex.st.s.bodies.release(ex.bodyHeld)
		ex.bodyHeld = 0
	}
}

// handle decides one request and answers it. It returns true when the
// stream may carry another HTTP/1.1 request.
func (st *stream) handle(req *httpcanon.Request, a answer) bool {
	s := st.s
	ex := &exchange{st: st, a: a, req: req, started: s.cfg.Now()}
	pr := req.Policy()
	defer st.track(&pr)()
	ex.d = policy.Decide(s.policy(), pr)
	host := ex.d.Host
	if host == "" {
		host = req.Host
	}
	ex.rec = wire.Exchange{
		ID: s.nextExchangeID(), ConnectionID: st.h.ID, Ts: ex.started.UnixMicro(),
		Method: req.Method, Host: host, Path: req.Path, RuleID: ex.d.RuleID,
		Decision: wire.DecisionAllowed,
	}
	if !ex.d.Allowed {
		ex.block(http.StatusForbidden, blockedBody(host, string(ex.d.Reason)), decisionText(ex.d))
		return false
	}
	return ex.forward()
}

// decisionText is the reason of a blocked exchange: the policy's reason and
// its detail, both fixed texts or canonical names.
func decisionText(d policy.Decision) string {
	if d.Detail == "" {
		return string(d.Reason)
	}
	return string(d.Reason) + ": " + d.Detail
}

// block answers with status and text, and records a blocked exchange.
func (ex *exchange) block(status int, text, why string) {
	n, _ := ex.a.refuse(status, text)
	ex.rec.Decision = wire.DecisionBlocked
	ex.rec.Reason = cleanReason(why)
	ex.rec.BytesDown = uint64(n)
	ex.finish()
}

// alert records a blocked misuse of a credential.
func (ex *exchange) alert(kind, slot, detail string) {
	if !recordableHost(ex.rec.Host) {
		return
	}
	ex.st.s.record(wire.Alert{
		Ts: ex.st.s.micros(), Kind: kind, Host: ex.rec.Host, Slot: slot,
		ConnectionID: ex.st.h.ID, ExchangeID: ex.rec.ID, Detail: detail,
	})
}

// finish writes the exchange record. A host the record check refuses
// (localhost and names under it) is not written as a host: the stream's
// record carries an empty host and the decision text.
func (ex *exchange) finish() {
	ex.rec.DurationMs = uint64(ex.st.s.cfg.Now().Sub(ex.started).Milliseconds())
	if !recordableHost(ex.rec.Host) {
		ex.st.mu.Lock()
		ex.st.hide = true
		if ex.st.rec.Reason == "" {
			ex.st.rec.Reason = cleanReason("request " + ex.rec.Decision + ": " + ex.rec.Reason)
		}
		ex.st.mu.Unlock()
		return
	}
	if tp := ex.tap; tp != nil {
		// Every capture record of the exchange goes out before its record.
		// The wait for them is off the traffic's path: the guest's answer,
		// its next request and the closing of its stream do not wait. The
		// stream's own record waits for this one (stream.finish).
		rec, st := ex.rec, ex.st
		wait := tp.finish() // queues the end now; never waits
		if !st.addPending() {
			// The stream is closed (a late HTTP/2 handler): write the record
			// at once and let the tap drop what is left.
			tp.abandoned.Store(true)
			st.s.record(rec)
			return
		}
		go func() {
			defer st.donePending()
			wait()
			st.s.record(rec)
		}()
		return
	}
	ex.st.s.record(ex.rec)
}

// recordableHost reports whether the record wire takes h as a host. The
// check is the wire's own, so the two never disagree.
func recordableHost(h string) bool {
	probe := wire.Exchange{
		ID: 1, ConnectionID: 1, Ts: 1, Method: "GET", Host: h, Path: "/", Decision: wire.DecisionAllowed,
	}
	return probe.Validate() == nil
}

// cleanReason keeps a reason inside the record limits.
func cleanReason(s string) string {
	b := make([]byte, 0, len(s))
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c < 0x20 || c == 0x7f || c >= 0x80 {
			c = '?'
		}
		b = append(b, c)
	}
	if len(b) > wire.MaxReasonBytes {
		b = b[:wire.MaxReasonBytes]
	}
	if !utf8.Valid(b) {
		return ""
	}
	return string(b)
}

// forward runs the checks of an allowed request and sends it to the
// injector.
func (ex *exchange) forward() bool {
	s, req, d := ex.st.s, ex.req, ex.d
	defer ex.releaseBody()
	// A body on a schema rule that the gateway cannot open is refused by
	// name before any byte of it is read: the check would read other bytes
	// than the server.
	coding := ""
	if d.Schema != "" {
		var err error
		if coding, err = bodyCoding(req.Header); err != nil {
			ex.block(http.StatusForbidden,
				cleanText("Aviary blocked this model API request: the content-encoding of its body cannot be checked ("+err.Error()+"). Send it with gzip, zstd or br, or uncompressed.")+"\n",
				"model API check: content-encoding not allowed: "+cleanText(err.Error()))
			return false
		}
	}
	if req.ExpectContinue && req.ContentLength != 0 {
		ex.a.continue100()
	}
	buffered := false
	if d.Schema != "" {
		if !ex.checkModelRequest(coding) {
			return false
		}
		buffered = true
	}
	if d.Credential == "" {
		if headOfRequestHasPlaceholder(req) {
			ex.placeholderMisuse()
			return false
		}
		if !buffered {
			req.Body = &placeholderGuard{r: req.Body}
		}
	}
	if !buffered && d.MaxRequestBytes != policy.NoLimit && req.ContentLength == httpcanon.UnknownLength {
		req.Body = &limitReader{r: req.Body, left: d.MaxRequestBytes}
	}
	if !ex.takeModelCall() {
		return false
	}
	if ex.tap = s.tap.begin(ex); ex.tap != nil {
		ex.rec.CaptureKey = ex.tap.key
		defer ex.tap.release()
		if req.WebSocket == nil {
			known := req.ContentLength
			if known == httpcanon.UnknownLength {
				known = -1
			}
			if ex.folded.body != nil {
				// The tee reads the body the agent sent; the
				// upstream gets the folded one below.
				_, _ = io.Copy(io.Discard, ex.tap.reader(bytes.NewReader(ex.folded.orig), partReqBody, known))
			} else {
				req.Body = ex.tap.reader(req.Body, partReqBody, known)
			}
		}
	}
	if ex.folded.body != nil {
		req.Body = bytes.NewReader(ex.folded.body)
		req.ContentLength = int64(len(ex.folded.body))
		req.BodyDeclared = true
	}
	ex.nameRun()
	up := &countReader{r: req.Body}
	req.Body = up

	inj, err := s.cfg.Injector.Open()
	if err != nil {
		// A stream that could not be made, for example when descriptors run
		// out, fails this request only. Any other
		// error means the channel to av-injector is lost.
		if errors.Is(err, ErrStreamUnavailable) {
			ex.answerUnavailable(ReasonNoStream)
			return false
		}
		ex.answerBadGateway(ReasonInjector)
		s.fatal(ErrInjectorLost)
		return false
	}
	if !s.track(inj) {
		_ = inj.Close()
		return false
	}
	defer func() {
		_ = inj.Close()
		s.untrack(inj)
	}()

	head, err := InjectorHeader{
		RunID: s.cfg.RunID, Scheme: req.Scheme, Host: req.Host, Port: req.Port,
		RuleID: d.RuleID, Slot: d.Credential,
	}.Marshal()
	if err == nil {
		_, err = inj.Write(head)
	}
	if err == nil {
		err = httpcanon.WriteRequest(inj, req)
	}
	// The buffered body is sent; drop every reference to it so its budget
	// is truly free while the answer runs.
	if buffered {
		up.r = bytes.NewReader(nil)
		req.Body = up
		ex.releaseBody()
	}
	ex.rec.BytesUp = uint64(up.n)
	if err != nil {
		ex.requestFailed(err)
		return false
	}

	injBR := bufio.NewReader(idleReader{c: inj, idle: IdleTimeout})
	resp, err := httpcanon.ReadResponse(injBR, req)
	if err != nil {
		reason := ReasonUpstream
		if r, ok := httpcanon.ReasonOf(err); ok {
			reason = ReasonUpstream + ": " + string(r)
		}
		ex.answerBadGateway(reason)
		return false
	}
	ex.rec.Status = resp.StatusCode
	ex.ceilingReached(resp)
	ex.foldAnswered(resp.StatusCode)
	if ex.tap != nil {
		ex.tap.response(resp)
	}
	n, err := ex.a.relay(resp, inj, injBR)
	ex.rec.BytesDown = uint64(n)
	if err != nil {
		ex.rec.Reason = "answer ended early"
	}
	ex.finish()
	return err == nil && resp.WebSocket == nil
}

// requestFailed handles an error while the request went to the injector.
func (ex *exchange) requestFailed(err error) {
	switch {
	case errors.Is(err, errPlaceholder):
		ex.placeholderMisuse()
	case errors.Is(err, errBodyTooLarge):
		ex.block(http.StatusForbidden, blockedBody(ex.rec.Host, string(policy.ReasonBodyTooLarge)),
			string(policy.ReasonBodyTooLarge))
	default:
		if r, ok := httpcanon.ReasonOf(err); ok {
			var he *httpcanon.Error
			if errors.As(err, &he) && !he.Upstream {
				ex.block(http.StatusBadRequest, refusedBody(string(r)), string(r))
				ex.st.end(wire.StatusRefused, string(r))
				return
			}
		}
		ex.answerBadGateway(ReasonInjector)
	}
}

func (ex *exchange) answerBadGateway(reason string) {
	n, _ := ex.a.refuse(http.StatusBadGateway, badGatewayBody(reason))
	ex.rec.Status = http.StatusBadGateway
	ex.rec.BytesDown = uint64(n)
	ex.rec.Reason = cleanReason(reason)
	ex.finish()
}

// answerUnavailable answers 503 for a lack this request may not meet again:
// no body budget in time, or no stream to av-injector.
func (ex *exchange) answerUnavailable(reason string) {
	n, _ := ex.a.refuse(http.StatusServiceUnavailable,
		"Aviary cannot take this request now: "+reason+". Try again shortly.\n")
	ex.rec.Status = http.StatusServiceUnavailable
	ex.rec.BytesDown = uint64(n)
	ex.rec.Reason = cleanReason(reason)
	ex.finish()
}

// encodedBody reports whether the request names a content-encoding other
// than identity. Every content-encoding field counts.
func encodedBody(h httpcanon.Header) bool {
	for _, f := range h {
		if !strings.EqualFold(f.Name, "content-encoding") {
			continue
		}
		v := strings.TrimSpace(f.Value)
		if v != "" && !strings.EqualFold(v, "identity") {
			return true
		}
	}
	return false
}

// bodyCoding returns the coding of a request body that the gateway can open.
func bodyCoding(h httpcanon.Header) (string, error) {
	var values []string
	for _, f := range h {
		if strings.EqualFold(f.Name, "content-encoding") {
			values = append(values, f.Value)
		}
	}
	return streamread.Coding(values)
}

func (ex *exchange) placeholderMisuse() {
	ex.block(http.StatusForbidden, blockedBody(ex.rec.Host, ReasonPlaceholder), ReasonPlaceholder)
	ex.alert(wire.AlertPlaceholderMisuse, "", "a placeholder was sent to a host whose rule names no credential")
}

// checkModelRequest buffers the body up to the rule's limit and runs the
// model API check. It returns false when it answered.
//
// A body with a coding is opened for the check alone: the server gets the bytes
// that were sent.
func (ex *exchange) checkModelRequest(coding string) bool {
	s, req, d := ex.st.s, ex.req, ex.d
	sc := s.cfg.Schemas.Schema(d.Schema)
	if sc == nil {
		ex.block(http.StatusForbidden, modelcheck.Result{Reason: modelcheck.ReasonUnknownSchema}.Message(),
			"model API check: "+string(modelcheck.ReasonUnknownSchema))
		return false
	}
	// Endpoints other than the schema's are denied on the model
	// API host.
	if _, path := d.ModelGateway.Call("", req.Path); sc.Method != req.Method || sc.Path != path {
		ex.block(http.StatusForbidden, "Aviary blocked this model API request: the endpoint has no request schema.\n",
			"model API check: endpoint has no request schema")
		return false
	}
	limit := d.MaxRequestBytes
	if limit < 0 || limit > modelcheck.MaxBodyBytes {
		limit = modelcheck.MaxBodyBytes
	}
	known := req.ContentLength
	if known == httpcanon.UnknownLength {
		known = -1
	}
	body, held, err := readBudgeted(req.Body, known, limit, s.bodies, s.cfg.BodyWait, 0)
	if errors.Is(err, errNoBudget) {
		ex.answerUnavailable(ReasonBodyBudget)
		ex.st.end(wire.StatusRefused, ReasonBodyBudget)
		return false
	}
	if errors.Is(err, errBodyTooLong) {
		ex.block(http.StatusForbidden, tooLongBody(ex.rec.Host, limit),
			string(policy.ReasonBodyTooLarge))
		return false
	}
	ex.bodyHeld = held
	if err != nil {
		ex.releaseBody()
		reason := "request body ended early"
		if r, ok := httpcanon.ReasonOf(err); ok {
			reason = string(r)
		}
		ex.block(http.StatusBadRequest, refusedBody(reason), reason)
		ex.st.end(wire.StatusRefused, reason)
		return false
	}
	checked, header := body, headerMap(req.Header)
	if coding != "" {
		opened, openedHeld, err := openBudgeted(coding, body, limit, s.bodies, s.cfg.BodyWait, held)
		switch {
		case errors.Is(err, errNoBudget):
			ex.releaseBody()
			ex.answerUnavailable(ReasonBodyBudget)
			ex.st.end(wire.StatusRefused, ReasonBodyBudget)
			return false
		case errors.Is(err, errBodyTooLong):
			ex.block(http.StatusForbidden, tooLongBody(ex.rec.Host, limit), string(policy.ReasonBodyTooLarge))
			return false
		case err != nil:
			ex.block(http.StatusForbidden,
				"Aviary blocked this model API request: its body has the content-encoding "+coding+", and "+err.Error()+".\n",
				"model API check: content-encoding "+coding+": "+err.Error())
			return false
		}
		ex.bodyHeld += openedHeld
		checked = opened
		maps.DeleteFunc(header, func(name string, _ []string) bool { return strings.EqualFold(name, "content-encoding") })
	}
	res := s.cfg.Schemas.Check(d.Schema, header,
		modelcheck.Credentials{PlaceholderPrefix: PlaceholderPrefix, HeaderNames: CredentialHeaders}, checked)
	if !res.Allowed {
		ex.block(http.StatusForbidden, cleanText(res.Message())+"\n", "model API check: "+cleanText(res.Message()))
		if res.Reason == modelcheck.ReasonForeignCredential {
			ex.alert(wire.AlertForeignCredential, d.Credential, "a credential other than the run's placeholder was sent to a model API")
		}
		return false
	}
	if d.Credential == "" && containsPlaceholder(checked) {
		ex.placeholderMisuse()
		return false
	}
	req.Body = bytes.NewReader(body)
	if req.ContentLength == httpcanon.UnknownLength {
		req.ContentLength = int64(len(body))
		req.BodyDeclared = true
	}
	// The fold is chosen now; forward swaps the body after the tee has
	// started with the original's length. A compressed body goes on as it came.
	if coding != "" {
		return true
	}
	if f, ok := ex.foldRequest(body); ok {
		ex.folded = f
		ex.foldView = &f.view
	}
	return true
}

// cleanText keeps printable ASCII only; a field name copied from the body
// may hold anything.
func cleanText(s string) string {
	b := []byte(s)
	for i, c := range b {
		if c < 0x20 || c >= 0x7f {
			b[i] = '?'
		}
	}
	return string(b)
}

func headerMap(h httpcanon.Header) map[string][]string {
	m := make(map[string][]string, len(h))
	for _, f := range h {
		m[f.Name] = append(m[f.Name], f.Value)
	}
	return m
}

// placeholderBytes is the prefix the guards look for, in lower case.
var placeholderBytes = []byte(PlaceholderPrefix)

func containsPlaceholder(b []byte) bool {
	return bytes.Contains(bytes.ToLower(b), placeholderBytes)
}

func containsPlaceholderText(s string) bool {
	if strings.Contains(strings.ToLower(s), PlaceholderPrefix) {
		return true
	}
	// A percent-encoded placeholder is the same placeholder.
	if u, err := url.QueryUnescape(s); err == nil && strings.Contains(strings.ToLower(u), PlaceholderPrefix) {
		return true
	}
	if u, err := url.PathUnescape(s); err == nil && strings.Contains(strings.ToLower(u), PlaceholderPrefix) {
		return true
	}
	return false
}

// headOfRequestHasPlaceholder looks for a placeholder in the target and in
// every header value.
func headOfRequestHasPlaceholder(req *httpcanon.Request) bool {
	if containsPlaceholderText(req.Target) {
		return true
	}
	for _, f := range req.Header {
		if containsPlaceholderText(f.Value) {
			return true
		}
	}
	return false
}

// placeholderGuard fails a streamed body as soon as a placeholder shows,
// before the read that would complete it is passed on, so a whole
// placeholder never reaches the injector.
type placeholderGuard struct {
	r    io.Reader
	tail []byte
}

func (g *placeholderGuard) Read(p []byte) (int, error) {
	n, err := g.r.Read(p)
	if n > 0 {
		window := append(append([]byte(nil), g.tail...), p[:n]...)
		if containsPlaceholder(window) {
			return 0, errPlaceholder
		}
		keep := len(placeholderBytes) - 1
		if len(window) > keep {
			window = window[len(window)-keep:]
		}
		g.tail = window
	}
	return n, err
}

// h1Answer answers on an HTTP/1.1 stream.
type h1Answer struct {
	c  net.Conn
	br *bufio.Reader
}

func (a *h1Answer) continue100() {
	_, _ = io.WriteString(a.c, "HTTP/1.1 100 Continue\r\n\r\n")
}

func (a *h1Answer) refuse(status int, text string) (int64, error) {
	resp := &httpcanon.Response{
		StatusCode: status, Status: http.StatusText(status),
		Header:        httpcanon.Header{{Name: "content-type", Value: "text/plain; charset=utf-8"}},
		ContentLength: int64(len(text)), Body: strings.NewReader(text),
	}
	if err := httpcanon.WriteResponse(a.c, resp); err != nil {
		return 0, err
	}
	return int64(len(text)), nil
}

func (a *h1Answer) relay(resp *httpcanon.Response, inj net.Conn, injBR *bufio.Reader) (int64, error) {
	body := &countReader{r: resp.Body}
	resp.Body = body
	if err := httpcanon.WriteResponse(a.c, resp); err != nil {
		return body.n, err
	}
	if resp.WebSocket == nil {
		return body.n, nil
	}
	// After 101 the stream carries WebSocket frames both ways.
	down := &countWriter{w: a.c}
	errc := make(chan error, 2)
	go func() {
		errc <- httpcanon.RelayFrames(inj, a.br, true, httpcanon.WebSocketMaxFramePayload, nil)
	}()
	go func() {
		errc <- httpcanon.RelayFrames(down, injBR, false, httpcanon.WebSocketMaxFramePayload, nil)
	}()
	err := <-errc
	_ = inj.Close()
	_ = a.c.SetReadDeadline(time.Now())
	<-errc
	if errors.Is(err, io.EOF) {
		err = nil
	}
	return down.n.Load(), err
}

// h2Answer answers on one HTTP/2 stream.
type h2Answer struct {
	w http.ResponseWriter
}

func (a *h2Answer) continue100() {}

func (a *h2Answer) refuse(status int, text string) (int64, error) {
	a.w.Header().Set("content-type", "text/plain; charset=utf-8")
	a.w.Header().Set("content-length", strconv.Itoa(len(text)))
	a.w.WriteHeader(status)
	n, err := io.WriteString(a.w, text)
	return int64(n), err
}

func (a *h2Answer) relay(resp *httpcanon.Response, _ net.Conn, _ *bufio.Reader) (int64, error) {
	h := a.w.Header()
	for _, f := range resp.Header {
		h.Add(f.Name, f.Value)
	}
	if !resp.NoBody && resp.ContentLength >= 0 {
		h.Set("content-length", strconv.FormatInt(resp.ContentLength, 10))
	}
	a.w.WriteHeader(resp.StatusCode)
	if resp.NoBody {
		return 0, nil
	}
	return httpcanon.StreamBody(h2Flusher{a.w}, resp.Body)
}

type h2Flusher struct{ w http.ResponseWriter }

func (f h2Flusher) Write(p []byte) (int, error) { return f.w.Write(p) }

func (f h2Flusher) Flush() error { return http.NewResponseController(f.w).Flush() }
