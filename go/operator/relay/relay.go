// Package relay is the one way from outside to a keeper or to the core. It passes bytes and reads none.
//
// A client comes through the proxy of the Kubernetes API, which speaks HTTP. So it asks for an upgrade, and
// from then on both directions carry the client's own TLS session. The relay holds no key, has no right in
// the cluster, and cannot know who calls: the other end asks for a key and closes to whoever has none.
package relay

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"regexp"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// Protocol is the name in the Upgrade header.
const Protocol = "aviary-session/1"

var runForm = regexp.MustCompile(`^aviary-run-[0-9a-f]{32}$`)

// Relay answers `GET /runs/<namespace of the run>` and `GET /core`.
type Relay struct {
	// System is the namespace of the core.
	System string
	// From are the addresses of the API server. A request from elsewhere is refused; without any, all are.
	From []netip.Prefix
	// Most is how many connections there may be at once. MostEach is the same for one target, and MostClient
	// for one address of a client, as the API server saw it.
	Most, MostEach, MostClient int
	// Handshake is how long both ends have to send their first bytes. Silence is how long a connection may
	// have no traffic at all. A session sends a ping when it is quiet for a minute, so a terminal that nobody
	// uses lives on. Zero is the usual time.
	Handshake, Silence time.Duration
	// Dial opens a connection. Nil is the usual one.
	Dial func(ctx context.Context, network, address string) (net.Conn, error)

	mu   sync.Mutex
	all  int
	each map[string]int // targets and clients
}

const (
	dialLimit   = 10 * time.Second
	writeLimit  = 2 * time.Minute
	handshake   = 15 * time.Second
	silence     = 5 * time.Minute
	sessionPort = "8443"
)

// target gives the address for a path. Only names in the form of a run's namespace are taken, so the relay
// leads to no other service.
func (r *Relay) target(path string) (string, bool) {
	if path == "/core" {
		return net.JoinHostPort("core."+r.System+".svc", sessionPort), true
	}
	run, ok := strings.CutPrefix(path, "/runs/")
	if !ok || !runForm.MatchString(run) {
		return "", false
	}
	return net.JoinHostPort("keeper."+run+".svc", sessionPort), true
}

func (r *Relay) enter(target, client string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.all >= r.Most || r.each[target] >= r.MostEach || r.each[client] >= r.MostClient {
		return false
	}
	if r.each == nil {
		r.each = map[string]int{}
	}
	r.all++
	r.each[target]++
	r.each[client]++
	return true
}

func (r *Relay) leave(target, client string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.all--
	for _, k := range []string{target, client} {
		if r.each[k]--; r.each[k] == 0 {
			delete(r.each, k)
		}
	}
}

// client gives the address of whoever stands behind the API server. The API server adds it as the last
// one to X-Forwarded-For; what stands before it is the word of the client. False is a request that did not
// come from the API server.
func (r *Relay) client(req *http.Request) (string, bool) {
	peer, err := netip.ParseAddrPort(req.RemoteAddr)
	if err != nil {
		return "", false
	}
	from := peer.Addr().Unmap()
	if !slices.ContainsFunc(r.From, func(p netip.Prefix) bool { return p.Contains(from) }) {
		return "", false
	}
	if all := req.Header.Values("X-Forwarded-For"); len(all) > 0 {
		last := all[len(all)-1]
		if ip, err := netip.ParseAddr(strings.TrimSpace(last[strings.LastIndex(last, ",")+1:])); err == nil {
			from = ip.Unmap()
		}
	}
	return "client " + from.String(), true
}

