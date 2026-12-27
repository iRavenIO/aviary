package inject

import (
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/netcheck"
	"github.com/iRavenIO/aviary/gateway/internal/proxy"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

const (
	apiGet = "GET /v1/models HTTP/1.1\r\nhost: " + apiHost + "\r\nauthorization: " + apiPrefix + apiPlaceholder + "\r\n\r\n"
)

func gitBasic(user, pass string) string {
	return "Basic " + base64.StdEncoding.EncodeToString([]byte(user+":"+pass))
}

func newTLSEnv(t *testing.T) (*env, *certs) {
	t.Helper()
	c := newCerts(t)
	up := &upstream{cert: &c.good}
	return newEnv(t, up, envOptions{roots: c.roots}), c
}

// TestSwapHeader is the positive case: the secret reaches the right host.
func TestSwapHeader(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
	if status(t, out) != 200 {
		t.Fatalf("answer: %q", out)
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	got := e.up.got()
	if !strings.Contains(got, "authorization: "+apiPrefix+secretMarker+"\r\n") {
		t.Fatalf("secret not swapped in: %q", got)
	}
	if strings.Contains(got, apiPlaceholder) {
		t.Fatal("placeholder reached the upstream")
	}
	if len(e.connections()) != 1 {
		t.Fatalf("records: %+v", e.recordList())
	}
}

func TestSwapBasic(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	req := "GET /repo.git/info/refs HTTP/1.1\r\nhost: " + gitHost + "\r\nauthorization: " + gitBasic("kim", gitPlaceholder) + "\r\n\r\n"
	out := e.do(header("https", gitHost, 443, ruleGit, gitSlot), req)
	if status(t, out) != 200 {
		t.Fatalf("answer: %q", out)
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(e.up.got(), gitBasic("kim", basicMarker)) {
		t.Fatalf("basic secret not swapped in: %q", e.up.got())
	}
}

// refused checks a refusal: the status, no upstream dial when nothing should
// leave, and the alert kind (empty for none).
func refused(t *testing.T, e *env, out string, want int, dials int, alert string) {
	t.Helper()
	if got := status(t, out); got != want {
		t.Fatalf("status %d, want %d: %q", got, want, out)
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	if e.up != nil && e.up.dialCount() != dials {
		t.Fatalf("upstream dialled %d times, want %d", e.up.dialCount(), dials)
	}
	if e.up != nil && strings.Contains(e.up.got(), secretMarker) {
		t.Fatal("the secret reached the upstream")
	}
	as := e.alerts()
	if alert == "" {
		if len(as) != 0 {
			t.Fatalf("unexpected alerts: %+v", as)
		}
		return
	}
	if len(as) != 1 || as[0].Kind != alert {
		t.Fatalf("alerts %+v, want one %s", as, alert)
	}
}

func TestHeaderNamesSlotPolicyNone(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	req := "GET / HTTP/1.1\r\nhost: " + plainHost + "\r\nauthorization: " + apiPrefix + apiPlaceholder + "\r\n\r\n"
	out := e.do(header("https", plainHost, 443, ruleOpen, apiSlot), req)
	refused(t, e, out, 403, 0, "")
	if !strings.Contains(out, ReasonDecisionDiffers) {
		t.Fatalf("reason: %q", out)
	}
}

func TestHeaderRuleDiffers(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	out := e.do(header("https", apiHost, 443, ruleGit, apiSlot), apiGet)
	refused(t, e, out, 403, 0, "")
}

// TestHostDiffersFromSlotHost: the rule for plainHost names no slot, so a
// placeholder sent there is misuse, and nothing leaves.
func TestHostDiffersFromSlotHost(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	req := "GET / HTTP/1.1\r\nhost: " + plainHost + "\r\nauthorization: " + apiPrefix + apiPlaceholder + "\r\n\r\n"
	out := e.do(header("https", plainHost, 443, ruleOpen, ""), req)
	refused(t, e, out, 403, 0, wire.AlertPlaceholderMisuse)
}

// TestWildcardSlotHasNoHost: a slot reached only by a wildcard rule has no
// exact host, so its placeholder is never swapped.
func TestWildcardSlotHasNoHost(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	req := "GET / HTTP/1.1\r\nhost: a.wild.example.test\r\nx-api-key: " + wildPlaceholder + "\r\n\r\n"
	out := e.do(header("https", "a.wild.example.test", 443, ruleWild, wildSlot), req)
	refused(t, e, out, 403, 0, wire.AlertPlaceholderMisuse)
}

func TestHTTPWithSlot(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	// The header names no slot, since proxy.InjectorHeader refuses a slot over
	// http; the injector decides the slot itself and must still refuse.
	out := e.do(header("http", apiHost, 80, ruleAPI, ""), apiGet)
	refused(t, e, out, 403, 0, "")
}

func TestPlaceholderMisplaced(t *testing.T) {
	cases := map[string]string{
		"path":   "GET /v1/" + apiPlaceholder + " HTTP/1.1\r\nhost: " + apiHost + "\r\n\r\n",
		"query":  "GET /v1/x?k=" + apiPlaceholder + " HTTP/1.1\r\nhost: " + apiHost + "\r\n\r\n",
		"escape": "GET /v1/x?k=%61vx_ph_x HTTP/1.1\r\nhost: " + apiHost + "\r\n\r\n",
		"header": "GET /v1/x HTTP/1.1\r\nhost: " + apiHost + "\r\nauthorization: " + apiPrefix + apiPlaceholder + "\r\nx-other: " + apiPlaceholder + "\r\n\r\n",
		"case":   "GET /v1/x HTTP/1.1\r\nhost: " + apiHost + "\r\nx-other: " + strings.ToUpper(apiPlaceholder) + "\r\n\r\n",
		"prefix": "GET /v1/x HTTP/1.1\r\nhost: " + apiHost + "\r\nauthorization: " + apiPlaceholder + "\r\n\r\n",
	}
	for name, req := range cases {
		t.Run(name, func(t *testing.T) {
			e, _ := newTLSEnv(t)
			e.start(wire.ModeAllowlist)
			out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), req)
			refused(t, e, out, 403, 0, wire.AlertPlaceholderMisuse)
		})
	}
}

// TestPlaceholderInBody: a request whose head is not proved bound for its
// slot's own host is guarded; the head may leave, but the body fails before
// the placeholder is passed on, and the upstream never sees it.
func TestPlaceholderInBody(t *testing.T) {
	post := func(host, auth, body string) string {
		h := ""
		if auth != "" {
			h = "\r\nauthorization: " + auth
		}
		return "POST /v1/messages HTTP/1.1\r\nhost: " + host + h +
			"\r\ncontent-length: " + itoa(len(body)) + "\r\n\r\n" + body
	}
	plain := `{"k":"` + apiPlaceholder + `"}`
	split := strings.Repeat("a", 5000) + gitPlaceholder + strings.Repeat("b", 5000)
	cases := []struct {
		name, body, req string
		head            proxy.InjectorHeader
	}{
		{"no header plain", plain, post(apiHost, "", plain), header("https", apiHost, 443, ruleAPI, apiSlot)},
		{"no header split", split, post(apiHost, "", split), header("https", apiHost, 443, ruleAPI, apiSlot)},
		{"no header prefix", `{"k":"avx_ph_"}`, post(apiHost, "", `{"k":"avx_ph_"}`), header("https", apiHost, 443, ruleAPI, apiSlot)},
		{"host without slot", plain, post(plainHost, "", plain), header("https", plainHost, 443, ruleOpen, "")},
		{"host without slot split", split, post(plainHost, "", split), header("https", plainHost, 443, ruleOpen, "")},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			e, _ := newTLSEnv(t)
			e.start(wire.ModeAllowlist)
			out := e.do(c.head, c.req)
			if status(t, out) != 403 || !strings.Contains(out, ReasonPlaceholder) {
				t.Fatalf("answer: %q", out)
			}
			if err := e.stop(); err != nil {
				t.Fatal(err)
			}
			if as := e.alerts(); len(as) != 1 || as[0].Kind != wire.AlertPlaceholderMisuse {
				t.Fatalf("alerts: %+v", as)
			}
			got := e.up.got()
			if strings.Contains(got, apiPlaceholder) || strings.Contains(got, gitPlaceholder) {
				t.Fatal("a placeholder reached the upstream")
			}
			if strings.HasSuffix(got, c.body[len(c.body)-10:]) {
				t.Fatal("the upstream got a complete request")
			}
		})
	}
}

