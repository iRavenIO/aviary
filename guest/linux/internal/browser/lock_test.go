package browser

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

func TestHeldMethods(t *testing.T) {
	for _, c := range []struct {
		method, params string
		want           bool
	}{
		{"Input.dispatchMouseEvent", `{}`, true},
		{"Input.insertText", `{}`, true},
		{"Page.navigate", `{}`, true},
		{"Target.createTarget", `{}`, true},
		{"DOM.setFileInputFiles", `{}`, true},
		{"Runtime.evaluate", `{"userGesture":true}`, true},
		{"Runtime.callFunctionOn", `{"userGesture":true}`, true},
		// Only read-only commands pass.
		{"Runtime.evaluate", `{"userGesture":false}`, true},
		{"Runtime.evaluate", `{}`, true},
		{"Page.close", `{}`, true},
		{"Fetch.fulfillRequest", `{}`, true},
		{"Fetch.enable", `{}`, true},
		{"DOM.setOuterHTML", `{}`, true},
		{"Runtime.runScript", `{}`, true},
		{"Network.setCookie", `{}`, true},
		{"Some.newMethod", `{}`, true},
		{"DOM.getDocument", `{}`, false},
		{"DOM.querySelectorAll", `{}`, false},
		{"Page.captureScreenshot", `{}`, false},
		{"Page.enable", `{}`, false},
		{"Network.disable", `{}`, false},
		{"Target.getTargets", `{}`, false},
	} {
		if got := held(c.method, json.RawMessage(c.params)); got != c.want {
			t.Fatalf("%s %s: %v", c.method, c.params, got)
		}
	}
}

func TestLockHoldsAgentInputUntilTimeout(t *testing.T) {
	b, f, clock := newTestBrowser(t)
	agent := b.testClient(t)
	b.setLock(true)
	agent.send(map[string]any{"id": 1, "method": "Input.dispatchMouseEvent",
		"params": map[string]any{"type": "mousePressed", "x": 1, "y": 1}})
	// Everything else passes while the lock is held.
	agent.send(map[string]any{"id": 2, "method": "DOM.getDocument", "params": map[string]any{}})
	if m := agent.answer(); string(m["id"]) != "2" {
		t.Fatalf("answer %v", m)
	}
	clock.Advance(LockWait - time.Second)
	b.sync(t)
	// Negative: the held command never reached Chromium and has no answer.
	if f.has("Input.dispatchMouseEvent") || !agent.empty() {
		t.Fatalf("held command passed: %v", methods(f.commands()))
	}
	clock.Advance(time.Second)
	m := agent.answer()
	var e CDPError
	_ = json.Unmarshal(m["error"], &e)
	if string(m["id"]) != "1" || e.Code != -32000 || e.Message != "The person holds the browser. Try again later." {
		t.Fatalf("answer %v", m)
	}
	// Released after the timeout: the failed command does not come back.
	b.setLock(false)
	b.sync(t)
	if f.has("Input.dispatchMouseEvent") {
		t.Fatal("a failed command reached chromium")
	}
}

func TestLockReleaseSendsHeldInOrder(t *testing.T) {
	b, f, clock := newTestBrowser(t)
	agent := b.testClient(t)
	b.setLock(true)
	agent.send(map[string]any{"id": 1, "method": "Page.navigate", "params": map[string]any{"url": "https://a.example/"}})
	agent.send(map[string]any{"id": 2, "method": "Runtime.evaluate", "params": map[string]any{"userGesture": true}})
	b.sync(t)
	if f.has("Page.navigate") || f.has("Runtime.evaluate") {
		t.Fatal("held commands passed")
	}
	b.setLock(false)
	for _, id := range []string{"1", "2"} {
		if m := agent.answer(); string(m["id"]) != id || m["error"] != nil {
			t.Fatalf("answer %v", m)
		}
	}
	cs := f.commands()
	nav, eval := -1, -1
	for i, c := range cs {
		switch c.Method {
		case "Page.navigate":
			nav = i
		case "Runtime.evaluate":
			eval = i
		}
	}
	if nav < 0 || eval < nav {
		t.Fatalf("order %v", methods(cs))
	}
	// The timers of the released commands are stopped.
	clock.Advance(LockWait)
	b.sync(t)
	if !agent.empty() {
		t.Fatalf("late answer %v", agent.next())
	}
}

