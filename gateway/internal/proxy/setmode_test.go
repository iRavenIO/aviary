package proxy

import (
	"bufio"
	"errors"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

func (h *harness) mode() string { return string(h.srv.pol.Load().Mode) }

// served is the number of streams the server has registered.
func (h *harness) served() int {
	h.srv.mu.Lock()
	defer h.srv.mu.Unlock()
	return len(h.srv.streams)
}

// noChanges is the number of set-mode messages logged as changing nothing.
func (h *harness) noChanges() int { return strings.Count(string(h.logs.bytes()), "no change") }

// repeated sends m again and waits until it is logged as no change. Control
// messages are handled one at a time, so the first setMode has then returned.
func (h *harness) repeated(m wire.SetMode) {
	h.t.Helper()
	before := h.noChanges()
	h.send(m)
	for deadline := time.Now().Add(5 * time.Second); h.noChanges() <= before; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			h.t.Fatal("the switch did not finish")
		}
	}
}

// switched sends set-mode and waits until the policy has the mode and the
// streams it refuses are closed.
func (h *harness) switched(mode string) {
	h.t.Helper()
	h.send(wire.SetMode{Mode: mode})
	for deadline := time.Now().Add(5 * time.Second); h.mode() != mode; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			h.t.Fatal("the mode did not change")
		}
	}
	h.repeated(wire.SetMode{Mode: mode})
}

// isClosed reads a byte and reports whether the stream was closed, not
// whether the wait ran out.
func isClosed(br *bufio.Reader) bool {
	_, err := br.ReadByte()
	var ne net.Error
	return err != nil && (!errors.As(err, &ne) || !ne.Timeout())
}

func get(host string) string { return "GET / HTTP/1.1\r\nHost: " + host + "\r\n\r\n" }

func TestSetModeBlocksRightAfterTheSwitch(t *testing.T) {
	h := newHarness(t, &wire.Start{Mode: wire.ModeOpen, Policy: wire.Policy{Rules: []wire.Rule{rule("docs", "docs.example.com")}}})
	if got := h.status("elsewhere.example.com"); got != 200 {
		t.Fatalf("open mode: %d", got)
	}
	h.switched(wire.ModeAllowlist)
	if got := h.status("elsewhere.example.com"); got != http.StatusForbidden {
		t.Fatalf("after the switch: %d, want 403", got)
	}
	if got := h.status("docs.example.com"); got != 200 {
		t.Fatalf("a rule host: %d", got)
	}
	// the same mode again changes nothing
	before := h.noChanges()
	h.send(wire.SetMode{Mode: wire.ModeAllowlist})
	h.applied("mark")
	if h.mode() != wire.ModeAllowlist || h.noChanges() != before+1 {
		t.Fatalf("mode %s", h.mode())
	}
	h.switched(wire.ModeOpen)
	if got := h.status("elsewhere.example.com"); got != 200 {
		t.Fatalf("back to open: %d", got)
	}
}

// A keep-alive connection to a host outside the rules is closed by the
// switch; one to a rule host is not; a switch to open closes nothing.
func TestSetModeClosesOpenConnectionsTheRulesDoNotAllow(t *testing.T) {
	h := newHarness(t, &wire.Start{Mode: wire.ModeOpen, Policy: wire.Policy{Rules: []wire.Rule{rule("docs", "docs.example.com")}}})
	out, outID := h.dial("elsewhere.example.com", 80)
	outBR := bufio.NewReader(out)
	if resp := roundTrip(t, out, outBR, get("elsewhere.example.com")); resp.StatusCode != 200 {
		t.Fatalf("status %d", resp.StatusCode)
	}
	in, _ := h.dial("docs.example.com", 80)
	inBR := bufio.NewReader(in)
	if resp := roundTrip(t, in, inBR, get("docs.example.com")); resp.StatusCode != 200 {
		t.Fatalf("status %d", resp.StatusCode)
	}
	// a stream that has sent nothing yet is in doubt and goes too
	idle, _ := h.dial("docs.example.com", 80)
	// dial returns once the stream is accepted; serve registers it in its
	// own goroutine. Only a registered stream is swept by the switch (a later
	// one is judged by the new policy at its first exchange), so wait.
	for deadline := time.Now().Add(5 * time.Second); h.served() < 3; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("the idle stream was not registered")
		}
	}

	h.switched(wire.ModeAllowlist)

	_ = out.SetReadDeadline(time.Now().Add(3 * time.Second))
	if !isClosed(outBR) {
		t.Fatal("the outside connection stayed open")
	}
	_ = idle.SetReadDeadline(time.Now().Add(3 * time.Second))
	if !isClosed(bufio.NewReader(idle)) {
		t.Fatal("the idle connection stayed open")
	}
	rec := h.connectionRecord(outID)
	if rec.Status != wire.StatusReset || !strings.Contains(rec.Reason, "allowlist") {
		t.Errorf("record %+v", rec)
	}
	if resp := roundTrip(t, in, inBR, get("docs.example.com")); resp.StatusCode != 200 {
		t.Fatalf("the rule host's connection was closed: %d", resp.StatusCode)
	}

	// a switch to open closes nothing
	h.switched(wire.ModeOpen)
	if resp := roundTrip(t, in, inBR, get("docs.example.com")); resp.StatusCode != 200 {
		t.Fatalf("after the switch to open: %d", resp.StatusCode)
	}
}

