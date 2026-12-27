package runapi

import (
	"bufio"
	"context"
	"errors"
	"log/slog"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/core/cluster"
	"github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/run"
)

// The live calls need the machine, so the keeper of the run answers them. The core has checked who calls, and goes on
// looking at his access while the call lasts. It writes nothing of what passes, neither to its store nor to its log.

const (
	// dialTime is how long the connection to a keeper may take.
	dialTime = 15 * time.Second
	// answerTime is how long a keeper may take to begin its answer, from when it has the whole request.
	answerTime = 2 * time.Minute
)

// What goes on of a request and of an answer. The rest stays here, also a header that would name another caller.
var (
	requestHeaders  = []string{"Accept", "Content-Type", "Idempotency-Key", "Sec-Websocket-Key", "Sec-Websocket-Protocol", "Sec-Websocket-Version"}
	responseHeaders = []string{"Content-Type", "Content-Length", "Content-Disposition", "Retry-After", "Sec-Websocket-Accept", "Sec-Websocket-Protocol"}
)

// keeper finds the keeper that the operator has named for the run now.
func (c *call) keeper(ctx context.Context) (cluster.Run, error) {
	listing, err := c.Directory.Runs(ctx)
	if err != nil {
		return cluster.Run{}, refuse(run.Unavailable, "Nobody can tell now which keeper the run has.", nil)
	}
	one, there := listing.Runs[c.run]
	if !there || one.KeeperKey == "" || one.KeeperAddress == "" {
		return cluster.Run{}, refuse(run.Unavailable, "The run has no keeper now that can be asked.", nil)
	}
	return one, nil
}

// stop goes to the keeper. A run that is over is stopped already: the answer is the run, as for the second stop of a
// running one (openapi, stopRun).
func (c *call) stop() error {
	if c.known.Row.State != "" || c.access.Ended {
		return c.getRun()
	}
	return c.live()
}

func (c *call) live() error {
	if c.known.Row.State != "" || c.access.Ended {
		return refuse(run.WrongState, "The run has ended.", map[string]any{"state": c.known.Row.State})
	}
	if c.Dial == nil {
		return refuse(run.NotOffered, "This core reaches no keeper.", map[string]any{"member": "live", "reason": "It was started without."})
	}
	upgrade := c.r.Header.Get("Upgrade")
	if upgrade != "" && (!strings.EqualFold(upgrade, "websocket") || c.r.Method != http.MethodGet) {
		return refuse(run.InvalidRequest, "The connection can become a WebSocket and nothing else.", nil)
	}
	enter := c.enter
	// A stop or an extension is answered at once. It takes none of the places of the calls that last, so that a run
	// whose places are all taken can still be stopped.
	if c.r.Method == http.MethodPost && (strings.HasSuffix(c.r.URL.Path, "/stop") || strings.HasSuffix(c.r.URL.Path, "/extend")) {
		enter = c.brief
	}
	leave, err := enter(c.run, c.access.By)
	if err != nil {
		return err
	}
	defer leave()
	to, err := c.keeper(c.r.Context())
	if err != nil {
		return err
	}
	ctx, cancel := context.WithCancel(c.r.Context())
	defer cancel()
	w := &patient{ResponseWriter: c.w, call: c}
	watching := make(chan struct{})
	go func() {
		defer close(watching)
		c.watch(ctx, to)
		cancel()
		w.cut()
	}()
	defer func() {
		cancel()
		<-watching
	}()
	failed := error(nil)
	transport := &http.Transport{
		DisableKeepAlives: true, DisableCompression: true, ResponseHeaderTimeout: answerTime, MaxResponseHeaderBytes: 16 << 10,
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			ctx, cancel := context.WithTimeout(ctx, dialTime)
			defer cancel()
			return c.Dial(ctx, to.KeeperAddress, to.KeeperKey)
		},
	}
	defer transport.CloseIdleConnections()
	proxy := httputil.ReverseProxy{
		Transport: transport, FlushInterval: -1, ErrorLog: slog.NewLogLogger(slog.DiscardHandler, slog.LevelDebug),
		Rewrite: func(p *httputil.ProxyRequest) {
			// The session is under the connection, so the library must not begin another one.
			p.Out.URL = &url.URL{Scheme: "http", Host: "keeper", Path: p.In.URL.Path, RawPath: p.In.URL.RawPath, RawQuery: p.In.URL.RawQuery}
			p.Out.Host = "keeper"
			header := http.Header{}
			pass(header, p.In.Header, requestHeaders)
			if upgrade != "" {
				header.Set("Connection", "Upgrade")
				header.Set("Upgrade", "websocket")
			}
			header.Set("User-Agent", "") // or the library writes one
			header.Set(session.ActorHeader, session.ActorText(c.access.Actor()))
			header.Set(session.RequestHeader, c.name)
			p.Out.Header = header
		},
		ModifyResponse: func(r *http.Response) error {
			if r.StatusCode >= 300 && r.StatusCode < 400 {
				return errors.New("runapi: a keeper sends nobody elsewhere")
			}
			header := http.Header{}
			pass(header, r.Header, responseHeaders)
			if r.StatusCode == http.StatusSwitchingProtocols {
				header.Set("Connection", "Upgrade")
				header.Set("Upgrade", r.Header.Get("Upgrade"))
			}
			r.Header, r.Trailer = header, nil
			return nil
		},
		// Written by whoever called live, in the one form of an error.
		ErrorHandler: func(_ http.ResponseWriter, _ *http.Request, err error) { failed = err },
	}
	r := c.r.WithContext(ctx)
	r.Body = &slowBody{call: c}
	proxy.ServeHTTP(w, r)
	if failed == nil || w.conn != nil {
		return nil
	}
	if err := c.allowed(); err != nil {
		return err
	}
	if c.Log != nil && c.r.Context().Err() == nil {
		c.Log.Warn("the keeper of a run did not answer", "request", c.name, "run", c.run, "error", errorKind(failed))
	}
	return refuse(run.Unavailable, "The keeper of the run does not answer now.", nil)
}