// TestPlaceholderInBodyHeadRefused: a body placeholder does not lift any
// refusal of the head; nothing leaves. Over http the policy refuses a
// credential rule before the injector looks at a placeholder, so that case
// has no placeholder reason and no alert, as in TestHTTPWithSlot.
func TestPlaceholderInBodyHeadRefused(t *testing.T) {
	body := `{"k":"` + apiPlaceholder + `"}`
	tail := "\r\ncontent-length: " + itoa(len(body)) + "\r\n\r\n" + body
	auth := "\r\nauthorization: " + apiPrefix + apiPlaceholder
	cases := []struct {
		name, req string
		head      proxy.InjectorHeader
		misuse    bool
	}{
		{"other host", "POST / HTTP/1.1\r\nhost: " + plainHost + auth + tail, header("https", plainHost, 443, ruleOpen, ""), true},
		{"http to slot host", "POST /v1/m HTTP/1.1\r\nhost: " + apiHost + auth + tail, header("http", apiHost, 80, ruleAPI, ""), false},
		{"http no header", "POST /v1/m HTTP/1.1\r\nhost: " + apiHost + tail, header("http", apiHost, 80, ruleAPI, ""), false},
		{"target", "POST /v1/" + apiPlaceholder + " HTTP/1.1\r\nhost: " + apiHost + auth + tail, header("https", apiHost, 443, ruleAPI, apiSlot), true},
		{"second header", "POST /v1/m HTTP/1.1\r\nhost: " + apiHost + auth + "\r\nx-other: " + apiPlaceholder + tail, header("https", apiHost, 443, ruleAPI, apiSlot), true},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			e, _ := newTLSEnv(t)
			e.start(wire.ModeAllowlist)
			out := e.do(c.head, c.req)
			if !c.misuse {
				refused(t, e, out, 403, 0, "")
				return
			}
			if !strings.Contains(out, ReasonPlaceholder) {
				t.Fatalf("reason: %q", out)
			}
			refused(t, e, out, 403, 0, wire.AlertPlaceholderMisuse)
		})
	}
}