func TestSetModeKeepsRulesAddedDuringTheRun(t *testing.T) {
	h := newHarness(t, allowlist(rule("docs", "docs.example.com")))
	h.applied("new")
	h.switched(wire.ModeOpen)
	h.switched(wire.ModeAllowlist)
	if got := h.status("new.example.com"); got != 200 {
		t.Fatalf("an added rule was lost: %d", got)
	}
	// and can still be removed
	h.send(wire.RemoveRule{ID: "new"})
	h.applied("mark")
	if got := h.status("new.example.com"); got != http.StatusForbidden {
		t.Fatalf("after the removal: %d", got)
	}
}

func TestSetModeMalformed(t *testing.T) {
	for _, body := range []string{`{"mode":"closed"}`, `{}`, `{"mode":"open","x":1}`, `{"mode":5}`, `{"mode":"Open"}`} {
		h := newHarness(t, allowlist(rule("docs", "docs.example.com")))
		frame := []byte(`{"version":1,"type":"set-mode","body":` + body + `}`)
		go func() { _ = wire.NewWriter(h.control).WriteFrame(frame) }()
		if err := h.wait(); !errors.Is(err, ErrControlFrame) {
			t.Fatalf("%s: Run: %v", body, err)
		}
	}
}

// A model rule behaves under a switch as it does when the run starts in the
// new mode.
func TestSetModeCredentialRulesBehaveAsAtStart(t *testing.T) {
	check := func(h *harness) []int {
		var out []int
		for _, body := range []string{validMessages, `{"model":"x","messages":"no"}`} {
			resp, _ := modelRequest(t, h, body, "X-Api-Key: "+placeholder+"\r\n")
			out = append(out, resp.StatusCode)
		}
		return out
	}
	for _, mode := range []string{wire.ModeOpen, wire.ModeAllowlist} {
		other := wire.ModeAllowlist
		if mode == wire.ModeAllowlist {
			other = wire.ModeOpen
		}
		started := newHarness(t, &wire.Start{Mode: mode, Policy: wire.Policy{Rules: []wire.Rule{modelRule()}}})
		want := check(started)
		moved := newHarness(t, &wire.Start{Mode: other, Policy: wire.Policy{Rules: []wire.Rule{modelRule()}}})
		moved.switched(mode)
		got := check(moved)
		if got[0] != want[0] || got[1] != want[1] {
			t.Errorf("%s: after a switch %v, at start %v", mode, got, want)
		}
	}
}

// Capture and decoding go on across a switch, and the records they write are
// read back through the record reader (wire.ReadMessage on the record
// channel), which refuses what it does not know.
func TestSetModeKeepsCaptureAndDecoding(t *testing.T) {
	h := anthropicHarness(t)
	sse := testdata(t, "turn1_response.sse")
	h.script(chunkedAnswer("Content-Type: text/event-stream\r\n", splitEvents(sse)...))
	h.switched(wire.ModeOpen)
	h.call("api.anthropic.com", post("api.anthropic.com", "/v1/messages", "", testdata(t, "turn1_request.json")))
	h.switched(wire.ModeAllowlist)
	h.call("api.anthropic.com", post("api.anthropic.com", "/v1/messages", "", testdata(t, "turn2_request.json")))
	var ev, cap, ex int
	for _, m := range h.recordList() {
		switch m.(type) {
		case wire.Event:
			ev++
		case wire.Capture:
			cap++
		case wire.Exchange:
			ex++
		}
	}
	if ev == 0 || cap == 0 || ex != 2 {
		t.Fatalf("events %d captures %d exchanges %d", ev, cap, ex)
	}
	h.checkOrder()
}

