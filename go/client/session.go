package client

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	// The proof of a core is checked in one place, for keepers and clients. It needs nothing beyond go/record.
	"github.com/iRavenIO/aviary/go/core/session"
)

// relayProtocol is what a relay (go/operator/relay) upgrades to. From then on it passes bytes and reads none.
const relayProtocol = "aviary-session/1"

// sessions is how many connections one client has to a core at most: one that follows, and some for the calls beside it.
const sessions = 4

// NewKeyFile makes the key of a client and writes it to a new file. What it gives is the public key in the form that a
// RunAccess has in publicKey.
func NewKeyFile(path string) (string, error) {
	text, public, err := NewKey()
	if err != nil {
		return "", err
	}
	defer clear(text)
	return public, NewFile(path, text)
}

// NewKey makes the key of a client: the text of a key file, and the public key.
func NewKey() (text []byte, public string, err error) {
	pair, err := session.NewKey()
	if err != nil {
		return nil, "", err
	}
	private, err := x509.MarshalPKCS8PrivateKey(pair.PrivateKey)
	if err != nil {
		return nil, "", err
	}
	defer clear(private)
	text = append(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: private}),
		pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: pair.Certificate[0]})...)
	return text, base64.StdEncoding.EncodeToString(pair.Leaf.RawSubjectPublicKeyInfo), nil
}

func readKeyFile(path string) (tls.Certificate, error) {
	text, err := readSmall(path)
	if err != nil {
		return tls.Certificate{}, err
	}
	return readKey(text)
}

// readKey reads the text of a key file and clears it.
func readKey(text []byte) (tls.Certificate, error) {
	defer clear(text)
	pair, err := tls.X509KeyPair(text, text)
	if err != nil {
		// The error of the library can hold a piece of what it could not read.
		return tls.Certificate{}, errors.New("key_file has no key and certificate that belong together; make one with aviary-run key")
	}
	if key, ok := pair.PrivateKey.(*ecdsa.PrivateKey); !ok || key.Curve != elliptic.P384() || len(pair.Certificate) != 1 {
		return tls.Certificate{}, errors.New("key_file has to have one key on the curve P-384")
	}
	return pair, nil
}

// session makes c speak to a core itself, straight or through a relay, with the own key of this client. The core proves
// the pinned seal keys on each connection before it hears anything of a call.
func (p Place) session(c *Client) error {
	if p.Fingerprint == "" {
		return errors.New("a place with key_file needs fingerprint and identity_file: nobody else vouches for the core")
	}
	text, err := p.small(p.KeyFile)
	if err != nil {
		return err
	}
	own, err := readKey(text)
	if err != nil {
		return err
	}
	dial := (&net.Dialer{Timeout: 15 * time.Second, KeepAlive: 30 * time.Second}).DialContext
	switch {
	case p.Relay != "" && p.Server != "":
		return errors.New("a place with key_file has either server or relay")
	case p.Relay != "":
		way, err := p.relay()
		if err != nil {
			return err
		}
		dial, c.base = way.dial, "https://core"
	case p.CAFile != "" || p.TokenFile != "":
		return errors.New("ca_file and token_file are for a relay: a core asks for no token, and only the pin vouches for it")
	default:
		at, err := address(p.Server)
		if err != nil {
			return err
		}
		if strings.Trim(at.Path, "/") != "" {
			return errors.New("the server of a place with key_file is a host and a port, without a path")
		}
		c.base = "https://" + at.Host
	}
	line := session.Client{Own: own, Fingerprint: p.Fingerprint}.Transport(dial, sessions)
	line.ResponseHeaderTimeout = 2 * time.Minute
	c.http.Transport = line
	return p.cluster(c, own.Leaf.RawSubjectPublicKeyInfo)
}

// relay is the way through the proxy of the Kubernetes API to a core. The token goes to the relay's address and never
// into the session.
type relay struct {
	at    string
	http  http.RoundTripper
	token func() (string, error)
	// opened: the API server took the token once, so a later 401 can be one that has just ended.
	opened atomic.Bool
}