// errorKind says what went wrong and nothing that a keeper or a client wrote.
func errorKind(err error) string {
	var op *net.OpError
	switch {
	case errors.Is(err, session.ErrStranger):
		return "it has another key than the operator named"
	case errors.Is(err, context.DeadlineExceeded):
		return "it took too long"
	case errors.As(err, &op):
		return "no connection"
	}
	return "the connection ended"
}

func pass(to, from http.Header, names []string) {
	for _, name := range names {
		if values := from.Values(name); len(values) > 0 {
			to[http.CanonicalHeaderKey(name)] = values
		}
	}
}

// watch returns when the call must not go on: the access is over, another keeper has the run, or the core ends.
func (c *call) watch(ctx context.Context, to cluster.Run) {
	tick := time.NewTicker(or(c.Keep, keepEvery))
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-c.quit:
			return
		case <-tick.C:
		}
		if c.still() != nil {
			return
		}
		if now, err := c.keeper(ctx); err != nil || now.KeeperKey != to.KeeperKey {
			return
		}
	}
}

// patient gives a client some time for each piece of an answer, and no more. It is the connection too, after a change of
// the protocol, so that a call can be cut whose client takes nothing.
type patient struct {
	http.ResponseWriter
	call *call
	mu   sync.Mutex
	conn net.Conn
	over bool
}

func (p *patient) Unwrap() http.ResponseWriter { return p.ResponseWriter }

func (p *patient) Write(b []byte) (int, error) {
	p.call.patience()
	return p.ResponseWriter.Write(b)
}

// cut ends the connection of the client when it is no answer of HTTP any more. Otherwise the context does it.
func (p *patient) cut() {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.over = true
	if p.conn != nil {
		_ = p.conn.Close()
	}
}

// Hijack is part of [http.Hijacker].
func (p *patient) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	conn, both, err := http.NewResponseController(p.ResponseWriter).Hijack()
	if err != nil {
		return nil, nil, err
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	p.conn = &patientConn{Conn: conn, slow: or(p.call.Slow, slow)}
	if p.over {
		_ = conn.Close()
	}
	both.Writer.Reset(p.conn)
	return p.conn, both, nil
}

type patientConn struct {
	net.Conn
	slow time.Duration
}

func (c *patientConn) Write(b []byte) (int, error) {
	if err := c.SetWriteDeadline(time.Now().Add(c.slow)); err != nil {
		return 0, err
	}
	return c.Conn.Write(b)
}

// CloseWrite is called when the keeper has said all. The client then has some time to close too.
func (c *patientConn) CloseWrite() error {
	err := c.SetReadDeadline(time.Now().Add(c.slow))
	if half, ok := c.Conn.(interface{ CloseWrite() error }); ok {
		return errors.Join(err, half.CloseWrite())
	}
	return err
}
