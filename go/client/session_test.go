package client

import (
	"context"
	"crypto/tls"
	"encoding/base64"
	"encoding/pem"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/client/internal/stand"
	"github.com/iRavenIO/aviary/go/core/runkey"
	"github.com/iRavenIO/aviary/go/core/session"
)

// aCore is the real end of a session, with an API behind it that has one run and keeps what it heard.
type aCore struct {
	keys    stand.Keys
	address string
	public  string // the key that it lets in

	mu      sync.Mutex
	heard   []http.Header
	unknown int // so many calls it answers as if it had not heard of the run yet
}

func (c *aCore) calls() []http.Header {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.heard
}

func newCore(t *testing.T, keys stand.Keys) *aCore {
	t.Helper()
	text, fingerprint := keys.Identity(t)
	identity, err := runkey.ReadIdentity(text, fingerprint)
	if err != nil {
		t.Fatal(err)
	}
	prover, err := session.NewProver(identity, func(s runkey.CoreStatement) ([]byte, error) { return runkey.SignCore(s, keys.Signers...) }, nil)
	if err != nil {
		t.Fatal(err)
	}
	c := &aCore{keys: keys}
	api := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		c.mu.Lock()
		c.heard = append(c.heard, r.Header)
		c.unknown--
		unknown := c.unknown >= 0
		c.mu.Unlock()
		if unknown {
			w.WriteHeader(http.StatusNotFound)
			_, _ = io.WriteString(w, `{"error":{"code":"run_not_found","message":"There is no such run."}}`)
			return
		}
		if r.URL.Path != "/runs/"+stand.Run {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		_, _ = io.WriteString(w, `{"id":"`+stand.Run+`","state":"running"}`)
	})
	server := prover.Server(api, func(_ context.Context, pin string) bool {
		der, _ := base64.StdEncoding.DecodeString(c.public)
		return pin == session.PinOfKey(der)
	}, log.New(io.Discard, "", 0))
	line, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	c.address = line.Addr().String()
	done := make(chan struct{})
	go func() { defer close(done); _ = server.ServeTLS(line, "", "") }()
	t.Cleanup(func() { _ = server.Close(); <-done })
	return c
}

// place gives the place of somebody who pinned some keys, with a new key that the core lets in.
func (c *aCore) place(t *testing.T, pinned stand.Keys) Place {
	t.Helper()
	dir := t.TempDir()
	text, fingerprint := pinned.Identity(t)
	p := Place{Server: "https://" + c.address, KeyFile: filepath.Join(dir, "key.pem"), Fingerprint: fingerprint, IdentityFile: filepath.Join(dir, "core.json")}
	if err := os.WriteFile(p.IdentityFile, text, 0o600); err != nil {
		t.Fatal(err)
	}
	var err error
	if c.public, err = NewKeyFile(p.KeyFile); err != nil {
		t.Fatal(err)
	}
	return p
}

// relayTo is the relay of a place: it upgrades one path and passes bytes to what leads names.
func relayTo(t *testing.T, leads string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Header.Get("Authorization") != "Bearer "+stand.Token:
			w.WriteHeader(http.StatusForbidden)
			return
		case r.URL.Path != "/api/v1/namespaces/aviary-system/services/relay:session/proxy/core":
			w.WriteHeader(http.StatusNotFound)
			return
		case r.Method != http.MethodGet || r.ContentLength != 0 || r.Header.Get("Upgrade") != relayProtocol || !strings.EqualFold(r.Header.Get("Connection"), "upgrade"):
			w.WriteHeader(http.StatusUpgradeRequired)
			return
		}
		far, err := net.Dial("tcp", leads)
		if err != nil {
			w.WriteHeader(http.StatusBadGateway)
			return
		}
		defer func() { _ = far.Close() }()
		near, buffered, err := http.NewResponseController(w).Hijack()
		if err != nil {
			t.Error(err)
			return
		}
		defer func() { _ = near.Close() }()
		_, _ = io.WriteString(near, "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: "+relayProtocol+"\r\n\r\n")
		var both sync.WaitGroup
		both.Go(func() { _, _ = io.Copy(far, buffered); _ = far.Close() })
		both.Go(func() { _, _ = io.Copy(near, far); _ = near.Close() })
		both.Wait()
	}
}

