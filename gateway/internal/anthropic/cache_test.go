package anthropic

import (
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

func jsonAnswer(usage string) []byte {
	return []byte(`{"type":"message","model":"m","content":[],"usage":` + usage + `}`)
}

func streamAnswer(start, delta string) []byte {
	return []byte("data: {\"type\":\"message_start\",\"message\":{\"model\":\"m\",\"usage\":" + start + "}}\n\n" +
		"data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":" + delta + "}\n\n" +
		"data: {\"type\":\"message_stop\"}\n\n")
}

func (h *harness) ctx(sys, user string, usage string) wire.Event {
	h.t.Helper()
	return contextEvent(h.t, h.exchange(Info{}, reqJSON(sys, true, userMsg(user)), 200, "application/json", jsonAnswer(usage), 0))
}

func hasInt(e wire.Event, k string) bool { _, ok := e.Attrs.Ints[k]; return ok }

func TestCacheLifetimesJSONAndStream(t *testing.T) {
	h := newHarness(t)
	e := h.ctx("s", "a", `{"input_tokens":3,"cache_creation_input_tokens":1200,"cache_read_input_tokens":25000,`+
		`"cache_creation":{"ephemeral_5m_input_tokens":200,"ephemeral_1h_input_tokens":1000,"other":{"x":[1]}},"output_tokens":90}`)
	if num(e, "cacheWrite5mTokens") != 200 || num(e, "cacheWrite1hTokens") != 1000 || num(e, "cacheWriteTokens") != 1200 {
		t.Errorf("json %v", e.Attrs.Ints)
	}
	h = newHarness(t)
	evs := h.sse(reqJSON("s", true, userMsg("a")), streamAnswer(
		`{"input_tokens":3,"cache_creation":{"ephemeral_5m_input_tokens":7,"ephemeral_1h_input_tokens":8}}`,
		`{"output_tokens":9,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":50}}`))
	e = contextEvent(t, evs)
	if hasInt(e, "cacheWrite5mTokens") || num(e, "cacheWrite1hTokens") != 50 {
		t.Errorf("stream, later value replaces the earlier one: %v", e.Attrs.Ints)
	}
}

// Security: numbers from the model API are untrusted.
func TestCacheLifetimesHostile(t *testing.T) {
	cases := map[string]string{
		"absent":      `{"input_tokens":1,"output_tokens":1}`,
		"string":      `{"input_tokens":1,"cache_creation":"x"}`,
		"array":       `{"input_tokens":1,"cache_creation":[1,2]}`,
		"null":        `{"input_tokens":1,"cache_creation":null}`,
		"wrong types": `{"input_tokens":1,"cache_creation":{"ephemeral_5m_input_tokens":"9","ephemeral_1h_input_tokens":true}}`,
		"negative":    `{"input_tokens":1,"cache_creation":{"ephemeral_5m_input_tokens":-5,"ephemeral_1h_input_tokens":-1}}`,
		"fraction":    `{"input_tokens":1,"cache_creation":{"ephemeral_5m_input_tokens":1.5,"ephemeral_1h_input_tokens":1e3}}`,
		"oversized":   `{"input_tokens":1,"cache_creation":{"ephemeral_5m_input_tokens":99999999999999999999,"ephemeral_1h_input_tokens":12345678901234567}}`,
	}
	for name, u := range cases {
		h := newHarness(t)
		e := h.ctx("s", "a", u)
		if hasInt(e, "cacheWrite5mTokens") || hasInt(e, "cacheWrite1hTokens") {
			t.Errorf("%s: %v", name, e.Attrs.Ints)
		}
	}
	// A duplicate key inside the object is a refusal like any other.
	h := newHarness(t)
	evs := h.exchange(Info{}, reqJSON("s", true, userMsg("a")), 200, "application/json",
		jsonAnswer(`{"input_tokens":1,"cache_creation":{"ephemeral_5m_input_tokens":1,"ephemeral_5m_input_tokens":2}}`), 0)
	if len(notes(evs, "unrecognized")) == 0 {
		t.Errorf("duplicate key accepted: %s", kinds(evs))
	}
	// Huge counts keep the event valid and the sums do not wrap.
	h = newHarness(t)
	big := `{"input_tokens":1,"cache_read_input_tokens":9999999999999999,"cache_creation_input_tokens":9999999999999999}`
	h.ctx("s", "a", big)
	e := h.ctx("s", "a", big)
	if str(e, "cacheState") != "hit" || num(e, "cacheExpectedTokens") != 2*9999999999999999 {
		t.Errorf("huge: %v %v", e.Attrs.Strings, e.Attrs.Ints)
	}
	if satAdd(9223372036854775807, 5) != 9223372036854775807 || satAdd(-1, 5) != 0 {
		t.Error("satAdd wraps or accepts a negative")
	}
}

