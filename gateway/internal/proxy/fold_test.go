package proxy

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strings"
	"sync"
	"testing"
	"testing/fstest"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/fold"
	"github.com/iRavenIO/aviary/gateway/internal/modelcheck"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// Tests of the fold of finished turns.

type foldClock struct {
	mu sync.Mutex
	t  time.Time
}

func (c *foldClock) now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.t
}

func (c *foldClock) add(d time.Duration) {
	c.mu.Lock()
	c.t = c.t.Add(d)
	c.mu.Unlock()
}

type foldRig struct {
	*harness
	clk    *foldClock
	mu     sync.Mutex
	usage  string
	status int // the next answer's status when not 0
}

func newFoldRig(t *testing.T, mode string, opts ...func(*Config)) *foldRig {
	clk := &foldClock{t: time.Now().Truncate(time.Second)}
	start := allowlist(modelRule())
	start.Fold = mode
	opts = append([]func(*Config){func(c *Config) { c.Now = clk.now }}, opts...)
	r := &foldRig{harness: newHarness(t, start, opts...), clk: clk, usage: `{"input_tokens":1000,"output_tokens":10}`}
	r.script(func(c net.Conn, _ *http.Request, _ []byte) {
		r.mu.Lock()
		u, status := r.usage, r.status
		r.status = 0
		r.mu.Unlock()
		if status != 0 {
			ans := `{"type":"error","error":{"type":"invalid_request_error","message":"bad"}}`
			_, _ = io.WriteString(c, "HTTP/1.1 "+itoa(status)+" Refused\r\nContent-Type: application/json\r\nContent-Length: "+itoa(len(ans))+"\r\n\r\n"+ans)
			return
		}
		ans := `{"type":"message","model":"m","stop_reason":"end_turn","content":[{"type":"text","text":"ok"}],"usage":` + u + `}`
		_, _ = io.WriteString(c, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: "+itoa(len(ans))+"\r\n\r\n"+ans)
	})
	return r
}

func (r *foldRig) setUsage(u string) {
	r.mu.Lock()
	r.usage = u
	r.mu.Unlock()
}

// send posts one request and waits until the decoder has read its answer.
// It returns what the upstream received.
func (r *foldRig) send(body string) seen {
	r.t.Helper()
	before := len(r.inj.requests())
	contexts := len(r.contexts())
	resp, _ := modelRequest(r.t, r.harness, body, "X-Api-Key: "+placeholder+"\r\n")
	if resp.StatusCode != 200 {
		r.t.Fatalf("status %d: %s", resp.StatusCode, bodyOf(resp))
	}
	r.waitContexts(contexts + 1)
	got := r.inj.requests()
	if len(got) != before+1 {
		r.t.Fatalf("upstream got %d requests, want %d", len(got), before+1)
	}
	return got[len(got)-1]
}

func (r *foldRig) contexts() []wire.Event {
	var out []wire.Event
	for _, e := range r.events() {
		if e.Kind == wire.EventKindContext {
			out = append(out, e)
		}
	}
	return out
}

// waitContexts waits for the decoder; the limit only stops a hung test.
func (r *foldRig) waitContexts(n int) {
	r.t.Helper()
	for deadline := time.Now().Add(60 * time.Second); len(r.contexts()) < n; {
		if time.Now().After(deadline) {
			r.t.Fatalf("the decoder gave %d context events, want %d", len(r.contexts()), n)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

func (r *foldRig) lastContext() wire.Event {
	c := r.contexts()
	return c[len(c)-1]
}

// conversation is a Claude Code request of turns finished turns and one new
// request. Each finished turn calls a tool whose result is toolBytes long. A
// conversation is a prefix of the one with one turn more.
func conversation(turns, toolBytes int, tools string) string {
	js := func(s string) string { b, _ := json.Marshal(s); return string(b) }
	var msgs []string
	for i := 0; i < turns; i++ {
		text := `{"type":"text","text":` + js(fmt.Sprintf("request %d", i)) + `}`
		if i == 0 {
			text = `{"type":"text","text":"<system-reminder>\nguide\n</system-reminder>"},` + text
		}
		msgs = append(msgs,
			`{"role":"user","content":[`+text+`]}`,
			fmt.Sprintf(`{"role":"assistant","content":[{"type":"thinking","thinking":"t","signature":"c2ln"},{"type":"tool_use","id":"toolu_%d","name":"Bash","input":{"command":"make test %d"}}]}`, i, i),
			fmt.Sprintf(`{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_%d","content":%s}]}`, i, js(strings.Repeat("x", toolBytes))),
			`{"role":"assistant","content":[{"type":"text","text":`+js(fmt.Sprintf("answer %d", i))+`}]}`)
	}
	msgs = append(msgs, `{"role":"user","content":[{"type":"text","text":`+js(fmt.Sprintf("request %d", turns))+`,"cache_control":{"type":"ephemeral"}}]}`)
	b := `{"model":"claude-x","max_tokens":1000,"system":[{"type":"text","text":"You are Claude Code.","cache_control":{"type":"ephemeral"}}],`
	if tools != "" {
		b += `"tools":` + tools + `,`
	}
	return b + `"messages":[` + strings.Join(msgs, ",") + `],"stream":false}`
}

const foldTools = `[{"name":"Bash","description":"Runs a command","input_schema":{"type":"object"}}]`

// checkFolded checks a folded request: smaller, the upstream length is its
// length, it is JSON, and the context event names the fold.
func checkFolded(t *testing.T, r *foldRig, sent string, got seen, reason string) {
	t.Helper()
	if bytes.Equal(got.body, []byte(sent)) || len(got.body) >= len(sent) {
		t.Fatalf("not folded: %d bytes sent, %d forwarded", len(sent), len(got.body))
	}
	if got.req.ContentLength != int64(len(got.body)) {
		t.Fatalf("upstream Content-Length %d, body %d", got.req.ContentLength, len(got.body))
	}
	if !json.Valid(got.body) || !bytes.Contains(got.body, []byte("Summary made by Aviary")) {
		t.Fatalf("forwarded body is not a folded request")
	}
	e := r.lastContext()
	if e.Attrs.Strings[wire.AttrFoldReason] != reason || e.Attrs.Ints[wire.AttrFoldedBytes] != int64(len(sent)-len(got.body)) ||
		e.Attrs.Ints[wire.AttrFoldedTurns] < 1 {
		t.Fatalf("context event %v %v, want %s and %d bytes", e.Attrs.Strings, e.Attrs.Ints, reason, len(sent)-len(got.body))
	}
}

func checkUnchanged(t *testing.T, r *foldRig, sent string, got seen) {
	t.Helper()
	if !bytes.Equal(got.body, []byte(sent)) || got.req.ContentLength != int64(len(sent)) {
		t.Fatalf("forwarded %d bytes (length %d), sent %d", len(got.body), got.req.ContentLength, len(sent))
	}
	e := r.lastContext()
	for _, k := range []string{wire.AttrFoldReason} {
		if _, ok := e.Attrs.Strings[k]; ok {
			t.Fatalf("an unfolded request has %s", k)
		}
	}
	for _, k := range []string{wire.AttrFoldedBytes, wire.AttrFoldedTurns} {
		if _, ok := e.Attrs.Ints[k]; ok {
			t.Fatalf("an unfolded request has %s", k)
		}
	}
}

// digestEnd is the end of the digest message in a folded body.
func digestEnd(t *testing.T, b []byte) int {
	t.Helper()
	i := bytes.Index(b, []byte("Summary made by Aviary"))
	j := bytes.Index(b[i:], []byte(`"}]}`))
	if i < 0 || j < 0 {
		t.Fatal("no digest")
	}
	return i + j + 4
}

// Off by default: with the setting off every request goes byte for byte,
// whatever the clock and the usage, and no fold code runs.
func TestFoldOffForwardsBytesUnchanged(t *testing.T) {
	for _, mode := range []string{"", wire.FoldOff, "Rules", "true"} {
		r := newFoldRig(t, mode)
		r.send(conversation(3, 40000, foldTools))
		r.clk.add(time.Hour + time.Minute)
		r.setUsage(`{"input_tokens":190000,"output_tokens":10}`)
		for turns := 4; turns < 7; turns++ {
			sent := conversation(turns, 40000, foldTools)
			checkUnchanged(t, r, sent, r.send(sent))
			r.clk.add(10 * time.Minute)
		}
		if n := r.srv.foldRuns.Load(); n != 0 {
			t.Fatalf("mode %q: fold code ran %d times with the setting off", mode, n)
		}
	}
}

// A fold point made in another mode does not match.
func TestFoldOtherModeDoesNotMatch(t *testing.T) {
	r := newFoldRig(t, wire.FoldRules)
	r.send(conversation(3, 40000, foldTools))
	r.clk.add(time.Hour)
	checkFolded(t, r, conversation(4, 40000, foldTools), r.send(conversation(4, 40000, foldTools)), "expired")
	r.srv.fold.Store(fold.ModeModel) // cannot happen in a run; the state must still be safe
	r.clk.add(time.Minute)
	sent := conversation(5, 40000, foldTools)
	checkUnchanged(t, r, sent, r.send(sent))
	r.clk.add(time.Minute)
	sent = conversation(6, 40000, foldTools)
	checkUnchanged(t, r, sent, r.send(sent))
}

// An expired cache folds; the next request inside the lifetime uses the
// same fold point and the same bytes up to the end of the digest.
func TestFoldExpiredThenKept(t *testing.T) {
	r := newFoldRig(t, wire.FoldRules)
	checkUnchanged(t, r, conversation(3, 40000, foldTools), r.send(conversation(3, 40000, foldTools)))
	r.clk.add(5*time.Minute + time.Second)
	sent2 := conversation(4, 40000, foldTools)
	got2 := r.send(sent2)
	checkFolded(t, r, sent2, got2, "expired")
	r.clk.add(time.Minute)
	sent3 := conversation(5, 40000, foldTools)
	got3 := r.send(sent3)
	checkFolded(t, r, sent3, got3, "kept")
	end := digestEnd(t, got2.body)
	if !bytes.Equal(got3.body[:end], got2.body[:end]) {
		t.Fatal("the kept fold point gave other bytes up to the digest's end")
	}
	if !bytes.HasSuffix(got3.body, []byte(sent3[len(sent3)-len(got3.body)+end:])) {
		t.Fatal("the bytes after the digest are not the agent's")
	}
}

// A one-hour write keeps the cache warm past five minutes.
func TestFoldOneHourWriteIsNotExpiredAtSixMinutes(t *testing.T) {
	r := newFoldRig(t, wire.FoldRules)
	r.setUsage(`{"input_tokens":10,"cache_creation_input_tokens":900,"cache_creation":{"ephemeral_1h_input_tokens":900},"output_tokens":10}`)
	r.send(conversation(3, 40000, foldTools))
	r.clk.add(6 * time.Minute)
	sent := conversation(4, 40000, foldTools)
	checkUnchanged(t, r, sent, r.send(sent))
	r.clk.add(time.Hour + time.Second)
	sent = conversation(5, 40000, foldTools)
	checkFolded(t, r, sent, r.send(sent), "expired")
}

// A warm cache below 60% of the window does not fold; above it does. The
// input counts cache reads and writes.
func TestFoldFullAndWarm(t *testing.T) {
	r := newFoldRig(t, wire.FoldRules)
	r.setUsage(`{"input_tokens":1000,"cache_read_input_tokens":110000,"cache_creation_input_tokens":9000,"output_tokens":10}`)
	r.send(conversation(3, 40000, foldTools))
	r.clk.add(time.Minute)
	sent := conversation(4, 40000, foldTools)
	checkUnchanged(t, r, sent, r.send(sent)) // 120000 is not above 60% of 200000
	r.setUsage(`{"input_tokens":1001,"cache_read_input_tokens":110000,"cache_creation_input_tokens":9000,"output_tokens":10}`)
	r.send(conversation(5, 40000, foldTools))
	r.clk.add(time.Minute)
	sent = conversation(6, 40000, foldTools)
	checkFolded(t, r, sent, r.send(sent), "full")
}

// A fold that would remove less than 32 KiB is not made.
func TestFoldSmallGainNotFolded(t *testing.T) {
	r := newFoldRig(t, wire.FoldRules)
	r.send(conversation(3, 2000, foldTools))
	r.clk.add(time.Hour)
	sent := conversation(4, 2000, foldTools)
	checkUnchanged(t, r, sent, r.send(sent))
}

// A changed history forwards the request as sent and forgets the fold.
// A changed history (the agent compacted it) carries no fold point: it goes
// as sent while the cache is warm, and the old point is not forgotten (it
// may be another conversation's; it ages out among the thread's points).
func TestFoldChangedHistoryDoesNotMatch(t *testing.T) {
	r := newFoldRig(t, wire.FoldRules)
	r.send(conversation(3, 40000, foldTools))
	r.clk.add(time.Hour)
	checkFolded(t, r, conversation(4, 40000, foldTools), r.send(conversation(4, 40000, foldTools)), "expired")
	for turns := 5; turns < 7; turns++ {
		r.clk.add(time.Minute)
		edited := strings.Replace(conversation(turns, 40000, foldTools), "make test 1", "make test X", 1)
		checkUnchanged(t, r, edited, r.send(edited))
	}
	r.clk.add(time.Minute)
	sent := conversation(7, 40000, foldTools)
	checkFolded(t, r, sent, r.send(sent), "kept")
}

// Two conversations of one thread (same system prompt and first message,
// as parallel subagents with one prompt) each keep their own fold point:
// in turn, both stay folded with the same bytes up to the digest's end.
func TestFoldTwoConversationsOfOneThread(t *testing.T) {
	r := newFoldRig(t, wire.FoldRules)
	convA := func(turns int) string { return conversation(turns, 40000, foldTools) }
	convB := func(turns int) string {
		return strings.Replace(conversation(turns, 40000, foldTools), "make test 0", "make check 0", 1)
	}
	r.send(convA(3))
	r.clk.add(time.Hour)
	a := r.send(convA(4))
	checkFolded(t, r, convA(4), a, "expired")
	r.clk.add(time.Hour)
	b := r.send(convB(4))
	checkFolded(t, r, convB(4), b, "expired")
	endA, endB := digestEnd(t, a.body), digestEnd(t, b.body)
	if bytes.Equal(a.body[:endA], b.body[:endB]) {
		t.Fatal("the two conversations got the same digest")
	}
	for turns := 5; turns < 8; turns++ {
		r.clk.add(time.Minute)
		ga := r.send(convA(turns))
		checkFolded(t, r, convA(turns), ga, "kept")
		if !bytes.Equal(ga.body[:endA], a.body[:endA]) {
			t.Fatalf("conversation A, %d turns: other bytes up to the digest", turns)
		}
		r.clk.add(time.Minute)
		gb := r.send(convB(turns))
		checkFolded(t, r, convB(turns), gb, "kept")
		if !bytes.Equal(gb.body[:endB], b.body[:endB]) {
			t.Fatalf("conversation B, %d turns: other bytes up to the digest", turns)
		}
	}
}

// A placeholder written with a JSON escape in a folded turn would come out
// plain in the digest: the original goes instead.
func TestFoldRefusesAPlaceholderTheOriginalDidNotHave(t *testing.T) {
	for _, escaped := range []bool{false, true} {
		word := "avx-ph-abcdef"
		if escaped {
			word = `avx\u005fph_abcdef`
		}
		conv := func(turns int) string {
			return strings.Replace(conversation(turns, 40000, foldTools), `"request 1"`, `"request 1 `+word+`"`, 1)
		}
		r := newFoldRig(t, wire.FoldRules)
		r.send(conv(3))
		r.clk.add(time.Hour)
		sent := conv(4)
		got := r.send(sent)
		if escaped {
			checkUnchanged(t, r, sent, got)
		} else {
			checkFolded(t, r, sent, got, "expired")
		}
	}
}

// The folded copy is counted in the body budget: when the budget holds the
// original but not the copy too, the original goes. Afterwards the budget
// is whole again.
func TestFoldCopyIsInTheBodyBudget(t *testing.T) {
	sent := conversation(4, 40000, foldTools)
	r := newFoldRig(t, wire.FoldRules, func(c *Config) { c.BodyBudget = int64(len(sent) + 1000) })
	r.send(conversation(3, 40000, foldTools))
	r.clk.add(time.Hour)
	checkUnchanged(t, r, sent, r.send(sent))
	r2 := newFoldRig(t, wire.FoldRules, func(c *Config) { c.BodyBudget = int64(2*len(sent) + 1000) })
	r2.send(conversation(3, 40000, foldTools))
	r2.clk.add(time.Hour)
	checkFolded(t, r2, sent, r2.send(sent), "expired")
	for _, s := range []*Server{r.srv, r2.srv} {
		for deadline := time.Now().Add(30 * time.Second); s.bodies.held() != 0; time.Sleep(5 * time.Millisecond) {
			if time.Now().After(deadline) {
				t.Fatalf("%d bytes of budget still held", s.bodies.held())
			}
		}
	}
}

// Bodies over the fold's bounds go as sent.
func TestFoldBounds(t *testing.T) {
	r := newFoldRig(t, wire.FoldRules)
	r.send(conversation(3, 40000, foldTools))
	r.clk.add(time.Hour)
	turns := (fold.MaxMessages + 3) / 4 // four messages a turn and one more: over the bound
	many := conversation(turns, 100, foldTools)
	checkUnchanged(t, r, many, r.send(many))
	r.clk.add(time.Hour)
	under := conversation(turns-2, 100, foldTools)
	checkFolded(t, r, under, r.send(under), "expired")
}

// A request without tools, a side request in the decoder, is never folded.
func TestFoldNeverWithoutTools(t *testing.T) {
	for _, tools := range []string{"", "[]"} {
		r := newFoldRig(t, wire.FoldRules)
		r.send(conversation(3, 40000, tools))
		r.clk.add(time.Hour)
		sent := conversation(4, 40000, tools)
		checkUnchanged(t, r, sent, r.send(sent))
		r.clk.add(time.Hour)
		sent = conversation(5, 40000, tools)
		checkUnchanged(t, r, sent, r.send(sent))
	}
}

// A folded body the model API check refuses is not forwarded: the original
// goes. The schema here refuses text blocks, which only the digest has.
func TestFoldSchemaFailureForwardsOriginal(t *testing.T) {
	raw, err := os.ReadFile(rulesDir + "/anthropic-messages.request.json")
	if err != nil {
		t.Fatal(err)
	}
	strict := bytes.Replace(raw, []byte(`"allowed": [
      "text",`), []byte(`"allowed": [`), 1)
	if bytes.Equal(strict, raw) {
		t.Fatal("the schema fixture changed shape")
	}
	set, err := modelcheck.Load(fstest.MapFS{"anthropic-messages.request.json": {Data: strict}})
	if err != nil {
		t.Fatal(err)
	}
	stringOnly := func(turns int) string {
		c := conversation(turns, 40000, foldTools)
		c = strings.Replace(c, `{"type":"text","text":"<system-reminder>\nguide\n</system-reminder>"},`, "", 1)
		for i := 0; i <= turns; i++ {
			c = strings.Replace(c, fmt.Sprintf(`[{"type":"text","text":"request %d"}]`, i), fmt.Sprintf(`"request %d"`, i), 1)
			c = strings.Replace(c, fmt.Sprintf(`[{"type":"text","text":"answer %d"}]`, i), fmt.Sprintf(`"answer %d"`, i), 1)
			c = strings.Replace(c, fmt.Sprintf(`[{"type":"text","text":"request %d","cache_control":{"type":"ephemeral"}}]`, i), fmt.Sprintf(`"request %d"`, i), 1)
		}
		return c
	}
	if strings.Contains(stringOnly(4), `"type":"text","text":"request`) {
		t.Fatal("the conversation still has text blocks")
	}
	for _, strictSchema := range []bool{false, true} {
		var opts []func(*Config)
		if strictSchema {
			opts = append(opts, func(c *Config) { c.Schemas = set })
		}
		r := newFoldRig(t, wire.FoldRules, opts...)
		r.send(stringOnly(3))
		r.clk.add(time.Hour)
		sent := stringOnly(4)
		got := r.send(sent)
		if strictSchema {
			checkUnchanged(t, r, sent, got)
		} else {
			checkFolded(t, r, sent, got, "expired")
		}
	}
}

// The decoder reads the original request: its events for a folded request
// are those of the same request unfolded, but for the three fold keys.
func TestFoldDecoderSeesTheOriginal(t *testing.T) {
	run := func(on bool) []wire.Event {
		mode := ""
		if on {
			mode = wire.FoldModel
		}
		r := newFoldRig(t, mode)
		r.send(conversation(3, 40000, foldTools))
		r.clk.add(time.Hour)
		sent := conversation(4, 40000, foldTools)
		got := r.send(sent)
		if on {
			checkFolded(t, r, sent, got, "expired")
		}
		evs := r.events()
		base := evs[0].Ts
		for i := range evs {
			evs[i].Ts -= base // the clocks of the two runs start at other seconds
			delete(evs[i].Attrs.Strings, wire.AttrFoldReason)
			delete(evs[i].Attrs.Ints, wire.AttrFoldedTurns)
			delete(evs[i].Attrs.Ints, wire.AttrFoldedBytes)
		}
		return evs
	}
	off, on := run(false), run(true)
	a, _ := json.Marshal(off)
	b, _ := json.Marshal(on)
	if !bytes.Equal(a, b) {
		t.Fatalf("events differ:\noff %s\non  %s", a, b)
	}
}

// A request that came chunked is forwarded folded with a content-length of
// the folded body.
func TestFoldChunkedRequestGetsTheFoldedLength(t *testing.T) {
	r := newFoldRig(t, wire.FoldRules)
	r.send(conversation(3, 40000, foldTools))
	r.clk.add(time.Hour)
	sent := conversation(4, 40000, foldTools)
	c, id := r.dial("api.anthropic.com", 443)
	tc, err := r.tlsClient(c, "api.anthropic.com")
	if err != nil {
		t.Fatal(err)
	}
	raw := "POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nX-Api-Key: " + placeholder + "\r\n" +
		"Content-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n" +
		itoa16(len(sent)) + "\r\n" + sent + "\r\n0\r\n\r\n"
	resp := roundTrip(t, tc, bufio.NewReader(tc), raw)
	_ = tc.Close()
	r.connectionRecord(id)
	if resp.StatusCode != 200 {
		t.Fatalf("status %d", resp.StatusCode)
	}
	r.waitContexts(2)
	got := r.inj.requests()
	checkFolded(t, r, sent, got[len(got)-1], "expired")
	if len(got[len(got)-1].req.TransferEncoding) != 0 {
		t.Fatal("the folded body went chunked")
	}
}

// Requests of one thread at once: each goes either as sent or folded at the
// one fold point, and the race detector sees no race.
func TestFoldConcurrentRequestsOfOneThread(t *testing.T) {
	r := newFoldRig(t, wire.FoldRules)
	r.send(conversation(3, 40000, foldTools))
	r.clk.add(time.Hour)
	sent := conversation(4, 40000, foldTools)
	raw := "POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nX-Api-Key: " + placeholder + "\r\n" +
		"Content-Type: application/json\r\nContent-Length: " + itoa(len(sent)) + "\r\n\r\n" + sent
	// The harness dials one stream at a time; the requests then run at once.
	var conns []net.Conn
	var ids []uint64
	for i := 0; i < 6; i++ {
		c, id := r.dial("api.anthropic.com", 443)
		conns, ids = append(conns, c), append(ids, id)
	}
	var wg sync.WaitGroup
	for _, c := range conns {
		wg.Add(1)
		go func() {
			defer wg.Done()
			tc, err := r.tlsClient(c, "api.anthropic.com")
			if err != nil {
				t.Errorf("handshake: %v", err)
				return
			}
			if _, err := io.WriteString(tc, raw); err != nil {
				t.Errorf("write: %v", err)
				return
			}
			resp, err := http.ReadResponse(bufio.NewReader(tc), nil)
			if err != nil || resp.StatusCode != 200 {
				t.Errorf("answer: %v", err)
				return
			}
			_, _ = io.Copy(io.Discard, resp.Body)
			_ = tc.Close()
		}()
	}
	wg.Wait()
	for _, id := range ids {
		r.connectionRecord(id)
	}
	r.waitContexts(7)
	var folded []byte
	for _, g := range r.inj.requests()[1:] {
		if g.req.ContentLength != int64(len(g.body)) {
			t.Fatalf("length %d, body %d", g.req.ContentLength, len(g.body))
		}
		if bytes.Equal(g.body, []byte(sent)) {
			continue
		}
		if folded == nil {
			folded = g.body
		} else if !bytes.Equal(folded, g.body) {
			t.Fatal("two requests of one thread were folded at different points")
		}
	}
	if folded == nil {
		t.Fatal("no request was folded")
	}
}

// sendRefused posts one request that upstream answers with status, and
// waits for the decoder's model-error event, which it returns with what the
// upstream received.
func (r *foldRig) sendRefused(body string, status int) (seen, wire.Event) {
	r.t.Helper()
	r.mu.Lock()
	r.status = status
	r.mu.Unlock()
	errs := func() []wire.Event {
		var out []wire.Event
		for _, e := range r.events() {
			if e.Kind == wire.EventKindSystem && e.Attrs.Strings["note"] == "model-error" {
				out = append(out, e)
			}
		}
		return out
	}
	before := len(errs())
	resp, _ := modelRequest(r.t, r.harness, body, "X-Api-Key: "+placeholder+"\r\n")
	if resp.StatusCode != status {
		r.t.Fatalf("status %d, want %d", resp.StatusCode, status)
	}
	for deadline := time.Now().Add(60 * time.Second); len(errs()) <= before; {
		if time.Now().After(deadline) {
			r.t.Fatal("no model-error event")
		}
		time.Sleep(5 * time.Millisecond)
	}
	got := r.inj.requests()
	e := errs()
	return got[len(got)-1], e[len(e)-1]
}

// A 4xx answer (not 429) to a folded body drops the thread's fold points:
// its requests go as sent for an hour, even when a trigger fires. A 429 or
// 5xx is not the fold's fault and keeps the fold. The error event names the
// fold that was sent.
func TestFoldRefusedAnswerDropsTheFold(t *testing.T) {
	conv := func(n int) string { return conversation(n, 40000, foldTools) }
	for _, tc := range []struct {
		status int
		drop   bool
	}{{400, true}, {413, true}, {429, false}, {500, false}, {529, false}} {
		r := newFoldRig(t, wire.FoldRules)
		r.send(conv(3))
		r.clk.add(time.Hour)
		checkFolded(t, r, conv(4), r.send(conv(4)), "expired")
		r.clk.add(time.Minute)
		got, e := r.sendRefused(conv(5), tc.status)
		if len(got.body) >= len(conv(5)) || e.Attrs.Strings[wire.AttrFoldReason] != "kept" ||
			e.Attrs.Ints[wire.AttrFoldedBytes] != int64(len(conv(5))-len(got.body)) {
			t.Fatalf("status %d: refused request not folded or not marked: %v %v", tc.status, e.Attrs.Strings, e.Attrs.Ints)
		}
		r.clk.add(time.Minute)
		if !tc.drop {
			checkFolded(t, r, conv(6), r.send(conv(6)), "kept")
			continue
		}
		checkUnchanged(t, r, conv(6), r.send(conv(6)))
		r.clk.add(10 * time.Minute)
		checkUnchanged(t, r, conv(7), r.send(conv(7)))
		r.clk.add(50 * time.Minute)
		checkFolded(t, r, conv(8), r.send(conv(8)), "expired")
	}
}

// Above 60% every request is a trigger. A new fold point is made only when
// it removes 32 KiB more than the kept one, so the cached prefix is not
// rewritten on every turn.
func TestFoldFullMovesOnlyForGainOverKept(t *testing.T) {
	conv := func(n int) string { return conversation(n, 10000, foldTools) }
	r := newFoldRig(t, wire.FoldRules)
	r.setUsage(`{"input_tokens":130000,"output_tokens":10}`)
	r.send(conv(6))
	r.clk.add(time.Minute)
	first := r.send(conv(7))
	checkFolded(t, r, conv(7), first, "full")
	end := digestEnd(t, first.body)
	for n := 8; n < 10; n++ {
		r.clk.add(time.Minute)
		got := r.send(conv(n))
		checkFolded(t, r, conv(n), got, "kept")
		if !bytes.Equal(got.body[:end], first.body[:end]) {
			t.Fatalf("%d turns: other bytes up to the digest", n)
		}
	}
	r.clk.add(time.Minute)
	checkFolded(t, r, conv(11), r.send(conv(11)), "full")
}