func TestPageLimitClosesOldestNotAgent(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	for i := 1; i <= PageLimit; i++ {
		f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo(fmt.Sprintf("P%d", i), "https://a.example/")}, "")
	}
	b.sync(t)
	agent := b.testClient(t)
	// The agent works in P1, the oldest page.
	agent.send(map[string]any{"id": 1, "method": "Target.attachToTarget", "params": map[string]any{"targetId": "P1", "flatten": true}})
	var r struct {
		SessionID string `json:"sessionId"`
	}
	_ = json.Unmarshal(agent.answer()["result"], &r)
	agent.send(map[string]any{"id": 2, "method": "Page.navigate", "sessionId": r.SessionID,
		"params": map[string]any{"url": "https://b.example/"}})
	agent.answer()
	// The 21st page.
	agent.send(map[string]any{"id": 3, "method": "Target.createTarget", "params": map[string]any{"url": "about:blank"}})
	agent.answer()
	cs := f.commands()
	closeAt, createAt := -1, -1
	for i, c := range cs {
		switch c.Method {
		case "Target.closeTarget":
			if closeAt >= 0 {
				t.Fatal("more than one page closed")
			}
			closeAt = i
			if id := stringParam(c.Params, "targetId"); id != "P2" {
				t.Fatalf("closed %s, not P2", id)
			}
		case "Target.createTarget":
			createAt = i
		}
	}
	if closeAt < 0 || createAt < closeAt {
		t.Fatalf("commands %v", methods(cs))
	}
	b.sync(t)
	b.mu.Lock()
	n := len(b.tabs.pages())
	b.mu.Unlock()
	if n != PageLimit {
		t.Fatalf("%d pages", n)
	}
}

func TestPopupOverLimitClosesOldest(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	for i := 1; i <= PageLimit+1; i++ {
		f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo(fmt.Sprintf("P%d", i), "")}, "")
	}
	b.sync(t)
	c := f.waitMethod("Target.closeTarget")
	if id := stringParam(c.Params, "targetId"); id != "P1" {
		t.Fatalf("closed %s", id)
	}
}

// setLock takes or gives back the lock without a host (tests only).
func (b *Browser) setLock(on bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.setLockLocked(on)
}

func (b *Browser) isLocked() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.locked
}

// until waits for cond, at most `wait`.
func until(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(wait)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("waited for %s", what)
		}
		time.Sleep(time.Millisecond)
	}
}

// beat sends a heartbeat and waits until the guest handled it: a heartbeat
// that counts replaces the silence timer, and its handler has returned. A
// handler still running keeps the host busy, so a silence that fires then is
// not taken as quiet; a test that advances the clock right after
// must not meet it.
func (b *Browser) beat(t *testing.T, h *hostSide, epoch int64) {
	t.Helper()
	b.mu.Lock()
	before := b.silence
	b.mu.Unlock()
	h.send(proto.BrowserLock{Held: true, Epoch: epoch})
	until(t, "the heartbeat", func() bool {
		b.mu.Lock()
		defer b.mu.Unlock()
		return b.silence != before && b.hostBusy == 0
	})
}

func (h *hostSide) lockState(want proto.BrowserLockState) {
	h.t.Helper()
	if got := h.next("browserLockState").(proto.BrowserLockState); got != want {
		h.t.Fatalf("lock state %+v, want %+v", got, want)
	}
}

func order(t *testing.T, f *fakeChrome, first, second string) {
	t.Helper()
	cs := f.commands()
	a, b := -1, -1
	for i, c := range cs {
		switch c.Method {
		case first:
			a = i
		case second:
			b = i
		}
	}
	if a < 0 || b < a {
		t.Fatalf("order %v", methods(cs))
	}
}