func (r *Relay) ServeHTTP(w http.ResponseWriter, req *http.Request) {
	client, known := r.client(req)
	target, ok := r.target(req.URL.Path)
	switch {
	case !known:
		http.Error(w, "only the API server comes here", http.StatusForbidden)
		return
	case !ok:
		http.Error(w, "not found", http.StatusNotFound)
		return
	case req.Method != http.MethodGet || !strings.EqualFold(req.Header.Get("Upgrade"), Protocol) ||
		!hasToken(req.Header.Values("Connection"), "upgrade"):
		w.Header().Set("Upgrade", Protocol)
		http.Error(w, "this address needs an upgrade to "+Protocol, http.StatusUpgradeRequired)
		return
	case req.ContentLength != 0:
		http.Error(w, "no body here", http.StatusBadRequest)
		return
	case !r.enter(target, client):
		http.Error(w, "too many connections", http.StatusServiceUnavailable)
		return
	}
	defer r.leave(target, client)

	ctx, cancel := context.WithTimeout(req.Context(), dialLimit)
	defer cancel()
	dial := r.Dial
	if dial == nil {
		dial = (&net.Dialer{KeepAlive: 30 * time.Second}).DialContext
	}
	far, err := dial(ctx, "tcp", target)
	if err != nil {
		// The same words for a run that never was and for one that does not answer.
		http.Error(w, "nobody answers there", http.StatusBadGateway)
		return
	}
	defer far.Close()
	near, buffered, err := http.NewResponseController(w).Hijack()
	if err != nil {
		http.Error(w, "no upgrade on this connection", http.StatusInternalServerError)
		return
	}
	defer near.Close()
	// The server's deadlines were for the request. A terminal may be quiet for hours.
	if near.SetDeadline(time.Time{}) != nil {
		return
	}
	answer := "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: " + Protocol + "\r\n\r\n"
	if _, err := io.WriteString(near, answer); err != nil {
		return
	}
	l := &line{near: near, far: far}
	l.last.Store(time.Now().UnixNano())
	done := make(chan struct{})
	defer close(done)
	go l.watch(orElse(r.Handshake, handshake), orElse(r.Silence, silence), done)
	var both sync.WaitGroup
	both.Go(func() { l.pass(far, buffered, &l.fromNear) })
	both.Go(func() { l.pass(near, far, &l.fromFar) })
	both.Wait()
}

func orElse(d, usual time.Duration) time.Duration {
	if d == 0 {
		return usual
	}
	return d
}

// line is one connection in both directions.
type line struct {
	near, far         net.Conn
	last              atomic.Int64
	fromNear, fromFar atomic.Bool
}

func (l *line) cut() {
	_ = l.near.Close()
	_ = l.far.Close()
}

// watch cuts a line on which not both ends spoke in time, and one that became silent.
func (l *line) watch(first, quiet time.Duration, done <-chan struct{}) {
	wait := time.NewTimer(first)
	defer wait.Stop()
	for {
		select {
		case <-done:
			return
		case <-wait.C:
		}
		left := quiet - time.Since(time.Unix(0, l.last.Load()))
		if !l.fromNear.Load() || !l.fromFar.Load() || left <= 0 {
			l.cut()
			return
		}
		wait.Reset(left)
	}
}

// pass copies one direction until its end and hands the end on. An error ends both directions. A reader
// that takes nothing for some time is an error too: it would hold the memory and the place of others.
func (l *line) pass(to net.Conn, source io.Reader, spoke *atomic.Bool) {
	_, err := io.Copy(patient{l, to, spoke}, source)
	half, ok := to.(interface{ CloseWrite() error })
	if err != nil || !ok || half.CloseWrite() != nil {
		l.cut()
	}
}

// patient has only Write, so io.Copy cannot go around the limit.
type patient struct {
	line  *line
	to    net.Conn
	spoke *atomic.Bool
}

func (p patient) Write(b []byte) (int, error) {
	p.spoke.Store(true)
	p.line.last.Store(time.Now().UnixNano())
	if err := p.to.SetWriteDeadline(time.Now().Add(writeLimit)); err != nil {
		return 0, err
	}
	return p.to.Write(b)
}

func hasToken(values []string, want string) bool {
	for _, v := range values {
		for t := range strings.SplitSeq(v, ",") {
			if strings.EqualFold(strings.TrimSpace(t), want) {
				return true
			}
		}
	}
	return false
}

// Serve answers on a listener until the context ends. Open sessions go on until the program ends.
func (r *Relay) Serve(ctx context.Context, l net.Listener) error {
	server := &http.Server{
		Handler:           r,
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       30 * time.Second,
		MaxHeaderBytes:    16 << 10,
	}
	stop := context.AfterFunc(ctx, func() { _ = server.Close() })
	defer stop()
	err := server.Serve(l)
	if errors.Is(err, http.ErrServerClosed) {
		return nil
	}
	return err
}