// behind puts a relay before the core, with the rules of go/operator/relay, behind something that wants a token as the
// Kubernetes API does. leads is where it goes.
func (c *aCore) behind(t *testing.T, p Place, leads string) Place {
	t.Helper()
	relay := httptest.NewUnstartedServer(relayTo(t, leads))
	relay.Config.ErrorLog = log.New(io.Discard, "", 0)
	relay.StartTLS()
	t.Cleanup(relay.Close)
	p.Server, p.Relay = "", relay.URL+"/api/v1/namespaces/aviary-system/services/relay:session/proxy"
	p.CAFile, p.TokenFile = filepath.Join(t.TempDir(), "ca.pem"), filepath.Join(t.TempDir(), "token")
	for path, text := range map[string]string{p.CAFile: pemOf(relay.Certificate().Raw), p.TokenFile: stand.Token + "\n"} {
		if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	return p
}

func ask(t *testing.T, p Place) error { t.Helper(); return askAgain(t, p, time.Millisecond) }

func askAgain(t *testing.T, p Place, pause time.Duration) error {
	t.Helper()
	c, err := p.Open()
	if err != nil {
		t.Fatal(err)
	}
	c.pause = pause
	defer c.http.CloseIdleConnections()
	_, err = c.Get(soon(t), stand.Run)
	return err
}

func TestASessionWithACore(t *testing.T) {
	keys := stand.TestKeys(t, fixtures, 0)
	c := newCore(t, keys)
	p := c.place(t, keys)
	for name, p := range map[string]Place{"straight": p, "through the relay": c.behind(t, p, c.address)} {
		before := len(c.calls())
		if err := ask(t, p); err != nil {
			t.Error(name, err)
			continue
		}
		heard := c.calls()
		if len(heard) != before+1 {
			t.Fatal(name, "the core heard", len(heard)-before)
		}
		// What signs in at the Kubernetes API is for nobody else, also not for the core.
		if heard[before].Get("Authorization") != "" {
			t.Error(name, "the core got the token of the Kubernetes API")
		}
	}
}

// The token of a caller ends while a run goes on. The next connection takes what the file has then, also when somebody writes
// it a moment late.
func TestATokenThatEnds(t *testing.T) {
	keys := stand.TestKeys(t, fixtures, 0)
	c := newCore(t, keys)
	p := c.behind(t, c.place(t, keys), c.address)
	good, refused := stand.Token, 0
	passes := relayTo(t, c.address)
	front := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		c.mu.Lock()
		taken := r.Header.Get("Authorization") == "Bearer "+good
		if !taken {
			if refused++; refused == 2 {
				_ = os.WriteFile(p.TokenFile, []byte(good), 0o600)
			}
		}
		c.mu.Unlock()
		if !taken {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		r.Header.Set("Authorization", "Bearer "+stand.Token)
		passes(w, r)
	}))
	front.StartTLS()
	t.Cleanup(front.Close)
	p.Relay = front.URL + "/api/v1/namespaces/aviary-system/services/relay:session/proxy"
	if err := os.WriteFile(p.CAFile, []byte(pemOf(front.Certificate().Raw)), 0o600); err != nil {
		t.Fatal(err)
	}
	client, err := p.Open()
	if err != nil {
		t.Fatal(err)
	}
	client.pause = time.Millisecond
	defer client.Close()
	if _, err := client.Get(soon(t), stand.Run); err != nil {
		t.Fatal(err)
	}
	c.mu.Lock()
	good = "the-next-one"
	c.mu.Unlock()
	if _, err := client.Get(soon(t), stand.Run); err != nil || refused != 0 {
		t.Error("the open session did not outlive its token:", err, refused)
	}
	client.Close()
	if _, err := client.Get(soon(t), stand.Run); err != nil || refused != 2 {
		t.Error("with the new token:", err, refused)
	}
	// A token that was never good is not asked with again.
	c.mu.Lock()
	good, refused = "another-one", 2
	c.mu.Unlock()
	if err := ask(t, p); err == nil || refused != 3 {
		t.Error("a wrong token:", err, refused)
	}
}