// set-mode, allow-rule and remove-rule sent at once, with traffic, under the
// race detector. The control messages are read one at a time, so the policy
// is swapped without a race and ends in a state one order of them gives.
func TestSetModeRacesWithRuleChanges(t *testing.T) {
	h := newHarness(t, allowlist(rule("docs", "docs.example.com")))
	var wg sync.WaitGroup
	stop := make(chan struct{})
	wg.Add(1)
	go func() {
		defer wg.Done()
		for {
			select {
			case <-stop:
				return
			default:
			}
			c, _ := h.dial("docs.example.com", 80)
			br := bufio.NewReader(c)
			_ = c.SetDeadline(time.Now().Add(5 * time.Second))
			_, _ = io.WriteString(c, get("docs.example.com"))
			if resp, err := http.ReadResponse(br, nil); err == nil {
				_, _ = io.Copy(io.Discard, resp.Body)
			}
			_ = c.Close()
		}
	}()
	var senders sync.WaitGroup
	for i := 0; i < 3; i++ {
		senders.Add(1)
		go func() {
			defer senders.Done()
			for j := 0; j < 30; j++ {
				_ = wire.WriteMessage(h.cw, wire.SetMode{Mode: []string{wire.ModeOpen, wire.ModeAllowlist}[j%2]})
				_ = wire.WriteMessage(h.cw, wire.AllowRule{Rule: rule("r"+itoa(i), "r"+itoa(i)+".example.com")})
				_ = wire.WriteMessage(h.cw, wire.RemoveRule{ID: "r" + itoa(i)})
			}
		}()
	}
	senders.Wait()
	h.switched(wire.ModeAllowlist)
	close(stop)
	wg.Wait()
	if got := h.status("docs.example.com"); got != 200 {
		t.Fatalf("a start rule after the races: %d", got)
	}
	if got := h.status("nowhere.example.com"); got != http.StatusForbidden {
		t.Fatalf("allowlist after the races: %d", got)
	}
}

// ---------------------------------------------------------------------
// Live mode switch

var everyMethod = []string{"GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"}

// openModel is the model rule as a run in open mode has it: every method,
// every path, no schema, the same credential.
func openModel() wire.Rule {
	r := modelRule()
	r.Methods, r.Paths, r.Schema = everyMethod, nil, ""
	return r
}

// guardedModel is the model rule as a run in allowlist mode has it.
func guardedModel() wire.Rule {
	r := modelRule()
	r.Methods, r.Paths = []string{"POST"}, []string{"/v1/messages"}
	return r
}

const badBody = `{"model":"x","messages":"no"}`

func (h *harness) switchedWith(mode string, rules ...wire.Rule) {
	h.t.Helper()
	m := wire.SetMode{Mode: mode, AgentRules: rules}
	h.send(m)
	for deadline := time.Now().Add(5 * time.Second); h.mode() != mode; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			h.t.Fatal("the mode did not change")
		}
	}
	h.repeated(m)
}

func (h *harness) modelStatus(method, path, body string) int {
	h.t.Helper()
	raw := method + " " + path + " HTTP/1.1\r\nHost: api.anthropic.com\r\nX-Api-Key: " + placeholder +
		"\r\nContent-Type: application/json\r\nContent-Length: " + itoa(len(body)) + "\r\n\r\n" + body
	resp, _, _ := h.call("api.anthropic.com", raw)
	return resp.StatusCode
}

