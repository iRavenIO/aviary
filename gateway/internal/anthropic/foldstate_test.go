package anthropic

import (
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

func foldAnswer(usage string) []byte {
	return []byte(`{"type":"message","model":"m","stop_reason":"end_turn","content":[{"type":"text","text":"ok"}],"usage":` + usage + `}`)
}

// ReadRequestKey gives the thread id the decoder files the request under,
// and one chain hash per message.
func TestReadRequestKeyMatchesTheDecoder(t *testing.T) {
	h := newHarness(t)
	req := reqJSON("s", true, userMsg("a"), asstMsg("b"), userMsg("c"))
	e := contextEvent(t, h.exchange(Info{}, req, 200, "application/json", foldAnswer(`{"input_tokens":3,"output_tokens":1}`), 0))
	k, ok := ReadRequestKey(req, 0)
	if !ok || k.Side || len(k.Chains) != 3 {
		t.Fatalf("key %+v ok %v", k, ok)
	}
	if str(e, "thread") != k.ThreadID {
		t.Fatalf("thread %q, key %q", str(e, "thread"), k.ThreadID)
	}
	h.d.mu.Lock()
	for _, c := range k.Chains {
		if _, seen := h.d.seen[digest(c)]; !seen {
			t.Errorf("chain %x is not one the decoder stored", c[:4])
		}
	}
	h.d.mu.Unlock()
	if side, ok := ReadRequestKey(reqJSON("s", false, userMsg("a")), 0); !ok || !side.Side {
		t.Fatalf("a request without tools is not a side request: %+v", side)
	}
	if _, ok := ReadRequestKey(req, 2); ok {
		t.Error("a body over the message limit was read")
	}
	if _, ok := ReadRequestKey(req, 3); !ok {
		t.Error("a body at the message limit was refused")
	}
	for _, bad := range []string{"", "{}", `{"messages":[]}`, `{"messages":[{"role":"user","content":7}]}`, `{"messages":[]} x`} {
		if _, ok := ReadRequestKey([]byte(bad), 0); ok {
			t.Errorf("ReadRequestKey accepted %q", bad)
		}
	}
}

// The view holds the previous request's lifetime, input and window, and
// AddFold refuses a view that is out of date.
func TestFoldViewAndAddFold(t *testing.T) {
	h := newHarness(t)
	req := reqJSON("s", true, userMsg("a"))
	k, _ := ReadRequestKey(req, 0)
	if v := h.d.FoldView(k.ThreadID, h.clk.t); v.Known || h.d.AddFold(v, FoldPoint{K: 2, Mode: "rules"}) {
		t.Fatal("a thread the decoder does not hold has a view")
	}
	h.exchange(Info{Beta: "context-1m"}, req, 200, "application/json",
		foldAnswer(`{"input_tokens":5,"cache_read_input_tokens":7,"cache_creation_input_tokens":11,"cache_creation":{"ephemeral_1h_input_tokens":11},"output_tokens":1}`), 0)
	now := h.clk.t.Add(10 * time.Minute)
	v := h.d.FoldView(k.ThreadID, now)
	if !v.Known || v.Lifetime != time.Hour || v.Input != 23 || v.Window != ContextWindowLong || len(v.Points) != 0 {
		t.Fatalf("view %+v", v)
	}
	if v.Since < 10*time.Minute {
		t.Fatalf("since %v", v.Since)
	}
	if h.d.AddFold(v, FoldPoint{K: 0, Mode: "rules"}) {
		t.Fatal("AddFold accepted K 0")
	}
	if !h.d.AddFold(v, FoldPoint{K: 4, Chain: Chain{1}, Mode: "model"}) {
		t.Fatal("AddFold refused a fresh view")
	}
	if h.d.AddFold(v, FoldPoint{K: 6, Chain: Chain{2}, Mode: "rules"}) {
		t.Fatal("AddFold accepted a view read before the last change")
	}
	v2 := h.d.FoldView(k.ThreadID, now)
	if len(v2.Points) != 1 || v2.Points[0] != (FoldPoint{K: 4, Chain: Chain{1}, Mode: "model"}) {
		t.Fatalf("points %+v", v2.Points)
	}
	h.exchange(Info{}, req, 200, "application/json", foldAnswer(`{"input_tokens":5,"output_tokens":1}`), 0)
	if v4 := h.d.FoldView(k.ThreadID, now); v4.Lifetime != 5*time.Minute || v4.Window != ContextWindow {
		t.Fatalf("five-minute write: %+v", v4)
	}
}

// A thread keeps MaxFoldPoints points, newest last; the same point again
// moves to the newest place; a fifth drops the oldest.
func TestFoldPointsAgeOut(t *testing.T) {
	h := newHarness(t)
	req := reqJSON("s", true, userMsg("a"))
	h.exchange(Info{}, req, 200, "application/json", foldAnswer(`{"input_tokens":5,"output_tokens":1}`), 0)
	k, _ := ReadRequestKey(req, 0)
	add := func(p FoldPoint) {
		t.Helper()
		if !h.d.AddFold(h.d.FoldView(k.ThreadID, h.clk.t), p) {
			t.Fatalf("AddFold %+v refused", p)
		}
	}
	for i := 1; i <= 4; i++ {
		add(FoldPoint{K: i + 1, Chain: Chain{byte(i)}, Mode: "rules"})
	}
	add(FoldPoint{K: 2, Chain: Chain{1}, Mode: "rules"}) // again: now newest
	add(FoldPoint{K: 9, Chain: Chain{9}, Mode: "rules"}) // drops K 3, now the oldest
	got := h.d.FoldView(k.ThreadID, h.clk.t).Points
	want := []FoldPoint{{4, Chain{3}, "rules"}, {5, Chain{4}, "rules"}, {2, Chain{1}, "rules"}, {9, Chain{9}, "rules"}}
	if len(got) != len(want) {
		t.Fatalf("points %+v", got)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("points %+v, want %+v", got, want)
		}
	}
}