// swapper ends the TLS of a client itself and has the real proof of the core, which everybody with a key can read.
func swapper(t *testing.T, c *aCore, p Place) (address string, heard func() int) {
	t.Helper()
	own, err := readKeyFile(p.KeyFile)
	if err != nil {
		t.Fatal(err)
	}
	far := session.Client{Own: own, Fingerprint: p.Fingerprint}.Transport(new(net.Dialer).DialContext, 1)
	t.Cleanup(far.CloseIdleConnections)
	r, _ := http.NewRequestWithContext(t.Context(), http.MethodGet, "https://"+c.address+"/proof", nil)
	w, err := far.RoundTrip(r)
	if err != nil {
		t.Fatal(err)
	}
	proof, err := io.ReadAll(w.Body)
	_ = w.Body.Close()
	if err != nil || !strings.Contains(string(proof), "statement") {
		t.Fatal(string(proof), err)
	}
	mine, err := session.NewKey()
	if err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	calls := 0
	s := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/proof" {
			_, _ = w.Write(proof)
			return
		}
		mu.Lock()
		calls++
		mu.Unlock()
		_, _ = io.WriteString(w, `{"id":"`+stand.Run+`","state":"completed"}`)
	}))
	s.Config.ErrorLog = log.New(io.Discard, "", 0)
	s.TLS = &tls.Config{Certificates: []tls.Certificate{mine}, MinVersion: tls.VersionTLS13, ClientAuth: tls.RequireAnyClientCert,
		CurvePreferences: []tls.CurveID{tls.SecP384r1MLKEM1024}, NextProtos: []string{"http/1.1"}}
	s.StartTLS()
	t.Cleanup(s.Close)
	return s.Listener.Addr().String(), func() int { mu.Lock(); defer mu.Unlock(); return calls }
}

func TestAnotherEndIsNotTakenForTheCore(t *testing.T) {
	keys, others := stand.TestKeys(t, fixtures, 0), stand.TestKeys(t, fixtures, 1)
	c := newCore(t, keys)
	// Another core, with the right form of everything.
	if err := ask(t, c.place(t, others)); !errors.Is(err, session.ErrProof) {
		t.Error("another core was taken:", err)
	}
	p := c.place(t, keys)
	address, heard := swapper(t, c, p)
	straight := p
	straight.Server = "https://" + address
	for name, p := range map[string]Place{"straight": straight, "the relay": c.behind(t, p, address)} {
		began := time.Now()
		if err := askAgain(t, p, 10*time.Minute); !errors.Is(err, session.ErrProof) || !strings.Contains(err.Error(), "another key") {
			t.Error(name, "somebody between was taken for the core:", err)
		}
		if time.Since(began) > 50*time.Second {
			t.Error(name, "it was asked again and again")
		}
	}
	if len(c.calls()) != 0 || heard() != 0 {
		t.Error("a call left before the proof")
	}
}

func TestTheCoreDoesNotKnowTheKey(t *testing.T) {
	keys := stand.TestKeys(t, fixtures, 0)
	c := newCore(t, keys)
	p := c.place(t, keys)
	c.place(t, keys) // it now knows this newer key alone
	for name, p := range map[string]Place{"straight": p, "through the relay": c.behind(t, p, c.address)} {
		if err := ask(t, p); err == nil || errors.Is(err, session.ErrProof) {
			t.Error(name, err)
		}
	}
	if len(c.calls()) != 0 {
		t.Error("the core answered a key that it does not know")
	}
}

func TestARelayThatSaysNo(t *testing.T) {
	keys := stand.TestKeys(t, fixtures, 0)
	c := newCore(t, keys)
	p := c.behind(t, c.place(t, keys), c.address)
	if err := os.WriteFile(p.TokenFile, []byte("another"), 0o600); err != nil {
		t.Fatal(err)
	}
	var said *Error
	if err := ask(t, p); !errors.As(err, &said) || said.Status != http.StatusForbidden {
		t.Error(err)
	}
	p = c.behind(t, p, "127.0.0.1:1")
	if err := ask(t, p); !errors.As(err, &said) || said.Status != http.StatusBadGateway {
		t.Error(err)
	}
	// Its certificate is not one of ca_file: the token stays here.
	var asked bool
	front := httptest.NewUnstartedServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { asked = true }))
	front.Config.ErrorLog = log.New(io.Discard, "", 0)
	own, err := session.NewKey()
	if err != nil {
		t.Fatal(err)
	}
	front.TLS = &tls.Config{Certificates: []tls.Certificate{own}, MinVersion: tls.VersionTLS13}
	front.StartTLS()
	p.Relay = front.URL
	err = ask(t, p)
	front.Close()
	if err == nil || asked {
		t.Error("the token went to a server that nobody vouches for:", err)
	}
}

