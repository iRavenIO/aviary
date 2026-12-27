package relay

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/link"
	"k8s.io/apimachinery/pkg/util/proxy"
)

var run = "aviary-run-" + strings.Repeat("0a", 16)

// keeper is a far end that answers a TLS session by sending everything back until its end.
func keeper(t *testing.T) (address string, dialled *[]string, dial func(context.Context, string, string) (net.Conn, error)) {
	t.Helper()
	cert, _, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	l, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS13})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			go func() {
				defer c.Close()
				_, _ = io.Copy(c, c)
			}()
		}
	}()
	dialled = &[]string{}
	return l.Addr().String(), dialled, func(ctx context.Context, network, to string) (net.Conn, error) {
		*dialled = append(*dialled, to)
		return (&net.Dialer{}).DialContext(ctx, network, l.Addr().String())
	}
}

func upgrade(t *testing.T, address, path string, header http.Header) (net.Conn, *http.Response, *bufio.Reader) {
	t.Helper()
	c, err := net.Dial("tcp", address)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	_ = c.SetDeadline(time.Now().Add(30 * time.Second))
	req, _ := http.NewRequest(http.MethodGet, "http://relay"+path, nil)
	req.Header = header
	if err := req.Write(c); err != nil {
		t.Fatal(err)
	}
	r := bufio.NewReader(c)
	resp, err := http.ReadResponse(r, req)
	if err != nil {
		t.Fatal(err)
	}
	return c, resp, r
}

var here = []netip.Prefix{netip.MustParsePrefix("127.0.0.0/8"), netip.MustParsePrefix("192.0.2.1/32")} // httptest sends from 192.0.2.1

func asks() http.Header { return http.Header{"Connection": {"Upgrade"}, "Upgrade": {Protocol}} }

type buffered struct {
	net.Conn
	r io.Reader
}

func (b buffered) Read(p []byte) (int, error) { return b.r.Read(p) }

// TestSessionThroughTheProxyOfTheAPIServer goes the whole way with the code that the API server itself uses
// to pass an upgrade on. The TLS session of the client ends at the keeper and not before.
func TestSessionThroughTheProxyOfTheAPIServer(t *testing.T) {
	_, dialled, dial := keeper(t)
	relay := httptest.NewServer(&Relay{System: "aviary-system", From: here, Most: 4, MostEach: 4, MostClient: 9, Dial: dial})
	defer relay.Close()
	to, _ := url.Parse(relay.URL)
	const prefix = "/api/v1/namespaces/aviary-system/services/relay:session/proxy"
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		there := *to
		there.Path = strings.TrimPrefix(r.URL.Path, prefix)
		proxy.NewUpgradeAwareHandler(&there, http.DefaultTransport, false, true, fails{t}).ServeHTTP(w, r)
	}))
	defer api.Close()

	c, resp, r := upgrade(t, strings.TrimPrefix(api.URL, "http://"), prefix+"/runs/"+run, asks())
	if resp.StatusCode != http.StatusSwitchingProtocols {
		t.Fatal(resp.Status)
	}
	session := tls.Client(buffered{c, r}, &tls.Config{InsecureSkipVerify: true, MinVersion: tls.VersionTLS13})
	sent := make([]byte, 3<<20)
	_, _ = rand.Read(sent)
	go func() {
		_, _ = session.Write(sent)
		_ = session.CloseWrite()
	}()
	got, err := io.ReadAll(session)
	if err != nil || !bytes.Equal(got, sent) {
		t.Fatalf("%d of %d bytes came back: %v", len(got), len(sent), err)
	}
	if want := "keeper." + run + ".svc:8443"; len(*dialled) != 1 || (*dialled)[0] != want {
		t.Errorf("dialled %v and not %s", *dialled, want)
	}
}

type fails struct{ t *testing.T }

func (f fails) Error(w http.ResponseWriter, _ *http.Request, err error) {
	f.t.Error(err)
	http.Error(w, err.Error(), http.StatusBadGateway)
}

