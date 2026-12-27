package session

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/internal/testkeys"
	"github.com/iRavenIO/aviary/go/core/runkey"
)

func must[T any](value T, err error) T {
	if err != nil {
		panic(err)
	}
	return value
}

var quiet = log.New(io.Discard, "", 0)

func serveOn(t *testing.T, s *http.Server) string {
	t.Helper()
	listener := must(net.Listen("tcp", "127.0.0.1:0"))
	go func() { _ = s.ServeTLS(listener, "", "") }()
	t.Cleanup(func() { _ = s.Close() })
	return listener.Addr().String()
}

// core is a core that lets one key in.
func core(t *testing.T, pin string) (prover *Prover, address, fingerprint string, calls *atomic.Int64) {
	t.Helper()
	signers, identity := testkeys.New()
	sign := func(s runkey.CoreStatement) ([]byte, error) { return runkey.SignCore(s, signers...) }
	prover = must(NewProver(identity, sign, nil))
	calls = &atomic.Int64{}
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		got, _ := Caller(r)
		_, _ = io.WriteString(w, got)
	})
	s := prover.Server(handler, func(_ context.Context, asked string) bool { return asked == pin }, quiet)
	return prover, serveOn(t, s), identity.Fingerprint(), calls
}

func ask(t *testing.T, c Client, address string) (string, error) {
	t.Helper()
	h := &http.Client{Transport: c.Transport((&net.Dialer{}).DialContext, 1)}
	defer h.CloseIdleConnections()
	response, err := h.Get("https://" + address + "/hello")
	if err != nil {
		return "", err
	}
	defer func() { _ = response.Body.Close() }()
	return string(must(io.ReadAll(response.Body))), nil
}

func TestBothEndsProveAKey(t *testing.T) {
	own := must(NewKey())
	_, address, fingerprint, calls := core(t, PinOf(own.Leaf))
	if got, err := ask(t, Client{Own: own, Fingerprint: fingerprint}, address); err != nil || got != PinOf(own.Leaf) {
		t.Fatal(got, err)
	}
	before := calls.Load()
	_, other := testkeys.New()
	for name, c := range map[string]Client{
		"a key that nobody knows":  {Own: must(NewKey()), Fingerprint: fingerprint},
		"the pin of another core":  {Own: own, Fingerprint: other.Fingerprint()},
		"no pin":                   {Own: own},
		"a day after the proof":    {Own: own, Fingerprint: fingerprint, Now: func() time.Time { return time.Now().Add(24 * time.Hour) }},
		"a key of another curve":   {Own: withCurve(elliptic.P256()), Fingerprint: fingerprint},
		"no certificate to show":   {Own: tls.Certificate{}, Fingerprint: fingerprint},
		"two certificates to show": {Own: tls.Certificate{Certificate: [][]byte{own.Certificate[0], own.Certificate[0]}, PrivateKey: own.PrivateKey}, Fingerprint: fingerprint},
	} {
		if _, err := ask(t, c, address); err == nil {
			t.Errorf("%s was enough", name)
		}
	}
	if calls.Load() != before {
		t.Error("the handler heard one of them")
	}
}

func withCurve(curve elliptic.Curve) tls.Certificate {
	key := must(ecdsa.GenerateKey(curve, rand.Reader))
	form := &x509.Certificate{SerialNumber: big.NewInt(1), NotAfter: time.Now().Add(time.Hour)}
	return tls.Certificate{Certificate: [][]byte{must(x509.CreateCertificate(rand.Reader, form, form, key.Public(), key))}, PrivateKey: key}
}

// A relay has seen the proof of the true core, and shows it in a session of its own.
func TestAProofIsWorthNothingUnderAnotherKey(t *testing.T) {
	own := must(NewKey())
	prover, _, fingerprint, _ := core(t, PinOf(own.Leaf))
	proof := must(prover.statement())
	heard := make(chan string, 1)
	relay := &http.Server{ErrorLog: quiet, TLSConfig: config(must(NewKey()), func(*x509.Certificate) error { return nil }),
		TLSNextProto: map[string]func(*http.Server, *tls.Conn, http.Handler){},
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path != pathProof {
				heard <- r.URL.Path
			}
			_, _ = w.Write(proof)
		})}
	if _, err := ask(t, Client{Own: own, Fingerprint: fingerprint}, serveOn(t, relay)); err == nil || !strings.Contains(err.Error(), "another key") {
		t.Error("the relay was taken for the core", err)
	}
	select {
	case path := <-heard:
		t.Error("the client asked it for", path)
	default:
	}
}