// TestPlaceholderInBodyToSlotHost: a body bound for the slot's own host, over
// https with the placeholder in the slot's header, passes byte for byte. Only
// the header is swapped; the body keeps its placeholder and never the secret.
func TestPlaceholderInBodyToSlotHost(t *testing.T) {
	for name, body := range map[string]string{
		"prefix": `{"text":"grep found avx_ph_ in the tree"}`,
		"full":   `{"text":"` + apiPlaceholder + `"}`,
		"upper":  `{"text":"` + strings.ToUpper(apiPlaceholder) + `"}`,
		"split":  strings.Repeat("a", 5000) + apiPlaceholder + strings.Repeat("b", 5000),
	} {
		t.Run(name, func(t *testing.T) {
			c := newCerts(t)
			var mu sync.Mutex
			var gotBody []byte
			var gotAuth string
			up := &upstream{cert: &c.good, answer: func(r *http.Request, b []byte) string {
				mu.Lock()
				gotBody, gotAuth = b, r.Header.Get("Authorization")
				mu.Unlock()
				return "HTTP/1.1 201 Created\r\ncontent-length: 2\r\n\r\nok"
			}}
			e := newEnv(t, up, envOptions{roots: c.roots})
			e.start(wire.ModeAllowlist)
			req := "POST /v1/messages HTTP/1.1\r\nhost: " + apiHost + "\r\nauthorization: " + apiPrefix + apiPlaceholder +
				"\r\ncontent-length: " + itoa(len(body)) + "\r\n\r\n" + body
			out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), req)
			if err := e.stop(); err != nil {
				t.Fatal(err)
			}
			if status(t, out) != 201 {
				t.Fatalf("answer: %q", out)
			}
			mu.Lock()
			defer mu.Unlock()
			if string(gotBody) != body {
				t.Fatalf("body changed: %d bytes, want %d", len(gotBody), len(body))
			}
			if gotAuth != apiPrefix+secretMarker {
				t.Fatal("the header does not hold the secret")
			}
			if bytes.Contains(gotBody, []byte(secretMarker)) {
				t.Fatal("the secret is in the body")
			}
			if as := e.alerts(); len(as) != 0 {
				t.Fatalf("alerts: %+v", as)
			}
		})
	}
}

// TestPlaceholderInBodyAnswerMasked: the answer to a request whose body held
// a placeholder still has the echoed secret masked.
func TestPlaceholderInBodyAnswerMasked(t *testing.T) {
	c := newCerts(t)
	answer := "key=" + secretMarker
	up := &upstream{cert: &c.good, answer: func(r *http.Request, _ []byte) string {
		v := r.Header.Get("Authorization")
		return "HTTP/1.1 200 OK\r\nx-echo: " + v + "\r\ncontent-length: " + itoa(len(answer)) + "\r\n\r\n" + answer
	}}
	e := newEnv(t, up, envOptions{roots: c.roots})
	e.start(wire.ModeAllowlist)
	body := `{"k":"` + apiPlaceholder + `"}`
	req := "POST /v1/messages HTTP/1.1\r\nhost: " + apiHost + "\r\nauthorization: " + apiPrefix + apiPlaceholder +
		"\r\ncontent-length: " + itoa(len(body)) + "\r\n\r\n" + body
	out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), req)
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	if status(t, out) != 200 {
		t.Fatalf("answer: %q", out)
	}
	if !strings.Contains(out, "x-echo: "+apiPrefix+"**********") {
		t.Fatal("header not masked")
	}
	if !strings.Contains(out, "key="+strings.Repeat("*", len(secretMarker))) {
		t.Fatal("body not masked")
	}
	// checkNoSecret ran in stop.
}

func itoa(n int) string { return strconv.Itoa(n) }

func TestForeignCredential(t *testing.T) {
	cases := map[string]string{
		"other key":    "GET /v1/x HTTP/1.1\r\nhost: " + apiHost + "\r\nauthorization: Bearer sk-real-key-0000\r\n\r\n",
		"second field": "GET /v1/x HTTP/1.1\r\nhost: " + apiHost + "\r\nauthorization: " + apiPrefix + apiPlaceholder + "\r\nx-api-key: sk-real-key-0000\r\n\r\n",
	}
	for name, req := range cases {
		t.Run(name, func(t *testing.T) {
			e, _ := newTLSEnv(t)
			e.start(wire.ModeAllowlist)
			st := e.srv.st.Load()
			// The second case needs a schema rule.
			r := st.pol.Rules[0]
			r.Schema = "anthropic-messages"
			st.pol.Rules[0] = r
			out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), req)
			refused(t, e, out, 403, 0, wire.AlertForeignCredential)
		})
	}
	t.Run("basic", func(t *testing.T) {
		e, _ := newTLSEnv(t)
		e.start(wire.ModeAllowlist)
		req := "GET /r HTTP/1.1\r\nhost: " + gitHost + "\r\nauthorization: " + gitBasic("kim", "ghp_realtoken") + "\r\n\r\n"
		out := e.do(header("https", gitHost, 443, ruleGit, gitSlot), req)
		refused(t, e, out, 403, 0, wire.AlertForeignCredential)
	})
}

// TestNoPlaceholderNoSecret: a credential rule with no credential field
// sends the request without any secret.
func TestNoPlaceholderNoSecret(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), "GET /v1/x HTTP/1.1\r\nhost: "+apiHost+"\r\n\r\n")
	refused(t, e, out, 200, 1, "")
}

func TestUpstreamCertificates(t *testing.T) {
	c := newCerts(t)
	for name, cert := range map[string]func() *upstream{
		"other name": func() *upstream { return &upstream{cert: &c.other} },
		"expired":    func() *upstream { return &upstream{cert: &c.expired} },
		"unknown CA": func() *upstream { return &upstream{cert: &c.unknown} },
		"plain http": func() *upstream { return &upstream{} },
	} {
		t.Run(name, func(t *testing.T) {
			up := cert()
			e := newEnv(t, up, envOptions{roots: c.roots})
			e.start(wire.ModeAllowlist)
			out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
			refused(t, e, out, 502, 1, "")
			if !strings.Contains(out, ReasonUpstreamTLS) {
				t.Fatalf("reason: %q", out)
			}
			if strings.Contains(up.got(), "authorization") {
				t.Fatal("request head sent over an unverified channel")
			}
		})
	}
}