func TestSetModeReplacesTheAgentRules(t *testing.T) {
	h := newHarness(t, &wire.Start{Mode: wire.ModeOpen, Policy: wire.Policy{Rules: []wire.Rule{openModel()}}})
	if got := h.modelStatus("GET", "/v1/other", ""); got != 200 {
		t.Fatalf("open mode, GET another path: %d", got)
	}
	if got := h.modelStatus("POST", "/v1/messages", badBody); got != 200 {
		t.Fatalf("open mode, POST with no schema: %d", got)
	}
	h.switchedWith(wire.ModeAllowlist, guardedModel())
	served := len(h.inj.requests())
	if got := h.modelStatus("GET", "/v1/other", ""); got != http.StatusForbidden {
		t.Errorf("after the switch, GET another path: %d", got)
	}
	if got := h.modelStatus("POST", "/v1/messages", badBody); got != http.StatusForbidden {
		t.Errorf("after the switch, a body the schema refuses: %d", got)
	}
	if got := h.modelStatus("DELETE", "/v1/messages", ""); got != http.StatusForbidden {
		t.Errorf("after the switch, DELETE: %d", got)
	}
	if n := len(h.inj.requests()); n != served {
		t.Errorf("a refused request reached the injector (%d -> %d)", served, n)
	}
	if got := h.modelStatus("POST", "/v1/messages", validMessages); got != 200 {
		t.Errorf("after the switch, a valid request: %d", got)
	}
	// the reverse
	h.switchedWith(wire.ModeOpen, openModel())
	if got := h.modelStatus("GET", "/v1/other", ""); got != 200 {
		t.Errorf("back in open mode, GET another path: %d", got)
	}
	if got := h.modelStatus("POST", "/v1/messages", badBody); got != 200 {
		t.Errorf("back in open mode, no schema: %d", got)
	}
}

func TestSetModeRefusesBadAgentRules(t *testing.T) {
	other := guardedModel()
	other.Credential = "other"
	moved := guardedModel()
	moved.Host = "elsewhere.example.com"
	cases := map[string][]wire.Rule{
		"an id the policy does not hold":                      {rule("nothing", "x.example.com")},
		"a start rule that is not the agent's, by credential": {other},
		"a replacement on another host":                       {moved},
	}
	for name, rules := range cases {
		h := newHarness(t, &wire.Start{Mode: wire.ModeOpen, Policy: wire.Policy{Rules: []wire.Rule{openModel(), rule("docs", "docs.example.com")}}})
		h.send(wire.SetMode{Mode: wire.ModeAllowlist, AgentRules: rules})
		if err := h.wait(); !errors.Is(err, ErrControlFrame) {
			t.Errorf("%s: Run: %v", name, err)
		}
		if h.mode() != wire.ModeOpen {
			t.Errorf("%s: the mode changed", name)
		}
	}
	// an added rule is not an agent rule
	h := newHarness(t, &wire.Start{Mode: wire.ModeOpen, Policy: wire.Policy{Rules: []wire.Rule{openModel()}}})
	h.applied("new")
	h.send(wire.SetMode{Mode: wire.ModeAllowlist, AgentRules: []wire.Rule{rule("new", "new.example.com")}})
	if err := h.wait(); !errors.Is(err, ErrControlFrame) {
		t.Errorf("an added rule: Run: %v", err)
	}
}

func TestSetModeKeepsPositionsAndOtherRules(t *testing.T) {
	h := newHarness(t, &wire.Start{Mode: wire.ModeOpen, Policy: wire.Policy{Rules: []wire.Rule{rule("docs", "docs.example.com"), openModel(), rule("last", "last.example.com")}}})
	h.applied("new")
	h.switchedWith(wire.ModeAllowlist, guardedModel())
	if got := h.ruleIDs(); got != "docs,anthropic,last,new" {
		t.Fatalf("rules %s", got)
	}
	rules := h.srv.pol.Load().Rules
	if rules[1].Schema == "" || len(rules[1].Paths) != 1 {
		t.Errorf("the model rule was not replaced: %+v", rules[1])
	}
}

