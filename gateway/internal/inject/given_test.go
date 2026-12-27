package inject

import (
	"bytes"
	"compress/gzip"
	"errors"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// givenConfig is testConfig with the api slot given: its value comes from a file.
func givenConfig() wire.InjectorConfig {
	cfg := testConfig()
	cfg.Credentials = cfg.Credentials[1:]
	cfg.Given = []wire.GivenCredential{{Slot: apiSlot, Header: "authorization", Prefix: apiPrefix, Placeholder: apiPlaceholder}}
	return cfg
}

func givenEnv(t *testing.T, up *upstream, value []byte) *env {
	t.Helper()
	c := newCerts(t)
	up.cert = &c.good
	e := newEnv(t, up, envOptions{roots: c.roots, given: map[string][]byte{apiSlot: value}})
	e.send(givenConfig())
	e.send(testStart(wire.ModeAllowlist))
	deadline := time.Now().Add(5 * time.Second)
	for e.srv.st.Load() == nil {
		if time.Now().After(deadline) {
			t.Fatal("injector did not start")
		}
		time.Sleep(time.Millisecond)
	}
	return e
}

// TestGivenSlot: a given slot swaps, masks and is wiped as one of the frame.
func TestGivenSlot(t *testing.T) {
	up := &upstream{answer: func(r *http.Request, _ []byte) string {
		v := strings.TrimPrefix(r.Header.Get("Authorization"), apiPrefix)
		body := v
		for _, enc := range encoders {
			body += ";" + enc(v)
		}
		return "HTTP/1.1 200 OK\r\nx-echo: " + pctEnc(v) + "\r\ncontent-length: " + itoa(len(body)) + "\r\n\r\n" + body
	}}
	value := []byte(oddSecret)
	e := givenEnv(t, up, value)
	out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
	sl := e.srv.slots[apiSlot]
	if sl == nil {
		t.Fatal("no slot was made for the given entry")
	}
	held := sl.secret
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	if status(t, out) != 200 || !strings.Contains(up.got(), "authorization: "+apiPrefix+oddSecret+"\r\n") {
		t.Fatalf("not swapped in: status of %q", out[:20])
	}
	noOddSecret(t, e)
	zero := make([]byte, len(oddSecret))
	if !bytes.Equal(value, zero) {
		t.Error("the value of the configuration is not wiped")
	}
	if !bytes.Equal(held, zero) {
		t.Error("the slot's secret is not wiped at the end")
	}
}

func TestGivenSlotRefusesPlaceholderElsewhere(t *testing.T) {
	for name, c := range map[string]struct {
		scheme, host string
		port         int
		rule, slot   string
		req          string
		status       int
		alert        string
	}{
		"other header": {"https", apiHost, 443, ruleAPI, apiSlot,
			"GET /v1/x HTTP/1.1\r\nhost: " + apiHost + "\r\nx-other: " + apiPlaceholder + "\r\n\r\n", 403, wire.AlertPlaceholderMisuse},
		"address": {"https", apiHost, 443, ruleAPI, apiSlot,
			"GET /v1/x?k=" + apiPlaceholder + " HTTP/1.1\r\nhost: " + apiHost + "\r\n\r\n", 403, wire.AlertPlaceholderMisuse},
		"other host": {"https", plainHost, 443, ruleOpen, "",
			"GET / HTTP/1.1\r\nhost: " + plainHost + "\r\nauthorization: " + apiPrefix + apiPlaceholder + "\r\n\r\n", 403, wire.AlertPlaceholderMisuse},
		"plain HTTP": {"http", apiHost, 80, ruleAPI, "", apiGet, 403, ""},
		"other port": {"https", apiHost, 8443, ruleAPI, apiSlot, strings.Replace(apiGet, apiHost, apiHost+":8443", 1), 403, ""},
	} {
		t.Run(name, func(t *testing.T) {
			up := &upstream{}
			e := givenEnv(t, up, []byte(secretMarker))
			out := e.do(header(c.scheme, c.host, c.port, c.rule, c.slot), c.req)
			refused(t, e, out, c.status, 0, c.alert)
		})
	}
	t.Run("body to another host", func(t *testing.T) {
		up := &upstream{}
		e := givenEnv(t, up, []byte(secretMarker))
		e.do(header("https", plainHost, 443, ruleOpen, ""), "POST / HTTP/1.1\r\nhost: "+plainHost+
			"\r\ncontent-length: "+itoa(len(apiPlaceholder))+"\r\n\r\n"+apiPlaceholder)
		if err := e.stop(); err != nil {
			t.Fatal(err)
		}
		if got := up.got(); strings.Contains(got, apiPlaceholder) || strings.Contains(got, secretMarker) {
			t.Fatal("the placeholder or the secret reached the upstream")
		}
	})
}

func TestGivenSlotCompressedAnswerRefused(t *testing.T) {
	up := &upstream{answer: func(r *http.Request, _ []byte) string {
		var z bytes.Buffer
		w := gzip.NewWriter(&z)
		_, _ = w.Write([]byte(r.Header.Get("Authorization")))
		_ = w.Close()
		return "HTTP/1.1 200 OK\r\ncontent-encoding: gzip\r\ncontent-length: " + itoa(z.Len()) + "\r\n\r\n" + z.String()
	}}
	e := givenEnv(t, up, []byte(oddSecret))
	out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	if status(t, out) != http.StatusBadGateway || !strings.Contains(out, ReasonCompressedAnswer) {
		t.Fatalf("answer %q", out)
	}
	noOddSecret(t, e)
}

// TestGivenRefused: a missing, extra or bad value stops the start, and the
// error holds no value.
func TestGivenRefused(t *testing.T) {
	ok := []byte(secretMarker)
	for name, c := range map[string]struct {
		cfg    wire.InjectorConfig
		values map[string][]byte
	}{
		"no value at all":      {givenConfig(), nil},
		"a value of another":   {givenConfig(), map[string][]byte{"other": ok}},
		"a value nobody named": {givenConfig(), map[string][]byte{apiSlot: ok, "other": []byte(secretMarker + "-2")}},
		"a value of a frame's": {givenConfig(), map[string][]byte{apiSlot: ok, gitSlot: []byte(secretMarker + "-2")}},
		"no given slot":        {testConfig(), map[string][]byte{"other": ok}},
		"empty":                {givenConfig(), map[string][]byte{apiSlot: {}}},
		"a line end":           {givenConfig(), map[string][]byte{apiSlot: []byte(secretMarker + "\n")}},
		"a second line":        {givenConfig(), map[string][]byte{apiSlot: []byte(secretMarker + "\r\nx-evil: 1")}},
		"a NUL":                {givenConfig(), map[string][]byte{apiSlot: []byte(secretMarker + "\x00")}},
		"too long":             {givenConfig(), map[string][]byte{apiSlot: []byte(strings.Repeat(secretMarker, wire.MaxCredentialBytes/len(secretMarker)+1))}},
		"the placeholder":      {givenConfig(), map[string][]byte{apiSlot: []byte(apiPlaceholder)}},
	} {
		t.Run(name, func(t *testing.T) {
			e := newEnv(t, nil, envOptions{given: c.values})
			e.send(c.cfg)
			select {
			case err := <-e.runErr:
				if !errors.Is(err, ErrControlFrame) {
					t.Fatalf("err %v", err)
				}
				if strings.Contains(err.Error(), "SECRETMA") || strings.Contains(err.Error(), apiPlaceholder) ||
					bytes.Contains(e.logs.Bytes(), []byte("SECRETMA")) || bytes.Contains(e.records.Bytes(), []byte("SECRETMA")) {
					t.Error("a value is in an error, the log or a record")
				}
			case <-time.After(5 * time.Second):
				t.Fatal("the start was not refused")
			}
		})
	}
}