func TestTheRelayLeadsNowhereElse(t *testing.T) {
	r := &Relay{System: "aviary-system", From: here, Most: 4, MostEach: 4, MostClient: 9, Dial: func(_ context.Context, _, to string) (net.Conn, error) {
		t.Errorf("dialled %s", to)
		return nil, errors.New("no")
	}}
	for _, path := range []string{
		"/", "/runs/", "/runs/kube-system", "/runs/aviary-system", "/runs/" + run + ".evil.example.com", "/runs/" + run + "/x",
		"/runs/" + strings.ToUpper(run), "/runs/" + run + "%2f..", "/runs/" + run + "%0a", "/runs/aviary-run-1", "//core", "/core/", "/runs/" + run + ":22",
	} {
		w := httptest.NewRecorder()
		req := httptest.NewRequest(http.MethodGet, "http://relay"+path, nil)
		req.Header = asks()
		r.ServeHTTP(w, req)
		if w.Code != http.StatusNotFound {
			t.Errorf("%s: %d", path, w.Code)
		}
	}
	for name, change := range map[string]func(*http.Request){
		"no upgrade":     func(r *http.Request) { r.Header = http.Header{} },
		"other protocol": func(r *http.Request) { r.Header.Set("Upgrade", "websocket") },
		"no connection":  func(r *http.Request) { r.Header.Del("Connection") },
		"other method":   func(r *http.Request) { r.Method = http.MethodPost },
	} {
		w := httptest.NewRecorder()
		req := httptest.NewRequest(http.MethodGet, "http://relay/core", nil)
		req.Header = asks()
		change(req)
		if r.ServeHTTP(w, req); w.Code != http.StatusUpgradeRequired {
			t.Errorf("%s: %d", name, w.Code)
		}
	}
}

func TestLimitsAndTheirRelease(t *testing.T) {
	_, dialled, dial := keeper(t)
	r := &Relay{System: "aviary-system", From: here, Most: 3, MostEach: 2, MostClient: 9, Dial: dial}
	server := httptest.NewServer(r)
	defer server.Close()
	address := strings.TrimPrefix(server.URL, "http://")
	other := "aviary-run-" + strings.Repeat("0b", 16)
	open := func(path string, want int) net.Conn {
		t.Helper()
		c, resp, _ := upgrade(t, address, path, asks())
		if resp.StatusCode != want {
			t.Fatalf("%s: %s and not %d", path, resp.Status, want)
		}
		return c
	}
	first := open("/runs/"+run, 101)
	open("/runs/"+run, 101)
	open("/runs/"+run, 503) // too many for this run
	open("/runs/"+other, 101)
	open("/core", 503) // too many in all
	first.Close()
	for i := 0; ; i++ {
		r.mu.Lock()
		all, each := r.all, r.each["keeper."+run+".svc:8443"]
		r.mu.Unlock()
		if all == 2 && each == 1 {
			break
		}
		if i == 1000 {
			t.Fatalf("the place of a closed connection was not given back: %d %d", all, each)
		}
		time.Sleep(10 * time.Millisecond)
	}
	open("/core", 101)
	if to := (*dialled)[len(*dialled)-1]; to != "core.aviary-system.svc:8443" {
		t.Errorf("dialled %s", to)
	}
}

func TestNobodyThere(t *testing.T) {
	r := &Relay{System: "s", From: here, Most: 1, MostEach: 1, MostClient: 9, Dial: func(context.Context, string, string) (net.Conn, error) {
		return nil, fmt.Errorf("lookup keeper.%s.svc on 10.43.0.10:53: no such host", run)
	}}
	for range 2 { // the place is given back
		w := httptest.NewRecorder()
		req := httptest.NewRequest(http.MethodGet, "http://relay/runs/"+run, nil)
		req.Header = asks()
		r.ServeHTTP(w, req)
		if w.Code != http.StatusBadGateway || strings.Contains(w.Body.String(), "10.43") {
			t.Errorf("%d %s", w.Code, w.Body)
		}
	}
}

