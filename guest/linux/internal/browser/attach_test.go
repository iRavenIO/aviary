package browser

import (
	"bytes"
	"context"
	"encoding/json"
	"sync"
	"testing"
	"time"
)

func lastCommand(f *fakeChrome, match func(command) bool) (command, bool) {
	cs := f.commands()
	for i := len(cs) - 1; i >= 0; i-- {
		if match(cs[i]) {
			return cs[i], true
		}
	}
	return command{}, false
}

// drain returns every message the client got so far, as text.
func drain(tc *testClient) string {
	var all bytes.Buffer
	for {
		select {
		case raw := <-tc.c.q:
			all.Write(raw)
		default:
			return all.String()
		}
	}
}

// No agent auto-attach, at any level, makes a target wait;
// under the lock the agent's resume still passes, so an iframe or a popup the
// person opens is never left paused.
func TestNoTargetWaitsForTheAgent(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://a.example/")}, "")
	b.sync(t)
	tc := b.testClient(t)
	tc.send(map[string]any{"id": 1, "method": "Target.attachToTarget", "params": map[string]any{"targetId": "P1", "flatten": true}})
	var res struct {
		SessionID string `json:"sessionId"`
	}
	_ = json.Unmarshal(tc.answer()["result"], &res)
	for i, c := range []struct {
		method, sid string
	}{{"Target.setAutoAttach", res.SessionID}, {"Target.setAutoAttach", ""}, {"Target.autoAttachRelated", ""}} {
		tc.send(map[string]any{"id": 10 + i, "method": c.method, "sessionId": c.sid, "params": map[string]any{
			"targetId": "P1", "autoAttach": true, "waitForDebuggerOnStart": true, "flatten": true}})
		if a := tc.answer(); len(a["error"]) != 0 {
			t.Fatalf("%s %q: %s", c.method, c.sid, a["error"])
		}
		got, ok := lastCommand(f, func(x command) bool { return x.Method == c.method && x.SessionID == c.sid })
		if !ok || !bytes.Contains(got.Params, []byte(`"waitForDebuggerOnStart":false`)) {
			t.Fatalf("%s %q reached chromium as %s", c.method, c.sid, got.Params)
		}
	}
	// The person takes the lock; a child frame and a popup attach.
	b.setLock(true)
	f.event("Target.attachedToTarget", map[string]any{"sessionId": "CHILD",
		"targetInfo": map[string]any{"targetId": "F1", "type": "iframe"}, "waitingForDebugger": false}, res.SessionID)
	f.event("Target.attachedToTarget", map[string]any{"sessionId": "POPUP",
		"targetInfo": pageInfo("P2", "https://login.example/"), "waitingForDebugger": false}, "")
	b.sync(t)
	for i, sid := range []string{"CHILD", "POPUP"} {
		tc.send(map[string]any{"id": 20 + i, "method": "Runtime.runIfWaitingForDebugger", "sessionId": sid, "params": map[string]any{}})
		if a := tc.answer(); len(a["error"]) != 0 {
			t.Fatalf("resume of %s under the lock: %s", sid, a["error"])
		}
	}
}

// The proxy's own attach and an auto-attach to the same tab keep
// their own sessions, in both orders; the agent never gets the proxy's.
func TestOwnAttachAndAutoAttachKeepTheirSessions(t *testing.T) {
	for _, autoFirst := range []bool{true, false} {
		b, f, _ := newTestBrowser(t)
		tc := b.testClient(t)
		tc.send(map[string]any{"id": 1, "method": "Target.setAutoAttach", "params": map[string]any{"autoAttach": true, "flatten": true}})
		tc.answer()
		auto := map[string]any{"sessionId": "AUTO", "targetInfo": pageInfo("P1", ""), "waitingForDebugger": false}
		own := map[string]any{"sessionId": "OWN", "targetInfo": pageInfo("P1", ""), "waitingForDebugger": false}
		f.setAnswer(func(c command) (any, bool) {
			if c.Method != "Target.attachToTarget" {
				return nil, false
			}
			if autoFirst {
				f.event("Target.attachedToTarget", auto, "")
				f.event("Target.attachedToTarget", own, "")
			} else {
				f.event("Target.attachedToTarget", own, "")
				f.event("Target.attachedToTarget", auto, "")
			}
			return map[string]any{"sessionId": "OWN"}, true
		})
		// The proxy attaches to a new page itself.
		f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://a.example/")}, "")
		b.sync(t)
		sid, err := b.ownSession(context.Background(), "P1")
		if err != nil || sid != "OWN" {
			t.Fatalf("autoFirst %v: own session %q %v", autoFirst, sid, err)
		}
		b.sync(t)
		b.mu.Lock()
		ownS, autoS := b.sessions["OWN"], b.sessions["AUTO"]
		owns := 0
		for _, s := range b.sessions {
			if s.own {
				owns++
			}
		}
		b.mu.Unlock()
		if ownS == nil || !ownS.own || len(ownS.owners) != 0 || autoS == nil || autoS.own || !autoS.owners[tc.c] || owns != 1 {
			t.Fatalf("autoFirst %v: own %+v auto %+v owns %d", autoFirst, ownS, autoS, owns)
		}
		got := drain(tc)
		if bytes.Contains([]byte(got), []byte(`"OWN"`)) || !bytes.Contains([]byte(got), []byte(`"AUTO"`)) {
			t.Fatalf("autoFirst %v: the agent got %s", autoFirst, got)
		}
		if _, ok := lastCommand(f, func(x command) bool {
			return x.Method == "Target.detachFromTarget" && bytes.Contains(x.Params, []byte(`"OWN"`))
		}); ok {
			t.Fatalf("autoFirst %v: the proxy's own session was detached", autoFirst)
		}
	}
}

