package inject

import (
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// The injector decides again on both readings of an encoded
// slash. The secret goes out only when the credential's rule covers both, and
// the target keeps its bytes.
func TestEncodedSlashSecretOnlyInsideTheRule(t *testing.T) {
	get := func(target string) string { return strings.Replace(apiGet, "GET /v1/models ", "GET "+target+" ", 1) }
	if get("/x") == apiGet {
		t.Fatal("apiGet has another target than this test expects")
	}
	e, _ := newTLSEnv(t)
	e.start(wire.ModeAllowlist)
	if out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), get("/v1/a%2fb")); status(t, out) != 200 {
		t.Fatalf("answer: %q", out)
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	got := e.up.got()
	if !strings.HasPrefix(got, "GET /v1/a%2fb HTTP/1.1\r\n") || !strings.Contains(got, secretMarker) {
		t.Fatalf("upstream got %q", got)
	}
	for target, want := range map[string]int{
		"/v1%2fmodels": 403, "/v1%2Fa/b": 403, "/v1/a%2f..%2f..%2fadmin": 400, "/v1/a%252fb": 400, "/v1/a%5cb": 400,
	} {
		for _, mode := range []string{wire.ModeAllowlist, wire.ModeOpen} {
			t.Run(mode+" "+target, func(t *testing.T) {
				e, _ := newTLSEnv(t)
				e.start(mode)
				refused(t, e, e.do(header("https", apiHost, 443, ruleAPI, apiSlot), get(target)), want, 0, "")
			})
		}
	}
}