func TestOnlyTheOneSetUpOfTLSIsTaken(t *testing.T) {
	own := must(NewKey())
	_, address, _, _ := core(t, PinOf(own.Leaf))
	for name, change := range map[string]func(*tls.Config){
		"a classical group":      func(c *tls.Config) { c.CurvePreferences = []tls.CurveID{tls.CurveP384} },
		"the other hybrid group": func(c *tls.Config) { c.CurvePreferences = []tls.CurveID{tls.X25519MLKEM768} },
		"TLS 1.2":                func(c *tls.Config) { c.MinVersion, c.MaxVersion = 0, tls.VersionTLS12 },
		"no protocol":            func(c *tls.Config) { c.NextProtos = nil },
	} {
		c := config(own, func(*x509.Certificate) error { return nil })
		c.VerifyConnection = nil
		change(c)
		conn, err := tls.Dial("tcp", address, c)
		if err != nil {
			continue
		}
		_, _ = io.WriteString(conn, "GET /hello HTTP/1.1\r\nHost: core\r\n\r\n")
		_ = conn.SetReadDeadline(time.Now().Add(20 * time.Second))
		if n, err := conn.Read(make([]byte, 1)); n > 0 || err == nil {
			t.Errorf("%s was answered", name)
		}
		_ = conn.Close()
	}
}

// The proof is renewed before it ends, under the same key, so that nobody has to connect again.
func TestTheProofIsRenewed(t *testing.T) {
	signers, identity := testkeys.New()
	var ahead atomic.Int64
	now := func() time.Time { return time.Now().Add(time.Duration(ahead.Load())) }
	own := must(NewKey())
	p := must(NewProver(identity, func(s runkey.CoreStatement) ([]byte, error) { return runkey.SignCore(s, signers...) }, now))
	address := serveOn(t, p.Server(http.NotFoundHandler(), func(context.Context, string) bool { return true }, quiet))
	first := string(must(p.statement()))
	for range 5 {
		ahead.Add(int64(10 * time.Hour))
		if _, err := ask(t, Client{Own: own, Fingerprint: identity.Fingerprint(), Now: now}, address); err != nil {
			t.Fatal(err)
		}
	}
	if string(must(p.statement())) == first {
		t.Error("the proof is the first one")
	}
}

func TestAFullListenerLetsTheNextOneWait(t *testing.T) {
	inner := must(net.Listen("tcp", "127.0.0.1:0"))
	l := Limit(inner, 1)
	came := make(chan net.Conn, 2)
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				close(came)
				return
			}
			came <- c
		}
	}()
	for range 2 {
		c := must(net.Dial("tcp", inner.Addr().String()))
		defer func() { _ = c.Close() }()
	}
	first := <-came
	select {
	case <-came:
		t.Fatal("two at one time")
	case <-time.After(50 * time.Millisecond):
	}
	_ = first.Close()
	_ = first.Close() // twice gives one place back
	second := <-came
	if second == nil {
		t.Fatal("the place was not given back")
	}
	_ = l.Close()
	if _, more := <-came; more {
		t.Error("a closed listener accepted")
	}
}

// One key cannot take the places of all the others, and an end gives its place back.
func TestAKeyHasAFewConnections(t *testing.T) {
	own, other := must(NewKey()), must(NewKey())
	signers, identity := testkeys.New()
	prover := must(NewProver(identity, func(s runkey.CoreStatement) ([]byte, error) { return runkey.SignCore(s, signers...) }, nil))
	server := prover.Server(http.NotFoundHandler(), func(context.Context, string) bool { return true }, quiet)
	if server.IdleTimeout > time.Minute {
		t.Error("a connection stands without a request for", server.IdleTimeout)
	}
	address := serveOn(t, server)
	open := func(own tls.Certificate) (*http.Client, error) {
		h := &http.Client{Transport: Client{Own: own, Fingerprint: identity.Fingerprint()}.Transport((&net.Dialer{}).DialContext, 1)}
		response, err := h.Get("https://" + address + "/x")
		if err == nil {
			_, _ = io.Copy(io.Discard, response.Body)
			_ = response.Body.Close()
		}
		return h, err
	}
	var held []*http.Client
	for range perKey {
		h, err := open(own)
		if err != nil {
			t.Fatal(err)
		}
		held = append(held, h)
	}
	if h, err := open(own); err == nil {
		h.CloseIdleConnections()
		t.Error("one key has more connections than it may")
	}
	if _, err := open(other); err != nil {
		t.Error("the neighbour has no place", err)
	}
	held[0].CloseIdleConnections()
	for deadline := time.Now().Add(10 * time.Second); ; time.Sleep(5 * time.Millisecond) {
		if _, err := open(own); err == nil {
			break
		} else if time.Now().After(deadline) {
			t.Fatal("a place does not come back", err)
		}
	}
}