func TestOnlyTheAPIServerComes(t *testing.T) {
	r := &Relay{System: "s", From: []netip.Prefix{netip.MustParsePrefix("198.51.100.7/32")}, Most: 9, MostEach: 9, MostClient: 9,
		Dial: func(context.Context, string, string) (net.Conn, error) { return nil, errors.New("no") }}
	for from, want := range map[string]int{"198.51.100.7:1": http.StatusBadGateway, "10.42.0.9:1": http.StatusForbidden, "": http.StatusForbidden} {
		w := httptest.NewRecorder()
		req := httptest.NewRequest(http.MethodGet, "http://relay/core", nil)
		req.Header, req.RemoteAddr = asks(), from
		req.Header.Set("X-Forwarded-For", "198.51.100.7")
		if r.ServeHTTP(w, req); w.Code != want {
			t.Errorf("%q: %d", from, w.Code)
		}
	}
}

// TestOneClientDoesNotTakeAllPlaces: the client can write what it likes into X-Forwarded-For, but the last
// address is the one that the API server saw.
func TestOneClientDoesNotTakeAllPlaces(t *testing.T) {
	_, _, dial := keeper(t)
	server := httptest.NewServer(&Relay{System: "s", From: here, Most: 9, MostEach: 9, MostClient: 2, Dial: dial})
	defer server.Close()
	ask := func(forwarded string) int {
		h := asks()
		h.Set("X-Forwarded-For", forwarded)
		_, resp, _ := upgrade(t, strings.TrimPrefix(server.URL, "http://"), "/core", h)
		return resp.StatusCode
	}
	for i, c := range []struct {
		forwarded string
		want      int
	}{{"203.0.113.5", 101}, {"1.1.1.1, 203.0.113.5", 101}, {"2.2.2.2, 203.0.113.5", 503}, {"203.0.113.5, 203.0.113.6", 101}} {
		if got := ask(c.forwarded); got != c.want {
			t.Errorf("%d: %d and not %d", i, got, c.want)
		}
	}
}

func TestSilentConnectionsAreCut(t *testing.T) {
	const wait = 200 * time.Millisecond
	far, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer far.Close()
	speaks := make(chan bool, 1)
	go func() {
		for {
			c, err := far.Accept()
			if err != nil {
				return
			}
			go func(answer bool) {
				defer c.Close()
				if answer {
					_, _ = io.Copy(c, c)
				}
				_, _ = io.Copy(io.Discard, c)
			}(<-speaks)
		}
	}()
	dial := func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, far.Addr().String())
	}
	try := func(handshake, silence time.Duration, answer bool, use func(net.Conn, io.Reader)) error {
		t.Helper()
		server := httptest.NewServer(&Relay{System: "s", From: here, Most: 9, MostEach: 9, MostClient: 9, Dial: dial, Handshake: handshake, Silence: silence})
		defer server.Close()
		speaks <- answer
		c, resp, r := upgrade(t, strings.TrimPrefix(server.URL, "http://"), "/core", asks())
		if resp.StatusCode != 101 {
			t.Fatal(resp.Status)
		}
		_ = c.SetDeadline(time.Now().Add(10 * time.Second))
		use(c, r)
		_, err := r.ReadByte()
		return err
	}
	late := func(err error) bool { var n net.Error; return errors.As(err, &n) && n.Timeout() }
	echo := func(c net.Conn, r io.Reader) {
		_, _ = c.Write([]byte("x"))
		if _, err := io.ReadFull(r, make([]byte, 1)); err != nil {
			t.Errorf("cut while it spoke: %v", err)
		}
	}
	if err := try(wait, time.Hour, true, func(net.Conn, io.Reader) {}); err == nil || late(err) {
		t.Errorf("a client that says nothing stays: %v", err)
	}
	if err := try(wait, time.Hour, false, func(c net.Conn, _ io.Reader) { _, _ = c.Write([]byte("x")) }); err == nil || late(err) {
		t.Errorf("a far end that says nothing stays: %v", err)
	}
	if err := try(wait, 2*wait, true, echo); err == nil || late(err) {
		t.Errorf("a connection that became silent stays: %v", err)
	}
	// Traffic keeps it: four times the limit in all, never the whole limit at once.
	if err := try(wait, 5*wait, true, func(c net.Conn, r io.Reader) {
		for range 10 {
			echo(c, r)
			time.Sleep(2 * wait)
		}
	}); err == nil || late(err) {
		t.Errorf("silent at the end and not cut: %v", err)
	}
}