func TestCacheState(t *testing.T) {
	h := newHarness(t)
	e := h.ctx("s", "a", `{"input_tokens":1,"cache_creation_input_tokens":1000,"cache_read_input_tokens":0}`)
	if str(e, "cacheState") != "first" || hasInt(e, "sinceLastMs") || hasInt(e, "cacheExpectedTokens") {
		t.Errorf("first: %v %v", e.Attrs.Strings, e.Attrs.Ints)
	}
	e = h.ctx("s", "a", `{"input_tokens":1,"cache_creation_input_tokens":100,"cache_read_input_tokens":500}`)
	if str(e, "cacheState") != "hit" || num(e, "cacheExpectedTokens") != 1000 {
		t.Errorf("hit at half: %v %v", e.Attrs.Strings, e.Attrs.Ints)
	}
	// expected is now 600; 299*2 < 600
	e = h.ctx("s", "a", `{"input_tokens":1,"cache_creation_input_tokens":900,"cache_read_input_tokens":299}`)
	if str(e, "cacheState") != "miss" || num(e, "cacheExpectedTokens") != 600 {
		t.Errorf("miss: %v %v", e.Attrs.Strings, e.Attrs.Ints)
	}
	e = h.ctx("s", "a", `{"input_tokens":1,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}`)
	if str(e, "cacheState") != "none" {
		t.Errorf("none: %v", e.Attrs.Strings)
	}
	// expected 0 and a previous request: read above zero is a hit, write only is a miss
	e = h.ctx("s", "a", `{"input_tokens":1,"cache_read_input_tokens":5}`)
	if str(e, "cacheState") != "hit" || num(e, "cacheExpectedTokens") != 0 {
		t.Errorf("expected 0, read: %v %v", e.Attrs.Strings, e.Attrs.Ints)
	}
	h.ctx("s", "a", `{"input_tokens":1,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}`)
	e = h.ctx("s", "a", `{"input_tokens":1,"cache_creation_input_tokens":40}`)
	if str(e, "cacheState") != "miss" {
		t.Errorf("expected 0, write only: %v", e.Attrs.Strings)
	}
}

func TestCacheSinceLastMsAndIsolation(t *testing.T) {
	h := newHarness(t)
	u := `{"input_tokens":1,"cache_creation_input_tokens":10,"cache_read_input_tokens":10}`
	h.ctx("s", "a", u)
	h.ctx("s", "b", u) // another thread
	h.clk.t = h.clk.t.Add(5 * time.Second)
	e := h.ctx("s", "a", `{"input_tokens":1,"cache_read_input_tokens":20}`)
	if str(e, "cacheState") != "hit" || num(e, "cacheExpectedTokens") != 20 {
		t.Errorf("threads mixed: %v %v", e.Attrs.Strings, e.Attrs.Ints)
	}
	// start of the previous request of "a" is about 5 s plus a few ticks back
	if ms := num(e, "sinceLastMs"); ms < 5000 || ms > 5200 {
		t.Errorf("sinceLastMs %d", ms)
	}
	// a third thread has no memory of the others
	e = h.ctx("t", "c", u)
	if str(e, "cacheState") != "first" {
		t.Errorf("new thread: %v", e.Attrs.Strings)
	}
}

func TestCacheEvictedThreadIsFirst(t *testing.T) {
	h := newHarness(t)
	u := `{"input_tokens":1,"cache_read_input_tokens":10}`
	h.ctx("s", "a", u)
	for _, th := range h.d.threads {
		h.d.evict(th)
	}
	e := h.ctx("s", "a", u)
	if str(e, "cacheState") != "first" || hasInt(e, "sinceLastMs") {
		t.Errorf("evicted: %v %v", e.Attrs.Strings, e.Attrs.Ints)
	}
}

// Security: a request that gives no usage, or fails, does not change what the
// thread remembers, so an answer cannot reset or forge the baseline.
func TestCacheMemoryUnchangedWithoutUsage(t *testing.T) {
	h := newHarness(t)
	h.ctx("s", "a", `{"input_tokens":1,"cache_read_input_tokens":0,"cache_creation_input_tokens":1000}`)
	var th *thread
	for _, t := range h.d.threads {
		th = t
	}
	before := th.prev
	e := contextEvent(t, h.exchange(Info{}, reqJSON("s", true, userMsg("a")), 200, "application/json",
		[]byte(`{"type":"message","model":"m","content":[]}`), 0))
	if str(e, "cacheState") != "" || hasInt(e, "cacheExpectedTokens") || th.prev != before {
		t.Errorf("no usage: %v %v", e.Attrs.Strings, th.prev)
	}
	h.exchange(Info{}, reqJSON("s", true, userMsg("a")), 429, "application/json", fixture(t, "error_response.json"), 0)
	if th.prev != before {
		t.Errorf("failed request changed memory: %v", th.prev)
	}
	e = h.ctx("s", "a", `{"input_tokens":1,"cache_read_input_tokens":900}`)
	if str(e, "cacheState") != "hit" || num(e, "cacheExpectedTokens") != 1000 {
		t.Errorf("baseline lost: %v %v", e.Attrs.Strings, e.Attrs.Ints)
	}
}