// guardEnv uses the real GuardDial with a stubbed resolver, so a refused
// name never reaches the network.
func guardEnv(t *testing.T, answer []string, local []string, allow ...string) (*env, *int) {
	t.Helper()
	lookups := 0
	lookup := func(_ context.Context, _, _ string) ([]netip.Addr, error) {
		lookups++
		var out []netip.Addr
		for _, a := range answer {
			out = append(out, netip.MustParseAddr(a))
		}
		return out, nil
	}
	localAddrs := func() ([]netip.Addr, error) {
		var out []netip.Addr
		for _, a := range local {
			out = append(out, netip.MustParseAddr(a))
		}
		return out, nil
	}
	e := newEnv(t, nil, envOptions{dial: GuardDial, lookup: lookup, localAddrs: localAddrs})
	e.start(wire.ModeAllowlist, allow...)
	return e, &lookups
}

func TestGuardRefusesAddresses(t *testing.T) {
	cases := map[string]struct{ answer, local []string }{
		"private":  {answer: []string{"10.1.2.3"}},
		"mixed":    {answer: []string{"203.0.113.9", "192.168.1.4"}},
		"loopback": {answer: []string{"127.0.0.1"}},
		"own Mac":  {answer: []string{"203.0.113.9"}, local: []string{"203.0.113.9"}},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			e, lookups := guardEnv(t, c.answer, c.local)
			out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
			refused(t, e, out, 403, 0, "")
			if !strings.Contains(out, ReasonUpstreamRefused) || *lookups != 1 {
				t.Fatalf("reason: %q, lookups %d", out, *lookups)
			}
		})
	}
}

// TestDirectAddressGuard: an open-mode request to an address literal goes
// through the same guard.
func TestDirectAddressGuard(t *testing.T) {
	e, _ := guardEnv(t, nil, []string{"203.0.113.7"})
	// Switch the state to open mode.
	st := e.srv.st.Load()
	st.pol.Mode = "open"
	out := e.do(header("http", "203.0.113.7", 80, "", ""), "GET / HTTP/1.1\r\nhost: 203.0.113.7\r\n\r\n")
	refused(t, e, out, 403, 0, "")
	if !strings.Contains(out, ReasonUpstreamRefused) {
		t.Fatalf("reason: %q", out)
	}
}

// TestAllowPrivateOneRange: allowPrivate opens its range and nothing else.
// The dial checks with the run's guard and then uses a pipe, so no real
// connection is made.
func TestAllowPrivateOneRange(t *testing.T) {
	for name, c := range map[string]struct {
		addr string
		want int
	}{"inside": {"10.1.2.3", 200}, "outside": {"10.9.0.1", 403}, "other private": {"192.168.1.4", 403}} {
		t.Run(name, func(t *testing.T) {
			up := &upstream{}
			dial := func(ctx context.Context, g *netcheck.Guard, network, address string) (net.Conn, error) {
				addrs, err := g.LookupNetIP(ctx, "ip", plainHost)
				if err != nil {
					return nil, err
				}
				for _, a := range addrs {
					if err := g.Check(a); err != nil {
						return nil, err
					}
				}
				return up.dial(ctx, g, network, address)
			}
			lookup := func(context.Context, string, string) ([]netip.Addr, error) {
				return []netip.Addr{netip.MustParseAddr(c.addr)}, nil
			}
			e := newEnv(t, up, envOptions{dial: dial, lookup: lookup})
			e.start(wire.ModeAllowlist, "10.1.0.0/16")
			out := e.do(header("http", plainHost, 80, ruleOpen, ""), "GET / HTTP/1.1\r\nhost: "+plainHost+"\r\n\r\n")
			refused(t, e, out, c.want, up.dialCount(), "")
			if c.want == 403 && up.dialCount() != 0 {
				t.Fatal("dialled a closed range")
			}
		})
	}
}

// TestEchoedSecretMasked: an upstream that echoes the secret in a header, in
// the reason phrase and in the body gets it masked.
func TestEchoedSecretMasked(t *testing.T) {
	c := newCerts(t)
	body := strings.Repeat("x", 4090) + "key=" + secretMarker + " and " + base64.StdEncoding.EncodeToString([]byte("kim:"+basicMarker))
	up := &upstream{cert: &c.good, answer: func(r *http.Request, _ []byte) string {
		v := r.Header.Get("Authorization")
		return "HTTP/1.1 200 " + v + "\r\nx-echo: " + v + "\r\ncontent-length: " + itoa(len(body)) + "\r\n\r\n" + body
	}}
	e := newEnv(t, up, envOptions{roots: c.roots})
	e.start(wire.ModeAllowlist)
	out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
	req := "GET /r HTTP/1.1\r\nhost: " + gitHost + "\r\nauthorization: " + gitBasic("kim", gitPlaceholder) + "\r\n\r\n"
	out2 := e.do(header("https", gitHost, 443, ruleGit, gitSlot), req)
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	if status(t, out) != 200 || status(t, out2) != 200 {
		t.Fatalf("answers: %q / %q", out, out2)
	}
	if !strings.Contains(out, "x-echo: "+apiPrefix+"**********") {
		t.Fatalf("header not masked: %q", out[:200])
	}
	if !strings.Contains(out, "key="+strings.Repeat("*", len(secretMarker))) {
		t.Fatal("body not masked")
	}
	if !strings.Contains(out2, "Basic "+strings.Repeat("*", len(gitBasic("kim", basicMarker))-len("Basic "))) {
		t.Fatal("encoded basic pair not masked in the header")
	}
	// checkNoSecret ran in stop and covers both answers.
}