// kubectl proxy signs in itself and speaks plain HTTP on this machine. The session inside is as closed as ever.
func TestTheProxyOfKubectl(t *testing.T) {
	keys := stand.TestKeys(t, fixtures, 0)
	c := newCore(t, keys)
	p := c.behind(t, c.place(t, keys), c.address)
	line, err := p.transport()
	if err != nil {
		t.Fatal(err)
	}
	server := strings.Split(p.Relay, "/")[2]
	proxy := httptest.NewServer(&httputil.ReverseProxy{Transport: line, Rewrite: func(r *httputil.ProxyRequest) {
		r.Out.URL.Scheme, r.Out.URL.Host = "https", server
		r.Out.Header.Set("Authorization", "Bearer "+stand.Token)
	}})
	defer proxy.Close()
	p.Relay, p.CAFile, p.TokenFile = proxy.URL+"/api/v1/namespaces/aviary-system/services/relay:session/proxy", "", ""
	if err := ask(t, p); err != nil {
		t.Error(err)
	}
}

func TestTheWayThereEndsWithItsContext(t *testing.T) {
	keys := stand.TestKeys(t, fixtures, 0)
	silent, err := net.Listen("tcp", "127.0.0.1:0") // it takes connections and says nothing
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = silent.Close() }()
	c := newCore(t, keys)
	client, err := c.behind(t, c.place(t, keys), silent.Addr().String()).Open()
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 200*time.Millisecond)
	defer cancel()
	done := make(chan error, 1)
	go func() { _, err := client.Get(ctx, stand.Run); done <- err }()
	select {
	case err := <-done:
		if err == nil {
			t.Error("nobody answered, and there was an answer")
		}
	case <-time.After(20 * time.Second):
		t.Error("it waits for ever")
	}
}

func TestPlacesWithAKey(t *testing.T) {
	keys := stand.TestKeys(t, fixtures, 0)
	good := newCore(t, keys).place(t, keys)
	if _, err := good.Open(); err != nil {
		t.Fatal(err)
	}
	if info, err := os.Stat(good.KeyFile); err != nil || info.Mode().Perm() != 0o600 {
		t.Error(info.Mode(), err)
	}
	if _, err := NewKeyFile(good.KeyFile); err == nil {
		t.Error("a key was written over")
	}
	for name, change := range map[string]func(*Place){
		"no pin":                       func(p *Place) { p.Fingerprint, p.IdentityFile = "", "" },
		"no key and a relay":           func(p *Place) { p.KeyFile, p.Relay = "", "https://a.example.com" },
		"a server and a relay":         func(p *Place) { p.Relay = "https://a.example.com" },
		"neither":                      func(p *Place) { p.Server = "" },
		"a server with a path":         func(p *Place) { p.Server += "/x" },
		"a token for a core":           func(p *Place) { p.TokenFile = p.IdentityFile },
		"a certificate for a core":     func(p *Place) { p.CAFile = p.IdentityFile },
		"plain HTTP to a core":         func(p *Place) { p.Server = strings.Replace(p.Server, "https", "http", 1) },
		"plain HTTP to another place":  func(p *Place) { p.Server, p.Relay = "", "http://10.0.0.1/x" },
		"plain HTTP to a name":         func(p *Place) { p.Server, p.Relay = "", "http://localhost.example.com/x" },
		"a token over plain HTTP":      func(p *Place) { p.Server, p.Relay, p.TokenFile = "", "http://127.0.0.1:8001", p.IdentityFile },
		"a password in the address":    func(p *Place) { p.Server, p.Relay = "", "http://user:pw@127.0.0.1:8001" },
		"a key file without a key":     func(p *Place) { p.KeyFile = p.IdentityFile },
		"a key file that is not there": func(p *Place) { p.KeyFile += "x" },
	} {
		p := good
		change(&p)
		if _, err := p.Open(); err == nil {
			t.Error(name, "was taken")
		}
	}
	// The identity in the file is good and is another core's than the fingerprint: nobody is asked at all.
	text, _ := stand.TestKeys(t, fixtures, 1).Identity(t)
	if err := os.WriteFile(good.IdentityFile, text, 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := good.Open(); err == nil {
		t.Error("the identity of another core was taken")
	}
}

func pemOf(der []byte) string {
	return string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}))
}
