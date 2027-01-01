package proxy

import (
	"bytes"
	"compress/gzip"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/andybalholm/brotli"
	"github.com/klauspost/compress/zstd"

	"github.com/iRavenIO/aviary/gateway/internal/streamread"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

func gzipped(t *testing.T, text string) string {
	t.Helper()
	var b bytes.Buffer
	w := gzip.NewWriter(&b)
	if _, err := io.WriteString(w, text); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	return b.String()
}

func zstdOf(t *testing.T, text string, options ...zstd.EOption) string {
	t.Helper()
	w, err := zstd.NewWriter(nil, options...)
	if err != nil {
		t.Fatal(err)
	}
	return string(w.EncodeAll([]byte(text), nil))
}

func brotliOf(t *testing.T, text string) string {
	t.Helper()
	var b bytes.Buffer
	w := brotli.NewWriter(&b)
	if _, err := io.WriteString(w, text); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	return b.String()
}

const gzipHead = "X-Api-Key: " + placeholder + "\r\nContent-Encoding: gzip\r\n"

// What is checked is what the server opens: it gets the bytes that were sent, with their encoding, and the record has the
// prompt of the call.
func TestACompressedModelRequestIsCheckedAndSentAsItCame(t *testing.T) {
	h := newHarness(t, allowlist(modelRule()))
	h.script(rawAnswer("200 OK", "Content-Type: application/json\r\n", []byte(`{"type":"message","model":"claude-x","content":[]}`)))
	sent := gzipped(t, validMessages)
	resp, _ := modelRequest(t, h, sent, gzipHead)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status %d: %s", resp.StatusCode, bodyOf(resp))
	}
	got := h.inj.requests()
	if len(got) != 1 || string(got[0].body) != sent || got[0].req.Header.Get("Content-Encoding") != "gzip" ||
		got[0].req.ContentLength != int64(len(sent)) {
		t.Fatalf("injector got %+v", got)
	}
	opened, err := gzip.NewReader(bytes.NewReader(got[0].body))
	if err != nil {
		t.Fatal(err)
	}
	if text, err := io.ReadAll(opened); err != nil || string(text) != validMessages {
		t.Fatalf("the server opens %q, %v", text, err)
	}
	if held := h.srv.bodies.held(); held != 0 {
		t.Errorf("the budget holds %d after the exchange", held)
	}
	h.checkOrder()
	var texts strings.Builder
	for _, e := range h.events() {
		texts.WriteString(e.Summary + "\n" + e.Text + "\n")
	}
	if s := texts.String(); !strings.Contains(s, "hi\n") || strings.Contains(s, "Unrecognized") {
		t.Errorf("the record has no prompt: %s", s)
	}
}

func TestAZstdOrBrotliModelRequestIsCheckedAndSentAsItCame(t *testing.T) {
	bad := strings.Replace(validMessages, "{", `{"container":"c1",`, 1)
	for coding, c := range map[string]struct {
		good, bad string
		server    func(io.Reader) (io.Reader, error)
	}{
		"zstd": {zstdOf(t, validMessages), zstdOf(t, bad), func(r io.Reader) (io.Reader, error) { return zstd.NewReader(r) }},
		"br":   {brotliOf(t, validMessages), brotliOf(t, bad), func(r io.Reader) (io.Reader, error) { return brotli.NewReader(r), nil }},
	} {
		t.Run(coding, func(t *testing.T) {
			head := "X-Api-Key: " + placeholder + "\r\nContent-Encoding: " + coding + "\r\n"
			h := newHarness(t, allowlist(modelRule()))
			h.script(rawAnswer("200 OK", "Content-Type: application/json\r\n", []byte(`{"type":"message","model":"claude-x","content":[]}`)))
			if resp, _ := modelRequest(t, h, c.good, head); resp.StatusCode != http.StatusOK {
				t.Fatalf("status %d: %s", resp.StatusCode, bodyOf(resp))
			}
			got := h.inj.requests()
			if len(got) != 1 || string(got[0].body) != c.good || got[0].req.Header.Get("Content-Encoding") != coding {
				t.Fatalf("injector got %+v", got)
			}
			opened, err := c.server(bytes.NewReader(got[0].body))
			if err != nil {
				t.Fatal(err)
			}
			if text, err := io.ReadAll(opened); err != nil || string(text) != validMessages {
				t.Fatalf("the server opens %q, %v", text, err)
			}
			h.checkOrder()
			var texts strings.Builder
			for _, e := range h.events() {
				texts.WriteString(e.Text + "\n")
			}
			if !strings.Contains(texts.String(), "hi\n") {
				t.Errorf("the record has no prompt: %s", texts.String())
			}
			resp, _ := modelRequest(t, h, c.bad, head)
			if resp.StatusCode != http.StatusForbidden || len(h.inj.requests()) != 1 {
				t.Fatalf("a field that is not allowed: status %d", resp.StatusCode)
			}
			mustContain(t, bodyOf(resp), "container")
			if held := h.srv.bodies.held(); held != 0 {
				t.Errorf("the budget holds %d after the exchanges", held)
			}
		})
	}
}

