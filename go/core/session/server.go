package session

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"log"
	"net"
	"net/http"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/core/runkey"
	"github.com/iRavenIO/aviary/go/record"
)

// life is how long one statement of the core about its key holds. Half of it later there is a new one.
const life = 12 * time.Hour

const (
	// perKey is how many connections one key may have at one time, so that one run cannot take the places of all.
	perKey = 16
	// idle is how long a connection may stand without a request. A keeper makes a new one in a moment.
	idle = time.Minute
)

// Prover shows everybody who connects that the key of this program is the core's.
type Prover struct {
	own      tls.Certificate
	public   []byte
	identity record.Value
	sender   string
	sign     func(runkey.CoreStatement) ([]byte, error)
	now      func() time.Time

	mu    sync.Mutex
	proof []byte
	until time.Time
}

// NewProver makes a key of TLS for a core. sign has the seal keys. now is the clock; nil: the one of the machine.
func NewProver(core runkey.Identity, sign func(runkey.CoreStatement) ([]byte, error), now func() time.Time) (*Prover, error) {
	if now == nil {
		now = time.Now
	}
	text, err := core.Bytes()
	if err != nil {
		return nil, err
	}
	identity, err := record.Parse(text, maxProof)
	if err != nil {
		return nil, err
	}
	own, err := NewKey()
	if err != nil {
		return nil, err
	}
	p := &Prover{own: own, public: publicOf(own.Leaf), identity: identity, sender: core.Sender, sign: sign, now: now}
	_, err = p.statement()
	return p, err
}

func (p *Prover) statement() ([]byte, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	made := p.now().Truncate(time.Microsecond)
	if made.Before(p.until) {
		return p.proof, nil
	}
	signed, err := p.sign(runkey.CoreStatement{Sender: p.sender, Made: made, Expires: made.Add(life), Public: p.public})
	if err != nil {
		return nil, err
	}
	statement, err := record.Parse(signed, maxProof)
	if err != nil {
		return nil, err
	}
	text, err := record.ObjectValue(record.Field("identity", p.identity), record.Field("statement", statement)).Canonical()
	if err != nil {
		return nil, err
	}
	p.proof, p.until = text, made.Add(life/2)
	return text, nil
}

// ErrStranger: nobody gave this key a right here.
var ErrStranger = errors.New("session: nobody knows this key")

// Server gives an HTTP server that lets in whoever has a key that knows accepts, and proves itself before
// anything else. known is asked once for a connection; what a key may do is for the handler to ask, with each
// request, since a right can end while a connection lives. Serve it with ServeTLS and two empty names.
func (p *Prover) Server(handler http.Handler, known func(ctx context.Context, pin string) bool, errorLog *log.Logger) *http.Server {
	all := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != pathProof || r.Method != http.MethodGet {
			handler.ServeHTTP(w, r)
			return
		}
		text, err := p.statement()
		if err != nil {
			http.Error(w, "the core cannot prove itself now", http.StatusServiceUnavailable)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(text)
	})
	// Without a limit of its own the question could hold a handshake that the client has left.
	check := func(cert *x509.Certificate) error {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		if !known(ctx, PinOf(cert)) {
			return ErrStranger
		}
		return nil
	}
	places := &places{of: map[net.Conn]string{}, count: map[string]int{}}
	settings := config(p.own, check)
	settings.GetConfigForClient = func(hello *tls.ClientHelloInfo) (*tls.Config, error) {
		return config(p.own, func(cert *x509.Certificate) error {
			if err := check(cert); err != nil {
				return err
			}
			return places.take(hello.Conn, PinOf(cert))
		}), nil
	}
	return &http.Server{Handler: all, TLSConfig: settings, ErrorLog: errorLog, ConnState: places.watch,
		TLSNextProto:      map[string]func(*http.Server, *tls.Conn, http.Handler){},
		ReadHeaderTimeout: 10 * time.Second, IdleTimeout: idle, MaxHeaderBytes: 16 << 10}
}

// ErrMany: this key has all the connections that it may have.
var ErrMany = errors.New("session: too many connections with one key")

// places counts the connections of each key, from the handshake to their end.
type places struct {
	mu    sync.Mutex
	of    map[net.Conn]string
	count map[string]int
}

func (p *places) take(c net.Conn, pin string) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.count[pin] >= perKey {
		return ErrMany
	}
	p.count[pin]++
	p.of[c] = pin
	return nil
}

// watch hears of every end of a connection, also of one whose handshake failed.
func (p *places) watch(c net.Conn, state http.ConnState) {
	if state != http.StateClosed && state != http.StateHijacked {
		return
	}
	if secure, is := c.(*tls.Conn); is {
		c = secure.NetConn()
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	pin, there := p.of[c]
	if !there {
		return
	}
	delete(p.of, c)
	if p.count[pin]--; p.count[pin] == 0 {
		delete(p.count, pin)
	}
}

// Limit gives a listener that has at most n connections at one time. The next one waits.
func Limit(l net.Listener, n int) net.Listener {
	return &limited{Listener: l, places: make(chan struct{}, n), closed: make(chan struct{})}
}

type limited struct {
	net.Listener
	places chan struct{}
	once   sync.Once
	closed chan struct{}
}

func (l *limited) Accept() (net.Conn, error) {
	select {
	case l.places <- struct{}{}:
	case <-l.closed:
		return nil, net.ErrClosed
	}
	c, err := l.Listener.Accept()
	if err != nil {
		<-l.places
		return nil, err
	}
	return &counted{Conn: c, leave: sync.OnceFunc(func() { <-l.places })}, nil
}

func (l *limited) Close() error {
	l.once.Do(func() { close(l.closed) })
	return l.Listener.Close()
}

type counted struct {
	net.Conn
	leave func()
}

func (c *counted) Close() error {
	defer c.leave()
	return c.Conn.Close()
}