func TestConfigTwice(t *testing.T) {
	e := newEnv(t, nil, envOptions{})
	e.send(testConfig())
	e.send(testConfig())
	if err := e.wait(); !errors.Is(err, ErrSecondConfig) {
		t.Fatalf("err %v", err)
	}
}

func TestConfigAfterStart(t *testing.T) {
	e := newEnv(t, nil, envOptions{})
	e.start(wire.ModeAllowlist)
	e.send(testConfig())
	if err := e.wait(); !errors.Is(err, ErrSecondConfig) {
		t.Fatalf("err %v", err)
	}
	if e.srv.slots[apiSlot] != nil && len(e.srv.slots[apiSlot].secret) != 0 && string(e.srv.slots[apiSlot].secret) == secretMarker {
		t.Fatal("secret not wiped after the run ended")
	}
}

func TestStartBeforeConfig(t *testing.T) {
	e := newEnv(t, nil, envOptions{})
	e.send(testStart(wire.ModeAllowlist))
	if err := e.wait(); !errors.Is(err, ErrConfigFirst) {
		t.Fatalf("err %v", err)
	}
}

func TestAllowPrivateMustMatch(t *testing.T) {
	e := newEnv(t, nil, envOptions{})
	e.send(testConfig("10.1.0.0/16"))
	e.send(testStart(wire.ModeAllowlist))
	if err := e.wait(); err == nil {
		t.Fatal("start with another allowPrivate accepted")
	}
}

func TestRequestBeforeConfig(t *testing.T) {
	up := &upstream{}
	e := newEnv(t, up, envOptions{})
	out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
	if status(t, out) != 503 || up.dialCount() != 0 {
		t.Fatalf("answer %q dials %d", out, up.dialCount())
	}
	e.start(wire.ModeAllowlist)
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
}

func TestOtherRunAndBadHeader(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	h := header("https", apiHost, 443, ruleAPI, apiSlot)
	h.RunID = "run-2"
	out := e.do(h, apiGet)
	if status(t, out) != 400 || !strings.Contains(out, ReasonOtherRun) {
		t.Fatalf("other run: %q", out)
	}
	out = e.doRaw([]byte("XXXX garbage\r\n\r\n"))
	if strings.Contains(out, "200") {
		t.Fatalf("bad header: %q", out)
	}
	refused(t, e, "HTTP/1.1 403 x\r\ncontent-length: 0\r\n\r\n", 403, 0, "")
}

// TestHostMismatch: the request's host field must equal the header's.
func TestHostMismatch(t *testing.T) {
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	req := strings.Replace(apiGet, "host: "+apiHost, "host: "+gitHost, 1)
	out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), req)
	if status(t, out) == 200 {
		t.Fatalf("answer: %q", out)
	}
	refused(t, e, "HTTP/1.1 400 x\r\ncontent-length: 0\r\n\r\n", 400, 0, "")
}

func TestRedirectNotFollowed(t *testing.T) {
	c := newCerts(t)
	up := &upstream{cert: &c.good, answer: func(*http.Request, []byte) string {
		return "HTTP/1.1 302 Found\r\nlocation: https://" + gitHost + "/\r\ncontent-length: 0\r\n\r\n"
	}}
	e := newEnv(t, up, envOptions{roots: c.roots})
	e.start(wire.ModeAllowlist)
	out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	if status(t, out) != 302 || e.up.dialCount() != 1 {
		t.Fatalf("answer %q, dials %d", out, e.up.dialCount())
	}
}

func TestControlLost(t *testing.T) {
	e := newEnv(t, nil, envOptions{})
	e.start(wire.ModeAllowlist)
	_ = e.ctrl.Close()
	if err := e.wait(); !errors.Is(err, ErrControlLost) {
		t.Fatalf("err %v", err)
	}
	for _, sl := range e.srv.slots {
		for _, b := range sl.secret {
			if b != 0 {
				t.Fatal("secret not wiped")
			}
		}
	}
}

func TestStreamsLost(t *testing.T) {
	e := newEnv(t, nil, envOptions{})
	e.start(wire.ModeAllowlist)
	_ = e.src.Close()
	if err := e.wait(); !errors.Is(err, ErrStreamsLost) {
		t.Fatalf("err %v", err)
	}
}

// rotatedMarker is the secret a set-credential frame brings.
const rotatedMarker = "ROTATEDMARK-4b8e21"

// echoEnv serves answers that echo the authorization header the upstream got,
// so a test sees what was sent and that the answer is masked.
func echoEnv(t *testing.T) *env {
	t.Helper()
	c := newCerts(t)
	up := &upstream{cert: &c.good, answer: func(r *http.Request, _ []byte) string {
		v := r.Header.Get("Authorization")
		return "HTTP/1.1 200 OK\r\nx-echo: " + v + "\r\ncontent-length: 2\r\n\r\nok"
	}}
	return newEnv(t, up, envOptions{roots: c.roots})
}

// replaced waits until n set-credential frames were applied.
func (e *env) replaced(n int) {
	e.t.Helper()
	for deadline := time.Now().Add(5 * time.Second); strings.Count(string(e.logs.Bytes()), "credential replaced") < n; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			e.t.Fatalf("set-credential not applied; logs %s", e.logs.Bytes())
		}
	}
}