// Chromium's one switch is on while any agent wants it; the flag
// is set only when Chromium accepts, and read with exact keys. An
// auto-attached browser target is detached.
func TestAutoAttachFlagFollowsChromium(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	a, c := b.testClient(t), b.testClient(t)
	// Chromium attaches the existing targets before it answers (seen in a VM).
	f.setAnswer(func(x command) (any, bool) {
		if x.Method != "Target.setAutoAttach" {
			return nil, false
		}
		f.event("Target.attachedToTarget", map[string]any{"sessionId": "TAB1",
			"targetInfo": map[string]any{"targetId": "T1", "type": "tab"}, "waitingForDebugger": false}, "")
		return map[string]any{}, true
	})
	a.send(map[string]any{"id": 1, "method": "Target.setAutoAttach", "params": map[string]any{"autoAttach": true, "flatten": true}})
	if got := a.next(); !bytes.Contains(got["params"], []byte(`"TAB1"`)) {
		t.Fatalf("the existing tab's attach did not reach the agent: %v", got)
	}
	a.answer()
	f.setAnswer(nil)
	b.mu.Lock()
	tab := b.sessions["TAB1"]
	b.mu.Unlock()
	if tab == nil || !tab.owners[a.c] {
		t.Fatal("the existing tab's session is not the agent's")
	}
	c.send(map[string]any{"id": 1, "method": "Target.setAutoAttach", "params": map[string]any{"autoAttach": false, "flatten": true}})
	c.answer()
	got, _ := lastCommand(f, func(x command) bool { return x.Method == "Target.setAutoAttach" })
	if !bytes.Contains(got.Params, []byte(`"autoAttach":true`)) {
		t.Fatalf("one agent turned the other's auto-attach off: %s", got.Params)
	}
	c.send(map[string]any{"id": 2, "method": "Target.setAutoAttach", "params": map[string]any{"AutoAttach": true, "flatten": true}})
	c.answer()
	f.setAnswer(func(x command) (any, bool) {
		if x.Method != "Target.setAutoAttach" {
			return nil, false
		}
		f.emit(map[string]any{"id": x.ID, "error": map[string]any{"code": -32602, "message": "refused"}})
		return nil, true
	})
	c.send(map[string]any{"id": 3, "method": "Target.setAutoAttach", "params": map[string]any{"autoAttach": true, "flatten": true}})
	c.answer()
	f.setAnswer(nil)
	b.mu.Lock()
	aOn, cOn := a.c.autoAttach, c.c.autoAttach
	b.mu.Unlock()
	if !aOn || cOn {
		t.Fatalf("flags a %v c %v", aOn, cOn)
	}
	f.event("Target.attachedToTarget", map[string]any{"sessionId": "BROWSER",
		"targetInfo": map[string]any{"targetId": "B0", "type": "browser"}, "waitingForDebugger": false}, "")
	f.waitFor(func(x command) bool {
		return x.Method == "Target.detachFromTarget" && bytes.Contains(x.Params, []byte(`"BROWSER"`))
	})
	if bytes.Contains([]byte(drain(a)), []byte(`"BROWSER"`)) {
		t.Fatal("an agent got a browser-target session")
	}
}

// Agent connections close before Browser.close; Stop and a save
// at the same time both end.
func TestShutdownClosesAgentsFirst(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	tc := b.testClient(t)
	var mu sync.Mutex
	closedFirst := false
	f.setAnswer(func(x command) (any, bool) {
		if x.Method == "Browser.close" {
			select {
			case <-tc.c.closed:
				mu.Lock()
				closedFirst = true
				mu.Unlock()
			default:
			}
		}
		return nil, false
	})
	b.SetRun(RunHooks{Transfer: (&fakeBulk{}).transfer})
	done := make(chan struct{}, 2)
	go func() { b.Stop(); done <- struct{}{} }()
	go func() { _, _ = b.saveProfile(context.Background()); done <- struct{}{} }()
	for range 2 {
		select {
		case <-done:
		case <-time.After(3 * CloseWait):
			t.Fatal("Stop and saveProfile did not both end")
		}
	}
	mu.Lock()
	defer mu.Unlock()
	if !closedFirst {
		t.Fatal("an agent connection was open when Browser.close went out")
	}
}