func (p Place) relay() (*relay, error) {
	at, err := url.Parse(p.Relay)
	if err != nil {
		return nil, errRelay
	}
	// kubectl proxy speaks plain HTTP on this machine, and signs in itself.
	ip, _ := netip.ParseAddr(at.Hostname())
	here := at.Scheme == "http" && ip.IsLoopback()
	if !here {
		if at, err = address(p.Relay); err != nil {
			return nil, errRelay
		}
	} else if at.User != nil || at.RawQuery != "" || at.Fragment != "" || p.CAFile != "" || p.TokenFile != "" {
		return nil, errors.New("a relay over http:// on this machine takes no ca_file, no token_file and nothing but a path")
	}
	line, err := p.transport()
	if err != nil {
		return nil, err
	}
	if here {
		line.Proxy = nil
	}
	return &relay{at: strings.TrimSuffix(at.String(), "/") + "/core", http: line, token: p.token()}, nil
}

var errRelay = errors.New("the relay of the place is an address that begins with https://, or with http:// and the loopback address of this machine")

// dial gives a connection to the core. What the network asks for is not looked at: a relay leads to one core.
func (y *relay) dial(ctx context.Context, _, _ string) (net.Conn, error) {
	// The context is for the way there. The connection lives on.
	far, cancel := context.WithCancel(context.WithoutCancel(ctx))
	stop := context.AfterFunc(ctx, cancel)
	r, err := http.NewRequestWithContext(far, http.MethodGet, y.at, nil)
	if err == nil && y.token != nil {
		var token string
		if token, err = y.token(); err == nil {
			r.Header.Set("Authorization", "Bearer "+token)
		}
	}
	if err != nil {
		cancel()
		return nil, err
	}
	r.Header.Set("Connection", "Upgrade")
	r.Header.Set("Upgrade", relayProtocol)
	w, err := y.http.RoundTrip(r)
	if err != nil {
		cancel()
		return nil, err
	}
	both, ok := w.Body.(io.ReadWriteCloser)
	if w.StatusCode != http.StatusSwitchingProtocols || !ok || !strings.EqualFold(w.Header.Get("Upgrade"), relayProtocol) {
		_ = w.Body.Close()
		cancel()
		return nil, &Error{Code: "no_way", Message: fmt.Sprintf("The relay did not open a way to the core: %d %s", w.StatusCode, http.StatusText(w.StatusCode)), Status: w.StatusCode,
			later: w.StatusCode == http.StatusUnauthorized && y.token != nil && y.opened.Load()}
	}
	if !stop() {
		_ = both.Close()
		return nil, context.Cause(ctx)
	}
	y.opened.Store(true)
	return &way{ReadWriteCloser: both, end: cancel}, nil
}

// way is the connection behind an upgrade. It has no deadlines of its own, so one that passes closes it: whoever sets one
// here gives the connection up afterwards.
type way struct {
	io.ReadWriteCloser
	end   func()
	mu    sync.Mutex
	timer *time.Timer
}

func (w *way) Close() error {
	defer w.end()
	return errors.Join(w.SetDeadline(time.Time{}), w.ReadWriteCloser.Close())
}

func (w *way) SetDeadline(at time.Time) error {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.timer != nil {
		w.timer.Stop()
		w.timer = nil
	}
	if !at.IsZero() {
		w.timer = time.AfterFunc(time.Until(at), func() { _ = w.ReadWriteCloser.Close() })
	}
	return nil
}

func (w *way) SetReadDeadline(at time.Time) error  { return w.SetDeadline(at) }
func (w *way) SetWriteDeadline(at time.Time) error { return w.SetDeadline(at) }
func (w *way) LocalAddr() net.Addr                 { return nowhere{} }
func (w *way) RemoteAddr() net.Addr                { return nowhere{} }

type nowhere struct{}

func (nowhere) Network() string { return relayProtocol }
func (nowhere) String() string  { return "relay" }