// noRotated asserts that the new secret is in no log line, record, answer or
// error.
func (e *env) noRotated(runErr error) {
	e.t.Helper()
	if bytes.Contains(e.logs.Bytes(), []byte(rotatedMarker)) || bytes.Contains(e.records.Bytes(), []byte(rotatedMarker)) {
		e.t.Fatal("the new secret is in a log line or a record")
	}
	if runErr != nil && strings.Contains(runErr.Error(), rotatedMarker) {
		e.t.Fatal("the new secret is in the error of Run")
	}
	for _, a := range e.answers {
		if bytes.Contains(a, []byte(rotatedMarker)) {
			e.t.Fatal("the new secret is in an answer to av-proxy")
		}
	}
}

func TestSetCredentialSwapsTheSecret(t *testing.T) {
	e := echoEnv(t)
	e.start(wire.ModeAllowlist)
	before := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
	if status(t, before) != 200 {
		t.Fatalf("request before the swap: %q", before)
	}
	e.srv.secretMu.RLock()
	old := e.srv.slots[apiSlot].secret
	e.srv.secretMu.RUnlock()
	gotBefore := e.up.got()

	e.send(wire.SetCredential{Slot: apiSlot, Secret: wire.NewSecret([]byte(rotatedMarker))})
	e.replaced(1)
	// The old secret is kept for the mask until the end of the run.
	if string(old) != secretMarker {
		t.Fatal("the old secret was changed during the run")
	}
	after := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
	if status(t, after) != 200 {
		t.Fatalf("request after the swap: %q", after)
	}
	// The answer echoes the new secret, masked.
	if !strings.Contains(after, "x-echo: "+apiPrefix+"**********") {
		t.Fatalf("answer not masked: %q", after)
	}
	// Other slots, hosts and rules are as they were.
	git := "GET /r HTTP/1.1\r\nhost: " + gitHost + "\r\nauthorization: " + gitBasic("kim", gitPlaceholder) + "\r\n\r\n"
	if status(t, e.do(header("https", gitHost, 443, ruleGit, gitSlot), git)) != 200 {
		t.Fatal("the git slot broke")
	}
	if out := e.do(header("https", plainHost, 443, ruleOpen, ""), "GET / HTTP/1.1\r\nhost: "+plainHost+"\r\nauthorization: "+apiPrefix+apiPlaceholder+"\r\n\r\n"); status(t, out) == 200 {
		t.Fatal("the placeholder went to a host the slot does not name")
	}
	if e.srv.st.Load().slotHost[apiSlot] != apiHost || e.srv.slots[apiSlot].prefix != apiPrefix || e.srv.slots[apiSlot].header != "authorization" {
		t.Fatal("the slot changed beyond its secret")
	}
	err := e.stop()
	if err != nil {
		t.Fatal(err)
	}
	e.noRotated(err)
	if !bytes.Equal(old, make([]byte, len(old))) {
		t.Fatal("the old secret was not wiped at the end of the run")
	}
	got := e.up.got()
	if !strings.Contains(gotBefore, "authorization: "+apiPrefix+secretMarker+"\r\n") {
		t.Fatalf("the request before the swap did not carry the old secret: %q", gotBefore)
	}
	afterSwap := got[len(gotBefore):]
	if !strings.Contains(afterSwap, "authorization: "+apiPrefix+rotatedMarker+"\r\n") {
		t.Fatalf("the request after the swap did not carry the new secret: %q", afterSwap)
	}
	if strings.Contains(afterSwap, secretMarker+"\r\n") {
		t.Fatal("the old secret was sent after the swap")
	}
	if !strings.Contains(string(e.logs.Bytes()), "slot="+apiSlot) {
		t.Fatalf("the log line does not name the slot: %s", e.logs.Bytes())
	}
}

// Requests in flight while the secret changes: each answer is masked with the
// secret its own request carried, and -race sees no data race.
func TestSetCredentialWhileRequestsRun(t *testing.T) {
	e := echoEnv(t)
	e.start(wire.ModeAllowlist)
	head, err := header("https", apiHost, 443, ruleAPI, apiSlot).Marshal()
	if err != nil {
		t.Fatal(err)
	}
	const workers, each, swaps = 4, 10, 20
	answers := make(chan string, workers*each)
	var wg sync.WaitGroup
	for w := 0; w < workers; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := 0; i < each; i++ {
				client, server := net.Pipe()
				e.src.ch <- server
				go func() { _, _ = client.Write(append(append([]byte(nil), head...), apiGet...)) }()
				_ = client.SetReadDeadline(time.Now().Add(10 * time.Second))
				out, _ := io.ReadAll(client)
				_ = client.Close()
				answers <- string(out)
			}
		}()
	}
	for i := 0; i < swaps; i++ {
		e.send(wire.SetCredential{Slot: apiSlot, Secret: wire.NewSecret([]byte(rotatedMarker + "-" + itoa(i)))})
	}
	e.replaced(swaps)
	wg.Wait()
	close(answers)
	for out := range answers {
		if status(t, out) != 200 || !strings.Contains(out, "x-echo: "+apiPrefix+"**********") {
			t.Fatalf("answer: %q", out)
		}
		e.answers = append(e.answers, []byte(out))
	}
	err = e.stop()
	if err != nil {
		t.Fatal(err)
	}
	e.noRotated(err)
}

