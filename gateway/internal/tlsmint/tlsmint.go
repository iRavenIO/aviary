// Package tlsmint mints leaf certificates from the run CA, one per host name, and gives av-proxy
// the server-side TLS configuration (spec 10.6; plan rulings G4, G6, G12).
package tlsmint

import (
	"container/list"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"sync"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/ca"
)

// MaxCachedLeaves bounds the leaf cache. The least recently used leaf leaves first. Spec is
// silent: starting value (G17).
const MaxCachedLeaves = 1024

// LeafValidity is the longest a leaf is valid. A leaf never outlives its CA. Spec is silent:
// starting value (G17); spec 10.6 caches leaves for the run, and a run CA lasts ca.Validity.
const LeafValidity = ca.Validity

// RenewBefore makes the minter replace a cached leaf this long before it expires.
const RenewBefore = time.Hour

// MinTLSVersion is the lowest TLS version the proxy accepts from the guest.
const MinTLSVersion = tls.VersionTLS12

// ALPNProtocols are offered to the guest, in order of preference.
var ALPNProtocols = []string{"h2", "http/1.1"}

// Minting errors.
var (
	ErrNoSNI       = errors.New("tlsmint: client sent no server name")
	ErrSNIMismatch = errors.New("tlsmint: server name differs from the name of the connection")
	ErrCAExpired   = errors.New("tlsmint: run CA is not valid at this time")
)

// Minter mints and caches leaves for one run CA. It is safe for concurrent use.
type Minter struct {
	ca     *ca.CA
	signer *ecdsa.PrivateKey
	now    func() time.Time
	random io.Reader

	mu    sync.Mutex
	order *list.List // front is most recently used; values are *entry
	byKey map[string]*list.Element
	mints int // leaves signed so far; tests read it
}

type entry struct {
	name string
	cert *tls.Certificate
}

// Option changes a Minter; tests use it for the clock and the random source.
type Option func(*Minter)

// WithClock sets the clock.
func WithClock(now func() time.Time) Option { return func(m *Minter) { m.now = now } }

// WithRandom sets the random source.
func WithRandom(r io.Reader) Option { return func(m *Minter) { m.random = r } }

// New makes a Minter for the run CA. The CA must still hold its key.
func New(c *ca.CA, opts ...Option) (*Minter, error) {
	signer, err := c.Signer()
	if err != nil {
		return nil, err
	}
	m := &Minter{
		ca:     c,
		signer: signer,
		now:    time.Now,
		random: rand.Reader,
		order:  list.New(),
		byKey:  make(map[string]*list.Element),
	}
	for _, o := range opts {
		o(m)
	}
	return m, nil
}

// Len returns the number of cached leaves.
func (m *Minter) Len() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.order.Len()
}

// Leaf returns a leaf for name, minting it if the cache has none that is still good.
func (m *Minter) Leaf(name string) (*tls.Certificate, error) {
	host, err := CanonicalHostName(name)
	if err != nil {
		return nil, err
	}
	now := m.now()
	m.mu.Lock()
	if el, ok := m.byKey[host]; ok {
		e := el.Value.(*entry)
		if m.keep(e.cert.Leaf, now) {
			m.order.MoveToFront(el)
			m.mu.Unlock()
			return e.cert, nil
		}
		m.order.Remove(el)
		delete(m.byKey, host)
	}
	m.mu.Unlock()

	cert, err := m.mint(host, now)
	if err != nil {
		return nil, err
	}

	m.mu.Lock()
	defer m.mu.Unlock()
	m.mints++
	if el, ok := m.byKey[host]; ok {
		// Another caller minted the same name meanwhile; keep one.
		m.order.MoveToFront(el)
		return el.Value.(*entry).cert, nil
	}
	m.byKey[host] = m.order.PushFront(&entry{name: host, cert: cert})
	for m.order.Len() > MaxCachedLeaves {
		last := m.order.Back()
		m.order.Remove(last)
		delete(m.byKey, last.Value.(*entry).name)
	}
	return cert, nil
}

// keep reports whether a cached leaf may still be served at now. A leaf is replaced RenewBefore
// before it expires, unless it already ends at the CA's NotAfter: a new leaf could not last
// longer, so that leaf is kept until it expires (plan ruling G19, A-10).
func (m *Minter) keep(leaf *x509.Certificate, now time.Time) bool {
	if now.Before(leaf.NotBefore) || !now.Before(leaf.NotAfter) {
		return false
	}
	if now.Add(RenewBefore).Before(leaf.NotAfter) {
		return true
	}
	return !leaf.NotAfter.Before(m.ca.Certificate().NotAfter)
}

func (m *Minter) mint(host string, now time.Time) (*tls.Certificate, error) {
	caCert := m.ca.Certificate()
	if now.Before(caCert.NotBefore) || !now.Before(caCert.NotAfter) {
		return nil, ErrCAExpired
	}
	key, err := ecdsa.GenerateKey(elliptic.P256(), m.random)
	if err != nil {
		return nil, fmt.Errorf("tlsmint: generate leaf key: %w", err)
	}
	serial, err := ca.Serial(m.random)
	if err != nil {
		return nil, err
	}
	notBefore := now.Add(-ca.ClockSkew)
	if notBefore.Before(caCert.NotBefore) {
		notBefore = caCert.NotBefore
	}
	notAfter := now.Add(LeafValidity)
	if notAfter.After(caCert.NotAfter) {
		notAfter = caCert.NotAfter
	}
	tmpl := &x509.Certificate{
		SerialNumber:          serial,
		DNSNames:              []string{host},
		NotBefore:             notBefore,
		NotAfter:              notAfter,
		KeyUsage:              x509.KeyUsageDigitalSignature,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
		IsCA:                  false,
	}
	der, err := x509.CreateCertificate(m.random, tmpl, caCert, &key.PublicKey, m.signer)
	if err != nil {
		return nil, fmt.Errorf("tlsmint: sign leaf: %w", err)
	}
	leaf, err := x509.ParseCertificate(der)
	if err != nil {
		return nil, fmt.Errorf("tlsmint: parse leaf: %w", err)
	}
	return &tls.Certificate{
		Certificate: [][]byte{der, caCert.Raw},
		PrivateKey:  key,
		Leaf:        leaf,
	}, nil
}

// ServerConfig returns the TLS configuration for one guest connection whose name is name (the
// name the stack handed out, G6). The handshake fails unless the client's SNI is present and
// equal to name (compared in canonical form). TLS 1.2 is the minimum; ALPN offers h2 and
// http/1.1. Session tickets are off, so every handshake goes through the name check.
func (m *Minter) ServerConfig(name string) (*tls.Config, error) {
	want, err := CanonicalHostName(name)
	if err != nil {
		return nil, err
	}
	return &tls.Config{
		MinVersion:             MinTLSVersion,
		NextProtos:             append([]string(nil), ALPNProtocols...),
		SessionTicketsDisabled: true,
		GetCertificate: func(hello *tls.ClientHelloInfo) (*tls.Certificate, error) {
			if hello.ServerName == "" {
				return nil, ErrNoSNI
			}
			got, err := CanonicalHostName(hello.ServerName)
			if err != nil {
				return nil, err
			}
			if got != want {
				return nil, ErrSNIMismatch
			}
			return m.Leaf(got)
		},
	}, nil
}
