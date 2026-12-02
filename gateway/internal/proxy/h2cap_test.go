package proxy

import (
	"context"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// B1-1: HTTP/2 requests over the run-wide cap get 503 at once, the
// requests that hold the cap finish, and the cap is free afterwards.
func TestH2RequestCap(t *testing.T) {
	const capN = 2
	h := newHarness(t, allowlist(rule("api", "api.example.com")),
		func(c *Config) { c.H2Requests = capN })
	cc, id := newH2Client(t, h, "api.example.com")

	// capN requests whose bodies stay open hold the cap.
	type result struct {
		status int
		body   string
		err    error
	}
	writers := make([]*io.PipeWriter, capN)
	results := make(chan result, capN)
	for i := range capN {
		pr, pw := io.Pipe()
		writers[i] = pw
		go func() {
			ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
			defer cancel()
			req, _ := http.NewRequestWithContext(ctx, "POST", "https://api.example.com/v1/x", pr)
			resp, err := cc.tr.RoundTrip(req)
			if err != nil {
				results <- result{err: err}
				return
			}
			b, _ := io.ReadAll(resp.Body)
			_ = resp.Body.Close()
			results <- result{status: resp.StatusCode, body: string(b)}
		}()
		if _, err := io.WriteString(pw, "part"); err != nil {
			t.Fatal(err)
		}
	}
	deadline := time.Now().Add(5 * time.Second)
	for len(h.srv.h2Slots) != capN {
		if time.Now().After(deadline) {
			t.Fatalf("cap holds %d, want %d", len(h.srv.h2Slots), capN)
		}
		time.Sleep(5 * time.Millisecond)
	}

	// The extra requests are refused at once.
	for range 3 {
		start := time.Now()
		resp := h2Do(t, cc, "GET", "https://api.example.com/v1/y", "", nil)
		if resp.StatusCode != http.StatusServiceUnavailable {
			t.Fatalf("extra request: status %d, want 503", resp.StatusCode)
		}
		mustContain(t, bodyOf(resp), "Aviary", ReasonH2Busy)
		if d := time.Since(start); d > 2*time.Second {
			t.Fatalf("refusal took %v", d)
		}
	}
	if n := h.srv.h2Busy.Load(); n != 3 {
		t.Fatalf("refused count %d, want 3", n)
	}

	// The earlier requests finish.
	for _, pw := range writers {
		_ = pw.Close()
	}
	for range capN {
		r := <-results
		if r.err != nil || r.status != 200 || r.body != "ok" {
			t.Fatalf("held request: %+v", r)
		}
	}

	// The cap is free again.
	deadline = time.Now().Add(5 * time.Second)
	for len(h.srv.h2Slots) != 0 {
		if time.Now().After(deadline) {
			t.Fatalf("cap still holds %d", len(h.srv.h2Slots))
		}
		time.Sleep(5 * time.Millisecond)
	}
	for range capN + 1 {
		resp := h2Do(t, cc, "POST", "https://api.example.com/v1/x", "hello", nil)
		if resp.StatusCode != 200 || bodyOf(resp) != "ok" {
			t.Fatalf("after release: status %d", resp.StatusCode)
		}
	}
	if got := h.inj.requests(); len(got) != 2*capN+1 {
		t.Fatalf("injector got %d requests, want %d", len(got), 2*capN+1)
	}
	for _, x := range h.exchanges() {
		if strings.Contains(x.Path, "/v1/y") {
			t.Fatalf("refused request has an exchange record: %+v", x)
		}
	}
	cc.Close()
	rec := h.connectionRecord(id)
	if rec.Status != wire.StatusRefused || rec.Reason != ReasonH2Busy {
		t.Fatalf("connection record %+v", rec)
	}
}