// Security negative tests: a set-credential that names an unknown slot, that
// carries a bad secret, or that comes before the start fails the run, and the
// secret shows nowhere.
func TestSetCredentialRefused(t *testing.T) {
	frame := func(body string) []byte {
		return []byte(`{"version":1,"type":"set-credential","body":` + body + `}`)
	}
	afterStart := map[string]struct {
		raw  []byte
		msg  wire.Message
		slot string
	}{
		"unknown slot":       {msg: wire.SetCredential{Slot: "nosuchslot", Secret: wire.NewSecret([]byte(rotatedMarker))}, slot: "nosuchslot"},
		"secret placeholder": {msg: wire.SetCredential{Slot: apiSlot, Secret: wire.NewSecret([]byte(apiPlaceholder))}, slot: apiSlot},
		"empty secret":       {raw: frame(`{"slot":"api","secret":""}`)},
		"over-long secret":   {raw: frame(`{"slot":"api","secret":"` + strings.Repeat(rotatedMarker, wire.MaxCredentialBytes/len(rotatedMarker)+1) + `"}`)},
		"control byte":       {raw: frame(`{"slot":"api","secret":"` + rotatedMarker + `\r\nx-evil: 1"}`)},
	}
	for name, c := range afterStart {
		e := echoEnv(t)
		e.start(wire.ModeAllowlist)
		if c.msg != nil {
			e.send(c.msg)
		} else {
			go func() { _ = e.cw.WriteFrame(c.raw) }()
		}
		err := e.wait()
		if !errors.Is(err, ErrControlFrame) {
			t.Fatalf("%s: err %v", name, err)
		}
		e.noRotated(err)
		if c.slot != "" && !strings.Contains(string(e.logs.Bytes()), "set-credential refused") {
			t.Fatalf("%s: no log line; logs %s", name, e.logs.Bytes())
		}
		if c.slot != "" && !strings.Contains(string(e.logs.Bytes()), "slot="+c.slot) {
			t.Fatalf("%s: the log line does not name the slot", name)
		}
		if strings.Contains(string(e.logs.Bytes()), "credential replaced") {
			t.Fatalf("%s: a refused secret was taken", name)
		}
	}

	// Before the start: refused as any frame out of order.
	e := newEnv(t, nil, envOptions{})
	e.send(testConfig())
	e.send(wire.SetCredential{Slot: apiSlot, Secret: wire.NewSecret([]byte(rotatedMarker))})
	err := e.wait()
	if !errors.Is(err, ErrStartSecond) {
		t.Fatalf("before start: err %v", err)
	}
	e.noRotated(err)
	// Before the config.
	e = newEnv(t, nil, envOptions{})
	e.send(wire.SetCredential{Slot: apiSlot, Secret: wire.NewSecret([]byte(rotatedMarker))})
	err = e.wait()
	if !errors.Is(err, ErrConfigFirst) {
		t.Fatalf("before config: err %v", err)
	}
	e.noRotated(err)
}

// open sends one stream and returns the client end, for a test that reads the
// answer in parts. The caller closes it.
func (e *env) open(head proxy.InjectorHeader, raw string) net.Conn {
	e.t.Helper()
	b, err := head.Marshal()
	if err != nil {
		e.t.Fatal(err)
	}
	client, server := net.Pipe()
	e.src.ch <- server
	go func() { _, _ = client.Write(append(b, raw...)) }()
	_ = client.SetReadDeadline(time.Now().Add(10 * time.Second))
	return client
}

// readAll reads the rest of an answer from open and keeps it for checkNoSecret.
func (e *env) readAll(c net.Conn, prefix []byte) string {
	e.t.Helper()
	rest, _ := io.ReadAll(c)
	_ = c.Close()
	out := append(append([]byte(nil), prefix...), rest...)
	e.answers = append(e.answers, out)
	return string(out)
}

func noMarker(t *testing.T, where, out string, markers ...string) {
	t.Helper()
	for _, m := range append(markers, secretMarker, rotatedMarker) {
		if strings.Contains(out, m) {
			t.Fatalf("%s: a secret reached the client: %q", where, out)
		}
	}
}