// Match picks the point the request carries, the latest index when several
// do, and only in the same mode.
func TestFoldMatch(t *testing.T) {
	chains := []Chain{{1}, {2}, {3}, {4}, {5}}
	// Point {K, Chain} matches when chains[K-1] is Chain.
	v := FoldView{Points: []FoldPoint{{2, Chain{2}, "rules"}, {4, Chain{4}, "rules"}, {3, Chain{30}, "rules"}, {5, Chain{5}, "rules"}, {4, Chain{4}, "model"}}}
	if p, ok := v.Match(chains, "rules"); !ok || p.K != 4 {
		t.Fatalf("match %+v %v", p, ok)
	}
	if p, ok := v.Match(chains, "model"); !ok || p.K != 4 || p.Mode != "model" {
		t.Fatalf("model match %+v %v", p, ok)
	}
	if _, ok := v.Match(chains[:1], "rules"); ok {
		t.Fatal("a point past the request's messages matched")
	}
	if _, ok := v.Match([]Chain{{7}, {8}, {9}, {10}}, "rules"); ok {
		t.Fatal("a changed history matched")
	}
}

// Many requests of one thread that decide at once: exactly one changes the
// fold points from each view.
func TestAddFoldConcurrent(t *testing.T) {
	h := newHarness(t)
	req := reqJSON("s", true, userMsg("a"))
	h.exchange(Info{}, req, 200, "application/json", foldAnswer(`{"input_tokens":5,"output_tokens":1}`), 0)
	k, _ := ReadRequestKey(req, 0)
	v := h.d.FoldView(k.ThreadID, h.clk.t)
	var wg sync.WaitGroup
	var mu sync.Mutex
	won := 0
	for i := 1; i <= 16; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if h.d.AddFold(v, FoldPoint{K: i + 1, Chain: Chain{byte(i)}, Mode: "rules"}) {
				mu.Lock()
				won++
				mu.Unlock()
			}
			_ = h.d.FoldView(k.ThreadID, h.clk.t)
		}()
	}
	wg.Wait()
	if won != 1 {
		t.Fatalf("%d requests changed the fold points from one view", won)
	}
}

// The fold attributes reach the context event; an unknown word does not.
func TestFoldAttributes(t *testing.T) {
	h := newHarness(t)
	req := reqJSON("s", true, userMsg("a"))
	ans := foldAnswer(`{"input_tokens":5,"output_tokens":1}`)
	e := contextEvent(t, h.exchange(Info{Fold: Fold{Turns: 3, Bytes: 40000, Reason: "expired"}}, req, 200, "application/json", ans, 0))
	if str(e, wire.AttrFoldReason) != "expired" || num(e, wire.AttrFoldedTurns) != 3 || num(e, wire.AttrFoldedBytes) != 40000 {
		t.Fatalf("attrs %v %v", e.Attrs.Strings, e.Attrs.Ints)
	}
	for _, bad := range []string{"Expired", "x", ""} {
		e = contextEvent(t, h.exchange(Info{Fold: Fold{Turns: 1, Bytes: 1, Reason: bad}}, req, 200, "application/json", ans, 0))
		if str(e, wire.AttrFoldReason) != "" || hasInt(e, wire.AttrFoldedTurns) || hasInt(e, wire.AttrFoldedBytes) {
			t.Errorf("word %q reached the event: %v %v", bad, e.Attrs.Strings, e.Attrs.Ints)
		}
	}
	if h.d.Invalid() != 0 {
		t.Fatalf("%d events failed their check", h.d.Invalid())
	}
}

// An error answer to a folded body still shows the fold, so the log does not
// read as if the whole body was sent; an unfolded one carries no fold.
func TestFoldAttributesOnModelError(t *testing.T) {
	h := newHarness(t)
	req := reqJSON("s", true, userMsg("a"))
	ans := []byte(`{"type":"error","error":{"type":"invalid_request_error","message":"bad"}}`)
	errs := notes(h.exchange(Info{Fold: Fold{Turns: 4, Bytes: 50000, Reason: "full"}}, req, 400, "application/json", ans, 0), "model-error")
	if len(errs) != 1 {
		t.Fatalf("%d model-error events", len(errs))
	}
	e := errs[0]
	if str(e, wire.AttrFoldReason) != "full" || num(e, wire.AttrFoldedTurns) != 4 || num(e, wire.AttrFoldedBytes) != 50000 || num(e, "httpStatus") != 400 {
		t.Fatalf("attrs %v %v", e.Attrs.Strings, e.Attrs.Ints)
	}
	errs = notes(h.exchange(Info{}, req, 400, "application/json", ans, 0), "model-error")
	if len(errs) != 1 || str(errs[0], wire.AttrFoldReason) != "" || hasInt(errs[0], wire.AttrFoldedTurns) {
		t.Fatalf("unfolded error carries a fold: %v", errs)
	}
	if h.d.Invalid() != 0 {
		t.Fatalf("%d events failed their check", h.d.Invalid())
	}
}
