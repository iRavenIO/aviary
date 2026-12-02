package inject

import (
	"context"
	"encoding/base64"
	"errors"
	"net"
	"net/http"
	"net/netip"
	"strconv"
	"strings"
	"testing"

	"gitlab.com/koushamad/aviary/gateway/internal/netcheck"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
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

// TestPlaceholderInBody: the head may leave, but the body fails before the
// placeholder is passed on, and the upstream never sees it.
func TestPlaceholderInBody(t *testing.T) {
	for name, body := range map[string]string{
		"plain": `{"k":"` + apiPlaceholder + `"}`,
		"split": strings.Repeat("a", 5000) + gitPlaceholder + strings.Repeat("b", 5000),
	} {
		t.Run(name, func(t *testing.T) {
			e, _ := newTLSEnv(t)
			e.start(wire.ModeAllowlist)
			req := "POST /v1/messages HTTP/1.1\r\nhost: " + apiHost + "\r\nauthorization: " + apiPrefix + apiPlaceholder +
				"\r\ncontent-length: " + itoa(len(body)) + "\r\n\r\n" + body
			out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), req)
			if status(t, out) != 403 {
				t.Fatalf("answer: %q", out)
			}
			if err := e.stop(); err != nil {
				t.Fatal(err)
			}
			if as := e.alerts(); len(as) != 1 || as[0].Kind != wire.AlertPlaceholderMisuse {
				t.Fatalf("alerts: %+v", as)
			}
			// The head (with the secret, on its own host) may have left; the
			// placeholder and a complete body never do.
			got := e.up.got()
			if strings.Contains(got, apiPlaceholder) || strings.Contains(got, gitPlaceholder) {
				t.Fatal("a placeholder reached the upstream")
			}
			if strings.HasSuffix(got, body[len(body)-10:]) {
				t.Fatal("the upstream got a complete request")
			}
		})
	}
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
			// The second case needs a schema rule (spec 7.8).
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
	if !strings.Contains(out, "x-echo: "+apiPrefix+apiPlaceholder) {
		t.Fatalf("header not masked with the placeholder: %q", out[:200])
	}
	if !strings.Contains(out, "key="+strings.Repeat("*", len(secretMarker))) {
		t.Fatal("body not masked")
	}
	if !strings.Contains(out2, gitBasic("kim", gitPlaceholder)) {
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