// (a) The upstream holds its answer until a swap is applied, then echoes the
// old and the new secret. Neither reaches the client.
func TestSetCredentialAnswerHeldOverTheSwap(t *testing.T) {
	arrived, swapped := make(chan struct{}), make(chan struct{})
	c := newCerts(t)
	body := "old=" + secretMarker + " new=" + rotatedMarker
	up := &upstream{cert: &c.good, answer: func(*http.Request, []byte) string {
		close(arrived)
		<-swapped
		return "HTTP/1.1 200 " + rotatedMarker + "\r\nx-old: " + secretMarker + "\r\nx-new: " + rotatedMarker +
			"\r\ncontent-length: " + itoa(len(body)) + "\r\n\r\n" + body
	}}
	e := newEnv(t, up, envOptions{roots: c.roots})
	e.start(wire.ModeAllowlist)
	conn := e.open(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
	<-arrived
	e.send(wire.SetCredential{Slot: apiSlot, Secret: wire.NewSecret([]byte(rotatedMarker))})
	e.replaced(1)
	close(swapped)
	out := e.readAll(conn, nil)
	if status(t, out) != 200 || !strings.Contains(out, "x-new: "+strings.Repeat("*", len(rotatedMarker))) || !strings.Contains(out, "x-old: "+strings.Repeat("*", len(secretMarker))) {
		t.Fatalf("answer: %q", out)
	}
	noMarker(t, "held answer", out)
	err := e.stop()
	if err != nil {
		t.Fatal(err)
	}
	e.noRotated(err)
}

// (b) A streamed answer that began before the swap and echoes the old and the
// new secret after it is masked.
func TestSetCredentialStreamedAnswerOverTheSwap(t *testing.T) {
	swapped := make(chan struct{})
	c := newCerts(t)
	first := "first part\n"
	second := "old=" + secretMarker + " new=" + rotatedMarker + "\n"
	up := &upstream{cert: &c.good, write: func(w io.Writer, _ *http.Request) {
		_, _ = io.WriteString(w, "HTTP/1.1 200 OK\r\ncontent-length: "+itoa(len(first)+len(second))+"\r\n\r\n"+first)
		<-swapped
		_, _ = io.WriteString(w, second)
	}}
	e := newEnv(t, up, envOptions{roots: c.roots})
	e.start(wire.ModeAllowlist)
	conn := e.open(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
	// Read until the first part has reached the client: the answer began.
	var seen []byte
	buf := make([]byte, 4096)
	for !bytes.Contains(seen, []byte(first)) {
		n, err := conn.Read(buf)
		if err != nil {
			t.Fatalf("first part: %v (%q)", err, seen)
		}
		seen = append(seen, buf[:n]...)
	}
	e.send(wire.SetCredential{Slot: apiSlot, Secret: wire.NewSecret([]byte(rotatedMarker))})
	e.replaced(1)
	close(swapped)
	out := e.readAll(conn, seen)
	if !strings.Contains(out, "old="+strings.Repeat("*", len(secretMarker))) || !strings.Contains(out, "new="+strings.Repeat("*", len(rotatedMarker))) {
		t.Fatalf("answer not masked: %q", out)
	}
	noMarker(t, "streamed answer", out)
	err := e.stop()
	if err != nil {
		t.Fatal(err)
	}
	e.noRotated(err)
}

// (c) An answer to a request after the swap that echoes the old secret is
// masked.
func TestSetCredentialOldSecretMaskedAfterTheSwap(t *testing.T) {
	c := newCerts(t)
	body := "old=" + secretMarker
	up := &upstream{cert: &c.good, answer: func(*http.Request, []byte) string {
		return "HTTP/1.1 200 OK\r\nx-old: " + apiPrefix + secretMarker + "\r\ncontent-length: " + itoa(len(body)) + "\r\n\r\n" + body
	}}
	e := newEnv(t, up, envOptions{roots: c.roots})
	e.start(wire.ModeAllowlist)
	e.send(wire.SetCredential{Slot: apiSlot, Secret: wire.NewSecret([]byte(rotatedMarker))})
	e.replaced(1)
	out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
	if status(t, out) != 200 || !strings.Contains(out, "x-old: "+apiPrefix+strings.Repeat("*", len(secretMarker))) || !strings.Contains(out, "old="+strings.Repeat("*", len(secretMarker))) {
		t.Fatalf("answer: %q", out)
	}
	noMarker(t, "answer after the swap", out)
	err := e.stop()
	if err != nil {
		t.Fatal(err)
	}
	e.noRotated(err)
}

// (d) The cap: after 17 swaps the slot keeps the 16 newest past secrets, an
// answer that echoes any of them is masked, and the oldest is wiped.
func TestSetCredentialPastSecretsCap(t *testing.T) {
	const swaps = MaxPastSecrets + 1
	rotated := func(i int) string { return rotatedMarker + "-" + itoa(i) }
	c := newCerts(t)
	var body strings.Builder
	for i := 0; i < swaps; i++ {
		body.WriteString(rotated(i) + "\n")
	}
	up := &upstream{cert: &c.good, answer: func(*http.Request, []byte) string {
		return "HTTP/1.1 200 OK\r\ncontent-length: " + itoa(body.Len()) + "\r\n\r\n" + body.String()
	}}
	e := newEnv(t, up, envOptions{roots: c.roots})
	e.start(wire.ModeAllowlist)
	e.srv.secretMu.RLock()
	first := e.srv.slots[apiSlot].secret
	e.srv.secretMu.RUnlock()
	for i := 0; i < swaps; i++ {
		e.send(wire.SetCredential{Slot: apiSlot, Secret: wire.NewSecret([]byte(rotated(i)))})
	}
	e.replaced(swaps)
	// A swap to a secret the slot holds already stores no duplicate.
	e.send(wire.SetCredential{Slot: apiSlot, Secret: wire.NewSecret([]byte(rotated(swaps - 1)))})
	e.send(wire.SetCredential{Slot: apiSlot, Secret: wire.NewSecret([]byte(rotated(swaps - 1)))})
	e.replaced(swaps + 2)
	e.srv.secretMu.RLock()
	past := make([]string, 0, len(e.srv.slots[apiSlot].past))
	for _, p := range e.srv.slots[apiSlot].past {
		past = append(past, string(p))
	}
	e.srv.secretMu.RUnlock()
	if len(past) != MaxPastSecrets || past[0] != rotated(0) || past[len(past)-1] != rotated(swaps-2) {
		t.Fatalf("past secrets: %d", len(past))
	}
	if !bytes.Equal(first, make([]byte, len(first))) {
		t.Fatal("the dropped oldest secret was not wiped")
	}
	out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
	if status(t, out) != 200 || strings.Count(out, strings.Repeat("*", len(rotated(0)))) != swaps {
		t.Fatalf("answer: %q", out)
	}
	noMarker(t, "cap", out)
	err := e.stop()
	if err != nil {
		t.Fatal(err)
	}
	e.noRotated(err)
}