// A WebSocket opened in open mode on a rule host without websocket: true is
// closed by the switch.
func TestSetModeClosesAWebSocket(t *testing.T) {
	h := newHarness(t, &wire.Start{Mode: wire.ModeOpen, Policy: wire.Policy{Rules: []wire.Rule{rule("docs", "docs.example.com")}}})
	h.script(func(c net.Conn, _ *http.Request, _ []byte) {
		_, _ = io.WriteString(c, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"+
			"Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n")
		_, _ = io.Copy(io.Discard, c)
	})
	c, id := h.dial("docs.example.com", 80)
	br := bufio.NewReader(c)
	_ = c.SetDeadline(time.Now().Add(10 * time.Second))
	_, _ = io.WriteString(c, "GET /ws HTTP/1.1\r\nHost: docs.example.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"+
		"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n")
	resp, err := http.ReadResponse(br, nil)
	if err != nil || resp.StatusCode != 101 {
		b := []byte(nil)
		if resp != nil {
			b, _ = io.ReadAll(resp.Body)
		}
		t.Fatalf("handshake: %v %s", err, b)
	}
	// with websocket: false the same rule refuses it in allowlist mode, and
	// the host and port alone would keep the stream
	h.switchedWith(wire.ModeAllowlist)
	_ = c.SetReadDeadline(time.Now().Add(3 * time.Second))
	if !isClosed(br) {
		t.Fatal("the WebSocket stayed open")
	}
	if rec := h.connectionRecord(id); rec.Status != wire.StatusReset {
		t.Errorf("record %+v", rec)
	}
}

// A slow request to a path outside the rule is closed by the switch; one to
// a path the rule lists is not.
func TestSetModeClosesASlowRequestOutsideTheRule(t *testing.T) {
	r := rule("api", "docs.example.com")
	r.Methods, r.Paths = []string{"POST"}, []string{"/api/**"}
	h := newHarness(t, &wire.Start{Mode: wire.ModeOpen, Policy: wire.Policy{Rules: []wire.Rule{r}}})
	slow := func(path string) (net.Conn, *bufio.Reader) {
		c, _ := h.dial("docs.example.com", 80)
		_ = c.SetDeadline(time.Now().Add(10 * time.Second))
		_, _ = io.WriteString(c, "POST "+path+" HTTP/1.1\r\nHost: docs.example.com\r\nContent-Length: 10\r\n\r\n12345")
		return c, bufio.NewReader(c)
	}
	out, outBR := slow("/elsewhere")
	in, inBR := slow("/api/x")
	time.Sleep(100 * time.Millisecond) // both are in flight, half sent
	h.switchedWith(wire.ModeAllowlist, r)
	_ = out.SetReadDeadline(time.Now().Add(3 * time.Second))
	if !isClosed(outBR) {
		t.Fatal("the request outside the rule went on")
	}
	_, _ = io.WriteString(in, "67890")
	resp, err := http.ReadResponse(inBR, nil)
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("the request inside the rule: %v %v", resp, err)
	}
}

// A TLS stream and an HTTP/2 stream to a host outside the rules are closed.
func TestSetModeClosesTLSAndHTTP2Streams(t *testing.T) {
	h := newHarness(t, &wire.Start{Mode: wire.ModeOpen, Policy: wire.Policy{Rules: []wire.Rule{rule("docs", "docs.example.com")}}})
	c, _ := h.dial("elsewhere.example.com", 443)
	tc, err := h.tlsClient(c, "elsewhere.example.com")
	if err != nil {
		t.Fatal(err)
	}
	br := bufio.NewReader(tc)
	if resp := roundTrip(t, tc, br, get("elsewhere.example.com")); resp.StatusCode != 200 {
		t.Fatalf("tls: %d", resp.StatusCode)
	}
	cc, _ := newH2Client(t, h, "elsewhere.example.com")
	if resp := h2Do(t, cc, "GET", "https://elsewhere.example.com/", "", nil); resp.StatusCode != 200 {
		t.Fatalf("h2: %d", resp.StatusCode)
	}
	keep, _ := newH2Client(t, h, "docs.example.com")
	if resp := h2Do(t, keep, "GET", "https://docs.example.com/", "", nil); resp.StatusCode != 200 {
		t.Fatalf("h2 rule host: %d", resp.StatusCode)
	}

	h.switchedWith(wire.ModeAllowlist, rule("docs", "docs.example.com"))

	_ = tc.SetReadDeadline(time.Now().Add(3 * time.Second))
	if !isClosed(br) {
		t.Error("the TLS stream stayed open")
	}
	req, _ := http.NewRequest("GET", "https://elsewhere.example.com/", nil)
	if resp, err := cc.tr.RoundTrip(req); err == nil {
		_ = resp.Body.Close()
		t.Error("the HTTP/2 stream stayed open")
	}
	if resp := h2Do(t, keep, "GET", "https://docs.example.com/", "", nil); resp.StatusCode != 200 {
		t.Errorf("the rule host's HTTP/2 stream: %d", resp.StatusCode)
	}
}