// Negative: a host that goes quiet loses the lock after
// HostSilence. The guest tells the host before the held commands run, in
// their order, and a later heartbeat of that epoch does not lock again.
func TestHostSilenceReleasesLock(t *testing.T) {
	b, f, clock := newTestBrowser(t)
	h := connectHost(t, b)
	b.beat(t, h, 1)
	h.lockState(proto.BrowserLockState{Held: true, Epoch: 1, Reason: "taken"})
	agent := b.testClient(t)
	agent.send(map[string]any{"id": 1, "method": "Page.navigate", "params": map[string]any{"url": "https://a.example/"}})
	agent.send(map[string]any{"id": 2, "method": "Input.dispatchMouseEvent",
		"params": map[string]any{"type": "mousePressed", "x": 1, "y": 1}})
	b.sync(t)
	clock.Advance(HostSilence - time.Second)
	b.sync(t)
	if !b.isLocked() || f.has("Page.navigate") || f.has("Input.dispatchMouseEvent") {
		t.Fatalf("released before the silence: %v", methods(f.commands()))
	}
	clock.Advance(time.Second)
	h.lockState(proto.BrowserLockState{Held: false, Epoch: 1, Reason: "host quiet"})
	for _, id := range []string{"1", "2"} {
		if m := agent.answer(); string(m["id"]) != id || m["error"] != nil {
			t.Fatalf("answer %v", m)
		}
	}
	order(t, f, "Page.navigate", "Input.dispatchMouseEvent")
	// The late heartbeat of the given-back epoch is ignored.
	h.send(proto.BrowserLock{Held: true, Epoch: 1})
	h.send(proto.BrowserLock{Held: false, Epoch: 1}) // a sync point: handled after it
	b.beat(t, h, 2)
	h.lockState(proto.BrowserLockState{Held: true, Epoch: 2, Reason: "taken"})
	if !b.isLocked() {
		t.Fatal("a new Take control did not lock")
	}
}

// Negative: a heartbeat of the given-back epoch alone never locks.
func TestDeadEpochNeverLocks(t *testing.T) {
	b, _, clock := newTestBrowser(t)
	h := connectHost(t, b)
	b.beat(t, h, 4)
	clock.Advance(HostSilence)
	until(t, "the release", func() bool { return !b.isLocked() })
	h.send(proto.BrowserLock{Held: true, Epoch: 4})
	h.send(proto.BrowserLock{Held: false, Epoch: 4})
	h.send(proto.BrowserLock{Held: true, Epoch: 4})
	// A Take control with a new epoch is handled after the three above.
	b.beat(t, h, 5)
	b.mu.Lock()
	epoch := b.lockEpoch
	b.mu.Unlock()
	if epoch != 5 {
		t.Fatalf("epoch %d", epoch)
	}
}

// Heartbeats keep the lock; other host traffic does not.
func TestOnlyHeartbeatsKeepLock(t *testing.T) {
	b, _, clock := newTestBrowser(t)
	handled := make(chan struct{}, 1)
	b.cfg.Logf = func(format string, _ ...any) {
		if format == "browser: host: %s: %v" {
			handled <- struct{}{}
		}
	}
	h := connectHost(t, b)
	b.beat(t, h, 1)
	for range 4 {
		clock.Advance(HostSilence / 2)
		b.beat(t, h, 1)
	}
	clock.Advance(HostSilence - time.Second)
	if !b.isLocked() {
		t.Fatal("a host that sends its heartbeat lost the lock")
	}
	// Other messages of the host are not heartbeats.
	h.send(proto.BrowserDialogAnswer{ID: "d9", Accept: true})
	<-handled // there is no such dialog, and the log says so when the handler is over
	clock.Advance(time.Second)
	until(t, "the release", func() bool { return !b.isLocked() })
}

// Negative: while a host handler runs (it may wait on Chromium),
// the host is not quiet; once it returns, the silence counts again.
func TestBusyHostHandlerKeepsLock(t *testing.T) {
	b, _, clock := newTestBrowser(t)
	h := connectHost(t, b)
	b.beat(t, h, 1)
	b.mu.Lock()
	b.hostBusy++
	b.mu.Unlock()
	clock.Advance(HostSilence * 3)
	if !b.isLocked() {
		t.Fatal("a busy handler cost the lock")
	}
	b.mu.Lock()
	b.hostBusy--
	b.mu.Unlock()
	clock.Advance(HostSilence)
	if b.isLocked() {
		t.Fatal("the lock outlived the silence after the handler")
	}
}

// Negative: a new host connection does not inherit the lock.
func TestNewHostConnectionDropsLock(t *testing.T) {
	b, _, _ := newTestBrowser(t)
	first := connectHost(t, b)
	b.beat(t, first, 1)
	second := connectHost(t, b)
	second.lockState(proto.BrowserLockState{Held: false, Epoch: 1, Reason: "host replaced"})
	if b.isLocked() {
		t.Fatal("the new connection inherited the lock")
	}
	second.send(proto.BrowserLock{Held: true, Epoch: 1})
	b.beat(t, second, 2)
	second.lockState(proto.BrowserLockState{Held: true, Epoch: 2, Reason: "taken"})
}

