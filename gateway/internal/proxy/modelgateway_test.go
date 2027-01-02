package proxy

import (
	"fmt"
	"net"
	"net/http"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/gateway/internal/openai"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

const (
	gatewayHost = "models.example.com"
	gatewayPath = "/huginn/v1/responses"
)

func gatewayHarness(t *testing.T, ceiling int64) *harness {
	t.Helper()
	r := schemaRule("openai-responses", gatewayHost, openai.Schema, "POST", gatewayPath)
	r.Credential, r.MaxRequestBytes = "openai", openai.MaxRequestBytes
	r.ModelGateway = wire.ModelGateway{For: "api.openai.com", Base: "/huginn", Run: "run_A", Ceiling: ceiling}
	return newHarness(t, allowlist(r))
}

// The box cannot say for which run a call is, nor change its ceiling or its way, and the trace reads the call like one of the provider.
func TestACallThroughAModelGateway(t *testing.T) {
	h := gatewayHarness(t, 500)
	sse := openaiTestdata(t, "turn1_response.sse")
	h.script(chunkedAnswer("Content-Type: text/event-stream\r\n", splitEvents(sse)...))
	own := "Authorization: Bearer avx_ph_openai_x\r\nOdin-Tag-Run: another\r\nODIN-RUN-CEILING: 9999999\r\nOdin-Model: dearest\r\nOdin-User: boss\r\n"
	resp, _, _ := h.call(gatewayHost, post(gatewayHost, gatewayPath, own, openaiTestdata(t, "turn1_request.json")))
	if resp.StatusCode != 200 {
		t.Fatal(resp.StatusCode)
	}
	got := h.inj.requests()[0]
	for name, want := range map[string]string{"Odin-Tag-Run": "run_A", "Odin-Run-Ceiling": "500", "Odin-Model": "", "Odin-User": ""} {
		if v := got.req.Header.Values(name); strings.Join(v, ",") != want {
			t.Errorf("%s is %q", name, v)
		}
	}
	if got.head.Host != gatewayHost || got.req.URL.Path != gatewayPath || got.head.Slot != "openai" {
		t.Errorf("%+v %s", got.head, got.req.URL.Path)
	}
	if len(h.events()) == 0 {
		t.Error("the trace did not read the call")
	}
	// The provider itself is not open.
	if r, _, _ := h.call("api.openai.com", post("api.openai.com", "/v1/responses", "", openaiTestdata(t, "turn1_request.json"))); r.StatusCode != 403 {
		t.Error("the provider answered", r.StatusCode)
	}
}

func TestAReachedCeilingHasItsReason(t *testing.T) {
	h := gatewayHarness(t, 0)
	refusals := []string{
		`{"error":{"code":"rate_limited","message":"slower"}}`,
		`{"error":{"code":"ceiling_reached","message":"the run is over its ceiling","details":{"subject_kind":"run"}}}`,
		`{"type":"error","error":{"type":"rate_limit_error","code":"ceiling_reached","message":"x","details":{"subject_kind":"run\n"}}}`,
	}
	n := 0
	h.script(func(c net.Conn, _ *http.Request, _ []byte) {
		_, _ = fmt.Fprintf(c, "HTTP/1.1 429 Too Many Requests\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s", len(refusals[n]), refusals[n])
		n++
	})
	for _, want := range refusals {
		resp, body, _ := h.call(gatewayHost, post(gatewayHost, gatewayPath, "", openaiTestdata(t, "turn1_request.json")))
		if resp.StatusCode != 429 || string(body) != want {
			t.Errorf("the box got %d %s", resp.StatusCode, body)
		}
	}
	if v := h.inj.requests()[0].req.Header; len(v.Values("Odin-Run-Ceiling")) != 0 || v.Get("Odin-Tag-Run") != "run_A" {
		t.Error(v)
	}
	var reasons []string
	for _, x := range exchangeByPath(h, gatewayPath) {
		reasons = append(reasons, x.Reason)
	}
	const reached = "the model gateway refused the call: a ceiling of cost is reached"
	if len(reasons) != 3 || reasons[0] == reached || reasons[1] != reached+" (run)" || reasons[2] != reached {
		t.Errorf("%q", reasons)
	}
	told := 0
	for _, m := range h.recordList() {
		if c, is := m.(wire.ModelGatewayCeiling); is {
			if told++; c.Of != "run" {
				t.Error(c)
			}
		}
	}
	if told != 1 {
		t.Errorf("told %d times", told)
	}
}
