package standin

import (
	"bufio"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"fmt"
	"io"
	"log/slog"
	"math/big"
	"net"
	"net/http"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/netcheck"
)

// The model gateway at GatewayAddress takes a call only with the key, the id of a run and the ceiling GatewayCeiling.
const (
	GatewayHost    = "models.example.com"
	GatewayAddress = "https://" + GatewayHost + "/huginn"
	GatewayCeiling = "500"
)

// Hosts are the names the stand-in has a certificate for. A dial for any
// other name ends in a failed handshake.
var Hosts = []string{"api.anthropic.com", "api.openai.com", "chatgpt.com", GatewayHost}

// Server is the stand-in and the upstream side of the injector that uses it:
// the dial, the resolver and the certificate roots.
type Server struct {
	// Roots holds only the certificate of this process's stand-in.
	Roots *x509.CertPool
	conns chan net.Conn
	log   *slog.Logger
	der   []byte
}

// New makes a certificate that lives in memory only and starts the server.
func New(log *slog.Logger) (*Server, error) { return with(log, nil) }

// Provider serves the stand-in on l as a proxy for CONNECT does, for a program on another machine than the gateway. signIns gives
// what it accepts now in the place of the key. certificate gets the certificate, which that program has to trust.
func Provider(log *slog.Logger, l net.Listener, signIns func() []string, certificate io.Writer) error {
	s, err := with(log, signIns)
	if err != nil {
		return err
	}
	if err := pem.Encode(certificate, &pem.Block{Type: "CERTIFICATE", Bytes: s.der}); err != nil {
		return err
	}
	for {
		c, err := l.Accept()
		if err != nil {
			return err
		}
		go func() {
			r, err := http.ReadRequest(bufio.NewReader(c))
			if err != nil || r.Method != http.MethodConnect || !slices.Contains(Hosts, strings.TrimSuffix(r.Host, ":443")) {
				_, _ = io.WriteString(c, "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
				_ = c.Close()
				return
			}
			if _, err := io.WriteString(c, "HTTP/1.1 200 OK\r\n\r\n"); err != nil {
				_ = c.Close()
				return
			}
			s.conns <- c
		}()
	}
}

func with(log *slog.Logger, signIns func() []string) (*Server, error) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, err
	}
	now := time.Now()
	template := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "Aviary stand-in model"},
		NotBefore: now.Add(-time.Hour), NotAfter: now.Add(24 * time.Hour),
		DNSNames: Hosts, KeyUsage: x509.KeyUsageDigitalSignature | x509.KeyUsageCertSign,
		ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		IsCA:        true, BasicConstraintsValid: true,
	}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		return nil, err
	}
	leaf, err := x509.ParseCertificate(der)
	if err != nil {
		return nil, err
	}
	s := &Server{Roots: x509.NewCertPool(), der: der, conns: make(chan net.Conn), log: log}
	s.Roots.AddCert(leaf)
	web := &http.Server{Handler: handler(log, signIns), ReadHeaderTimeout: 30 * time.Second}
	config := &tls.Config{MinVersion: tls.VersionTLS12, NextProtos: []string{"http/1.1"},
		Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: key}},
		GetConfigForClient: func(hello *tls.ClientHelloInfo) (*tls.Config, error) {
			log.Info("stand-in", "asked", "tls", "host", hello.ServerName)
			return nil, nil
		}}
	go func() {
		err := web.Serve(tls.NewListener(&listener{conns: s.conns}, config))
		log.Error("stand-in ended", "reason", fmt.Sprint(err))
	}()
	return s, nil
}

// Dial returns a connection to the stand-in, whatever the address is.
func (s *Server) Dial(ctx context.Context, _ *netcheck.Guard, _, address string) (net.Conn, error) {
	s.log.Info("stand-in", "asked", "dial", "host", address)
	client, server := pair()
	select {
	case s.conns <- server:
		return client, nil
	case <-ctx.Done():
		_ = client.Close()
		_ = server.Close()
		return nil, ctx.Err()
	}
}

// LookupNetIP answers every name with one public address, which is never
// dialled. The network's resolver is not asked.
func (s *Server) LookupNetIP(_ context.Context, network, host string) ([]netip.Addr, error) {
	s.log.Info("stand-in", "asked", "lookup", "host", host)
	if network == "ip6" {
		return nil, &net.DNSError{Err: "no such host", Name: host, IsNotFound: true}
	}
	return []netip.Addr{netip.AddrFrom4([4]byte{1, 1, 1, 1})}, nil
}

// pair is a connected pair in memory. In a pod the injector may make no sockets of its own (internal/confine), so
// this is no socket pair.
func pair() (client, server net.Conn) {
	a, b := net.Pipe()
	return newQueued(a), newQueued(b)
}

// queued is one end of a net.Pipe whose Write does not wait for a reader. Without that both sides of a TLS connection
// can wait for each other. A test's few requests need no limit of the queue.
type queued struct {
	net.Conn
	mu     sync.Mutex
	more   *sync.Cond
	queue  []byte
	closed bool
	err    error
}

func newQueued(c net.Conn) *queued {
	q := &queued{Conn: c}
	q.more = sync.NewCond(&q.mu)
	go q.send()
	return q
}

// send writes the queue to the pipe. After Close it still sends what is left, for a while.
func (q *queued) send() {
	defer func() { _ = q.Conn.Close() }()
	for {
		q.mu.Lock()
		for len(q.queue) == 0 && !q.closed {
			q.more.Wait()
		}
		next := q.queue
		q.queue = nil
		q.mu.Unlock()
		if len(next) == 0 {
			return
		}
		if _, err := q.Conn.Write(next); err != nil {
			q.mu.Lock()
			q.err = err
			q.mu.Unlock()
			return
		}
	}
}

func (q *queued) Write(b []byte) (int, error) {
	q.mu.Lock()
	defer q.mu.Unlock()
	switch {
	case q.closed:
		return 0, net.ErrClosed
	case q.err != nil:
		return 0, q.err
	}
	q.queue = append(q.queue, b...)
	q.more.Signal()
	return len(b), nil
}

// Close ends reading at once and writing when the queue is empty, or after a second.
func (q *queued) Close() error {
	q.mu.Lock()
	defer q.mu.Unlock()
	if !q.closed {
		q.closed = true
		q.more.Signal()
		now := time.Now()
		_ = q.Conn.SetReadDeadline(now)
		_ = q.Conn.SetWriteDeadline(now.Add(time.Second))
	}
	return nil
}

// SetDeadline is for reading only: a write never waits.
func (q *queued) SetDeadline(t time.Time) error { return q.SetReadDeadline(t) }

func (q *queued) SetReadDeadline(t time.Time) error {
	q.mu.Lock()
	defer q.mu.Unlock()
	if q.closed {
		return net.ErrClosed
	}
	return q.Conn.SetReadDeadline(t)
}

func (q *queued) SetWriteDeadline(time.Time) error { return nil }

// listener hands the server ends of the pairs to the HTTP server.
type listener struct {
	conns chan net.Conn
	once  sync.Once
}

func (l *listener) Accept() (net.Conn, error) {
	c, ok := <-l.conns
	if !ok {
		return nil, net.ErrClosed
	}
	return c, nil
}

func (l *listener) Close() error { l.once.Do(func() { close(l.conns) }); return nil }

func (l *listener) Addr() net.Addr { return &net.UnixAddr{Name: "stand-in", Net: "unix"} }