// Negative: under the lock a script, a page close, a request
// answer and a page edit wait; read-only commands pass.
func TestLockHoldsEveryWriteCommand(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	h := connectHost(t, b)
	b.beat(t, h, 1)
	agent := b.testClient(t)
	agent.send(map[string]any{"id": 1, "method": "Runtime.evaluate",
		"params": map[string]any{"expression": "document.querySelector('#pay').click()"}})
	agent.send(map[string]any{"id": 2, "method": "Page.close", "params": map[string]any{}})
	agent.send(map[string]any{"id": 3, "method": "Fetch.fulfillRequest", "params": map[string]any{"requestId": "r1", "responseCode": 200}})
	agent.send(map[string]any{"id": 4, "method": "DOM.setOuterHTML", "params": map[string]any{"nodeId": 1, "outerHTML": "<p>"}})
	agent.send(map[string]any{"id": 5, "method": "DOM.getDocument", "params": map[string]any{}})
	// Fetch.fulfillRequest is refused outright; DOM.getDocument passes.
	for _, id := range []string{"3", "5"} {
		if m := agent.answer(); string(m["id"]) != id || (id == "5") != (m["error"] == nil) {
			t.Fatalf("answer %v", m)
		}
	}
	b.sync(t)
	for _, m := range []string{"Runtime.evaluate", "Page.close", "Fetch.fulfillRequest", "DOM.setOuterHTML"} {
		if f.has(m) {
			t.Fatalf("%s passed the lock", m)
		}
	}
	if !agent.empty() {
		t.Fatalf("a held command was answered: %v", agent.next())
	}
}

// Negative: when the host connection drops, the held commands go on in
// their order, none is lost and none fails.
func TestHostDropRunsHeldInOrder(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	guest, host := net.Pipe()
	done := make(chan struct{})
	go func() {
		b.ServeHost(context.Background(), guest)
		close(done)
	}()
	r := proto.NewGuestBrowserReader(host)
	go func() {
		for {
			if _, err := r.Read(); err != nil {
				return
			}
		}
	}()
	_ = proto.WriteBrowser(host, proto.BrowserLock{Held: true, Epoch: 1})
	until(t, "the lock", b.isLocked)
	agent := b.testClient(t)
	agent.send(map[string]any{"id": 1, "method": "Target.createTarget", "params": map[string]any{"url": "about:blank"}})
	agent.send(map[string]any{"id": 2, "method": "Page.reload", "params": map[string]any{}})
	b.sync(t)
	if f.has("Target.createTarget") || f.has("Page.reload") {
		t.Fatal("held commands passed under the lock")
	}
	_ = host.Close()
	<-done
	for _, id := range []string{"1", "2"} {
		if m := agent.answer(); string(m["id"]) != id || m["error"] != nil {
			t.Fatalf("answer %v", m)
		}
	}
	order(t, f, "Target.createTarget", "Page.reload")
}

// Negative: a held command whose wait runs out, with the
// lock taken by the host and kept by its heartbeat, answers the lock's error and
// is traced as Aviary.heldTimedOut, without the text it carried.
func TestHeldTimeoutIsTraced(t *testing.T) {
	b, _, clock := newTestBrowser(t)
	h := connectHost(t, b)
	b.beat(t, h, 1)
	agent := b.testClient(t)
	agent.send(map[string]any{"id": 1, "method": "Input.insertText", "params": map[string]any{"text": "hunter2"}})
	agent.send(map[string]any{"id": 2, "method": "Input.dispatchKeyEvent\nforged", "params": map[string]any{}})
	b.sync(t)
	for passed := time.Duration(0); passed < LockWait; passed += HostSilence / 2 {
		clock.Advance(HostSilence / 2)
		if passed+HostSilence/2 < LockWait {
			b.beat(t, h, 1)
		}
	}
	if !b.isLocked() {
		t.Fatal("the heartbeat did not keep the lock")
	}
	for range 2 {
		var e CDPError
		_ = json.Unmarshal(agent.answer()["error"], &e)
		if e != *errHeld {
			t.Fatalf("error %+v", e)
		}
	}
	for _, want := range []string{"Input.insertText", "other"} {
		ev := h.next("browserEvent").(proto.BrowserEvent)
		if ev.Actor != "agent" || ev.Method != heldTimedOut || ev.Detail != want {
			t.Fatalf("event %+v", ev)
		}
		if strings.Contains(fmt.Sprint(ev), "hunter2") || strings.Contains(fmt.Sprint(ev), "forged") {
			t.Fatalf("event carries the agent's text: %+v", ev)
		}
	}
}