// The window of a body takes budget while the body is opened, and gives it back.
func TestTheWindowTakesBudget(t *testing.T) {
	var s strings.Builder
	for i := 0; s.Len() < 2<<20; i++ {
		s.WriteString(strconv.Itoa(i * i))
	}
	text := s.String()
	sent := zstdOf(t, text, zstd.WithWindowSize(1<<20))
	if got := streamread.Window("zstd", []byte(sent)); got != 1<<20 {
		t.Fatalf("a window of %d", got)
	}
	const limit = 4 << 20
	// The buffer of the body doubles from 2 to 4 MiB; the window comes on top.
	b := newBudget(7 << 20)
	body, held, err := openBudgeted("zstd", []byte(sent), limit, b, time.Second, 0)
	if err != nil || string(body) != text || b.held() != held {
		t.Fatalf("%d bytes, the caller has %d and the budget %d, %v", len(body), held, b.held(), err)
	}
	b = newBudget(1<<20 - 1)
	if _, _, err := openBudgeted("zstd", []byte(sent), limit, b, 50*time.Millisecond, 0); !errors.Is(err, errNoBudget) || b.held() != 0 {
		t.Fatalf("%v, the budget holds %d", err, b.held())
	}
}

func TestACompressedModelRequestIsRefused(t *testing.T) {
	good := gzipped(t, validMessages)
	for name, c := range map[string]struct{ body, want string }{
		"a field that is not allowed": {gzipped(t, strings.Replace(validMessages, "{", `{"container":"c1",`, 1)), "container"},
		"a second member":             {good + gzipped(t, `{"container":"c1"}`), "bytes follow its end"},
		"bytes after the end":         {good + " ", "bytes follow its end"},
		"cut short":                   {good[:len(good)-4], "it cannot be opened"},
		"no gzip at all":              {validMessages, "it cannot be opened"},
		"far too much":                {gzipped(t, strings.Repeat(" ", 16<<20)+validMessages), "times its size"},
	} {
		t.Run(name, func(t *testing.T) {
			r := modelRule()
			r.MaxRequestBytes = 32 << 20
			h := newHarness(t, allowlist(r))
			resp, _ := modelRequest(t, h, c.body, gzipHead)
			if resp.StatusCode != http.StatusForbidden {
				t.Fatalf("status %d", resp.StatusCode)
			}
			mustContain(t, bodyOf(resp), "Aviary", c.want)
			if ex := h.exchanges(); len(ex) != 1 || ex[0].Decision != wire.DecisionBlocked || !strings.Contains(ex[0].Reason, c.want) {
				t.Errorf("exchanges %+v", ex)
			}
			if n := len(h.inj.requests()); n != 0 {
				t.Errorf("injector got %d requests", n)
			}
			if held := h.srv.bodies.held(); held != 0 {
				t.Errorf("the budget holds %d after the exchange", held)
			}
		})
	}
}

// The limit of a rule counts for the opened body too, and a placeholder inside a compressed one is found.
func TestTheLimitsHoldForTheOpenedBody(t *testing.T) {
	t.Run("the rule's limit", func(t *testing.T) {
		r := modelRule()
		limit := int64(len(validMessages) + 50)
		r.MaxRequestBytes = limit
		h := newHarness(t, allowlist(r))
		long := strings.Replace(validMessages, "hi", strings.Repeat("h", 400), 1)
		if sent := gzipped(t, long); int64(len(sent)) > limit {
			t.Fatalf("%d bytes are sent", len(sent))
		}
		resp, _ := modelRequest(t, h, gzipped(t, long), gzipHead)
		if resp.StatusCode != http.StatusForbidden || len(h.inj.requests()) != 0 {
			t.Fatalf("status %d", resp.StatusCode)
		}
	})
	t.Run("the budget", func(t *testing.T) {
		h := newHarness(t, allowlist(modelRule()), smallBudget(600, 50*time.Millisecond))
		long := strings.Replace(validMessages, "hi", strings.Repeat("h", 4000), 1)
		resp, _ := modelRequest(t, h, gzipped(t, long), gzipHead)
		if resp.StatusCode != http.StatusServiceUnavailable || h.srv.bodies.held() != 0 {
			t.Fatalf("status %d, the budget holds %d", resp.StatusCode, h.srv.bodies.held())
		}
	})
	t.Run("a placeholder", func(t *testing.T) {
		r := modelRule()
		r.Credential = ""
		h := newHarness(t, allowlist(r))
		resp, _ := modelRequest(t, h, gzipped(t, strings.Replace(validMessages, "hi", placeholder, 1)), "Content-Encoding: gzip\r\n")
		if al := h.alerts(); resp.StatusCode != http.StatusForbidden || len(al) != 1 || al[0].Kind != wire.AlertPlaceholderMisuse {
			t.Fatalf("status %d, alerts %+v", resp.StatusCode, al)
		}
	})
}