// A side request (no tools, same thread id) keeps the two lifetime counts but
// has no cache state, and does not touch the thread's memory.
func TestCacheSideRequestLeavesMemoryAlone(t *testing.T) {
	h := newHarness(t)
	h.ctx("s", "a", `{"input_tokens":1,"cache_creation_input_tokens":1000}`)
	side := contextEvent(t, h.exchange(Info{}, reqJSON("s", false, userMsg("a")), 200, "application/json",
		jsonAnswer(`{"input_tokens":1,"cache_read_input_tokens":0,"cache_creation_input_tokens":40,`+
			`"cache_creation":{"ephemeral_5m_input_tokens":40,"ephemeral_1h_input_tokens":0}}`), 0))
	if num(side, "side") != 1 || num(side, "cacheWrite5mTokens") != 40 {
		t.Fatalf("side %v", side.Attrs.Ints)
	}
	if str(side, "cacheState") != "" || hasInt(side, "sinceLastMs") || hasInt(side, "cacheExpectedTokens") {
		t.Errorf("side carries a cache state: %v %v", side.Attrs.Strings, side.Attrs.Ints)
	}
	e := h.ctx("s", "a", `{"input_tokens":1,"cache_read_input_tokens":900}`)
	if str(e, "cacheState") != "hit" || num(e, "cacheExpectedTokens") != 1000 {
		t.Errorf("a side request moved the baseline: %v %v", e.Attrs.Strings, e.Attrs.Ints)
	}
}

// Two requests of one thread that finish out of order: the older start never
// replaces the newer memory.
func TestCacheOutOfOrderFinish(t *testing.T) {
	h := newHarness(t)
	run := func(at time.Time, usage string) wire.Event {
		req := reqJSON("s", true, userMsg("a"))
		c := h.d.Begin(Info{ContentLength: int64(len(req))}, at)
		c.RequestData(req, at)
		c.RequestEnd(true, at)
		c.ResponseHead(200, "application/json", false, at)
		c.ResponseData(jsonAnswer(usage), at)
		c.ResponseEnd(true, at)
		c.Close()
		return h.evs[len(h.evs)-1]
	}
	t0 := time.Unix(1_800_000_000, 0)
	run(t0, `{"input_tokens":1,"cache_creation_input_tokens":100}`)
	// B started later and finishes first; A started earlier and finishes last.
	run(t0.Add(20*time.Second), `{"input_tokens":1,"cache_read_input_tokens":70}`)
	e := run(t0.Add(10*time.Second), `{"input_tokens":1,"cache_read_input_tokens":5}`)
	if hasInt(e, "sinceLastMs") && num(e, "sinceLastMs") != 0 && e.Attrs.Ints["sinceLastMs"] < 0 {
		t.Errorf("negative gap %v", e.Attrs.Ints)
	}
	var th *thread
	for _, x := range h.d.threads {
		th = x
	}
	if !th.prev.start.Equal(t0.Add(20*time.Second)) || th.prev.read != 70 {
		t.Errorf("memory replaced by an older request: %+v", th.prev)
	}
	// A later start still replaces it.
	run(t0.Add(30*time.Second), `{"input_tokens":1,"cache_read_input_tokens":9}`)
	if th.prev.read != 9 {
		t.Errorf("later start not stored: %+v", th.prev)
	}
}

// The daemon drops an event with more than wire.MaxEventAttrs attributes, and
// send drops it silently. The fullest event must keep two attributes of room,
// so a new key is noticed here first.
func TestFullestContextEventKeepsHeadroom(t *testing.T) {
	h := newHarness(t)
	tools := `[{"name":"T"},{"name":"mcp__srv__do"}]`
	req := []byte(`{"model":"m","system":"s","output_config":{"effort":"high"},"tools":` + tools +
		`,"messages":[` + userMsg("a") + `]}`)
	ans := []byte(`{"type":"message","model":"m","stop_reason":"end_turn","content":[],"usage":{"input_tokens":3,` +
		`"cache_creation_input_tokens":1200,"cache_read_input_tokens":25000,` +
		`"cache_creation":{"ephemeral_5m_input_tokens":200,"ephemeral_1h_input_tokens":1000},"output_tokens":90}}`)
	var e wire.Event
	for i := 0; i < 2; i++ {
		e = contextEvent(t, h.exchange(Info{RequestClass: "subagent", Beta: "context-1m",
			Fold: Fold{Turns: 12, Bytes: 400000, Reason: "expired"}}, req, 200, "application/json", ans, 0))
	}
	for _, k := range []string{"cacheState", "model", "stopReason", "effort", "requestClass", "thread", "foldReason"} {
		if str(e, k) == "" {
			t.Errorf("fullest event lacks %s: %v", k, e.Attrs.Strings)
		}
	}
	for _, k := range []string{"sinceLastMs", "cacheExpectedTokens", "cacheWrite5mTokens", "cacheWrite1hTokens", "mcpToolDefsBytes", "turn", "foldedTurns", "foldedBytes"} {
		if !hasInt(e, k) {
			t.Errorf("fullest event lacks %s: %v", k, e.Attrs.Ints)
		}
	}
	if n := e.Attrs.Len(); n > wire.MaxEventAttrs-2 {
		t.Errorf("the fullest event has %d attributes; the limit is %d and two are kept free", n, wire.MaxEventAttrs)
	}
}
