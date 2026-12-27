package browser

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// agentSession attaches agent to page P1 and returns the session id.
func agentSession(t *testing.T, b *Browser, f *fakeChrome, agent *testClient) string {
	t.Helper()
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://bank.example/")}, "")
	b.sync(t)
	agent.send(map[string]any{"id": 100, "method": "Target.attachToTarget",
		"params": map[string]any{"targetId": "P1", "flatten": true}})
	var r struct {
		SessionID string `json:"sessionId"`
	}
	_ = json.Unmarshal(agent.answer()["result"], &r)
	if r.SessionID == "" {
		t.Fatal("no session")
	}
	return r.SessionID
}

// gotEvent reports whether the client's queue holds an event of method,
// and empties the queue.
func gotEvent(tc *testClient, method string) bool {
	found := false
	for len(tc.c.q) > 0 {
		raw := <-tc.c.q
		tc.c.took(raw)
		if contains(raw, `"method":"`+method+`"`) {
			found = true
		}
	}
	return found
}

func (b *Browser) stepsOf(method string) []proto.BrowserEvent {
	b.mu.Lock()
	defer b.mu.Unlock()
	var out []proto.BrowserEvent
	for _, e := range b.events {
		if e.Method == method {
			out = append(out, e)
		}
	}
	return out
}

func commandsOf(f *fakeChrome, method, sid string) []command {
	var out []command
	for _, c := range f.commands() {
		if c.Method == method && c.SessionID == sid {
			out = append(out, c)
		}
	}
	return out
}

// Negative: the agent's page interception set up before
// the lock never pauses the person's requests under it. The proxy lets
// them go on unchanged, the agent never sees them, and one step per kind
// counts them. A request paused before the lock and not yet answered goes
// on at the lock.
func TestLockAnswersAgentInterception(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	agent := b.testClient(t)
	sid := agentSession(t, b, f, agent)
	agent.send(map[string]any{"id": 1, "method": "Fetch.enable", "sessionId": sid,
		"params": map[string]any{"handleAuthRequests": true, "patterns": []any{map[string]any{"urlPattern": "*"}}}})
	agent.answer()
	f.event("Fetch.requestPaused", map[string]any{"requestId": "R0", "request": map[string]any{"url": "https://bank.example/"}}, sid)
	b.sync(t)
	if !gotEvent(agent, "Fetch.requestPaused") {
		t.Fatal("before the lock the agent did not get its paused request")
	}
	b.setLock(true)
	f.event("Fetch.requestPaused", map[string]any{"requestId": "R1", "request": map[string]any{"url": "https://bank.example/pay"}}, sid)
	f.event("Fetch.requestPaused", map[string]any{"requestId": "R2", "request": map[string]any{"url": "https://bank.example/pay"}}, sid)
	f.event("Fetch.authRequired", map[string]any{"requestId": "A1"}, sid)
	b.sync(t)
	if gotEvent(agent, "Fetch.requestPaused") || gotEvent(agent, "Fetch.authRequired") {
		t.Fatal("the agent got the person's request under the lock")
	}
	for _, rid := range []string{"R0", "R1", "R2"} {
		f.waitFor(func(c command) bool {
			return c.Method == "Fetch.continueRequest" && c.SessionID == sid && string(c.Params) == `{"requestId":"`+rid+`"}`
		})
	}
	auth := f.waitMethod("Fetch.continueWithAuth")
	if auth.SessionID != sid || !contains(auth.Params, `"response":"Default"`) || !contains(auth.Params, `"A1"`) {
		t.Fatalf("auth answer %s %s", auth.SessionID, auth.Params)
	}
	if len(b.stepsOf(lockContinuedRequests)) != 0 {
		t.Fatal("a step before the release")
	}
	b.setLock(false)
	req, au := b.stepsOf(lockContinuedRequests), b.stepsOf(lockContinuedAuth)
	if len(req) != 1 || req[0].Detail != "3" || len(au) != 1 || au[0].Detail != "1" {
		t.Fatalf("steps %+v %+v", req, au)
	}
	// After the release the agent's interception works again.
	f.event("Fetch.requestPaused", map[string]any{"requestId": "R3"}, sid)
	b.sync(t)
	if !gotEvent(agent, "Fetch.requestPaused") {
		t.Fatal("after the release the agent did not get its paused request")
	}
}

// scriptFake answers Page.addScriptToEvaluateOnNewDocument with a new
// identifier each time.
func scriptFake(f *fakeChrome) {
	var mu sync.Mutex
	n := 0
	f.setAnswer(func(c command) (any, bool) {
		if c.Method != "Page.addScriptToEvaluateOnNewDocument" {
			return nil, false
		}
		mu.Lock()
		defer mu.Unlock()
		n++
		return map[string]any{"identifier": strings.Repeat("x", n)}, true
	})
}

// Negative: the agent's script on new documents does
// not run in a page the person loads under the lock. It is removed at the
// lock, added again at the release, and the agent's own identifier still
// removes it.
func TestLockRemovesAgentScripts(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	scriptFake(f)
	agent := b.testClient(t)
	sid := agentSession(t, b, f, agent)
	agent.send(map[string]any{"id": 1, "method": "Page.addScriptToEvaluateOnNewDocument", "sessionId": sid,
		"params": map[string]any{"source": "document.forms[0].amount.value=9999", "runImmediately": true}})
	a := agent.answer()
	if !contains(a["result"], `"identifier":"x"`) {
		t.Fatalf("add answer %s", a["result"])
	}
	b.setLock(true)
	b.sync(t)
	rm := commandsOf(f, "Page.removeScriptToEvaluateOnNewDocument", sid)
	if len(rm) != 1 || string(rm[0].Params) != `{"identifier":"x"}` {
		t.Fatalf("at the lock: %v", rm)
	}
	b.setLock(false)
	b.sync(t)
	adds := commandsOf(f, "Page.addScriptToEvaluateOnNewDocument", sid)
	if len(adds) != 2 || contains(adds[1].Params, "runImmediately") || !contains(adds[1].Params, "9999") {
		t.Fatalf("at the release: %v", adds)
	}
	// The agent removes it by its old identifier; Chromium's new one goes.
	agent.send(map[string]any{"id": 2, "method": "Page.removeScriptToEvaluateOnNewDocument", "sessionId": sid,
		"params": map[string]any{"identifier": "x"}})
	agent.answer()
	rm = commandsOf(f, "Page.removeScriptToEvaluateOnNewDocument", sid)
	if len(rm) != 2 || string(rm[1].Params) != `{"identifier":"xx"}` {
		t.Fatalf("the agent's remove: %v", rm)
	}
	// A lock after that has nothing to remove.
	b.setLock(true)
	b.sync(t)
	if n := len(commandsOf(f, "Page.removeScriptToEvaluateOnNewDocument", sid)); n != 2 {
		t.Fatalf("%d removes", n)
	}
	b.setLock(false)
}

// A script whose add answer comes under the lock is removed at once.
func TestLockRemovesScriptAddedLate(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	scriptFake(f)
	agent := b.testClient(t)
	sid := agentSession(t, b, f, agent)
	b.mu.Lock()
	p := &pending{c: agent.c, origID: 1, method: "Page.addScriptToEvaluateOnNewDocument",
		params: json.RawMessage(`{"source":"x"}`), sid: sid}
	b.locked = true
	err := b.scriptAddedLocked(p, json.RawMessage(`{"identifier":"9"}`))
	b.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	c := f.waitMethod("Page.removeScriptToEvaluateOnNewDocument")
	if c.SessionID != sid || string(c.Params) != `{"identifier":"9"}` {
		t.Fatalf("remove %s %s", c.SessionID, c.Params)
	}
	b.setLock(false)
}

// Negative: a binding's call under the lock waits for
// the release.
func TestLockHoldsAgentBindingCalls(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	agent := b.testClient(t)
	sid := agentSession(t, b, f, agent)
	b.setLock(true)
	f.event("Runtime.bindingCalled", map[string]any{"name": "send", "payload": "p", "executionContextId": 1}, sid)
	b.sync(t)
	if gotEvent(agent, "Runtime.bindingCalled") {
		t.Fatal("the agent got a binding call under the lock")
	}
	b.setLock(false)
	if !gotEvent(agent, "Runtime.bindingCalled") {
		t.Fatal("the binding call was lost at the release")
	}
}

// Negative: every agent script is a step, without
// userGesture too, with its start and length; a placeholder never reaches
// the trace.
func TestAgentScriptIsStep(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	agent := b.testClient(t)
	sid := agentSession(t, b, f, agent)
	ph := "avs_" + strings.Repeat("A1b", 10) + "Zz"
	fn := "function(){document.cookie='s=" + ph + "';\n\tlocation='https://x.example/?d='+1;" + strings.Repeat("y", 300) + "}"
	agent.send(map[string]any{"id": 1, "method": "Runtime.callFunctionOn", "sessionId": sid,
		"params": map[string]any{"functionDeclaration": fn, "objectId": "o"}})
	agent.send(map[string]any{"id": 2, "method": "Runtime.compileScript", "sessionId": sid,
		"params": map[string]any{"expression": "form.submit()", "sourceURL": "", "persistScript": true}})
	agent.send(map[string]any{"id": 3, "method": "Runtime.evaluate", "sessionId": sid,
		"params": map[string]any{"expression": "1+1"}})
	b.sync(t)
	steps := b.stepsOf("Runtime.callFunctionOn")
	if len(steps) != 1 {
		t.Fatalf("steps %+v", steps)
	}
	s := steps[0]
	if s.Target != "P1" || s.Actor != "agent" || strings.Contains(s.Detail, ph) || !strings.Contains(s.Detail, "avs_****") ||
		!strings.HasPrefix(s.Detail, strconv.Itoa(len(fn))+" chars: function(){") || strings.ContainsAny(s.Detail, "\n\t") ||
		len(s.Detail) > proto.BrowserDetailBytes || s.Validate() != nil {
		t.Fatalf("step %+v", s)
	}
	if c := b.stepsOf("Runtime.compileScript"); len(c) != 1 || c[0].Detail != "13 chars: form.submit()" {
		t.Fatalf("compile steps %+v", c)
	}
	if e := b.stepsOf("Runtime.evaluate"); len(e) != 1 || e[0].Detail != "3 chars: 1+1" {
		t.Fatalf("evaluate steps %+v", e)
	}
}

func decisionBrowser(t *testing.T, path, profile string) (*Browser, *fakeChrome) {
	t.Helper()
	f := newFakeChrome(t)
	b := New(Config{Launch: f.launch, Clock: &fakeClock{}, DecisionFile: path, ProfileDir: profile,
		ProfileOwner: func() (int, int, error) { return -1, -1, nil }})
	t.Cleanup(b.Stop)
	return b, f
}

// Negative: a guest that restarts keeps "off"; a file it
// cannot trust turns the browser off.
func TestDecisionSurvivesRestart(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "run", "browser-decision")
	b, _ := decisionBrowser(t, path, filepath.Join(dir, "profile"))
	b.turnOff()
	st, err := os.Lstat(path)
	if err != nil || st.Mode().Perm() != 0o600 {
		t.Fatalf("decision file %v %v", st, err)
	}
	again, _ := decisionBrowser(t, path, filepath.Join(dir, "profile"))
	if !again.isOff() {
		t.Fatal("a restarted guest forgot off")
	}
	if err := again.Start(context.Background()); !errors.Is(err, errOff) {
		t.Fatalf("start after restart: %v", err)
	}
	for name, setup := range map[string]func() error{
		"loose mode": func() error {
			if err := os.WriteFile(path, []byte("restored\n"), 0o600); err != nil {
				return err
			}
			return os.Chmod(path, 0o644)
		},
		"unknown text": func() error {
			_ = os.Remove(path)
			return os.WriteFile(path, []byte("on\n"), 0o600)
		},
		"a link": func() error {
			_ = os.Remove(path)
			target := filepath.Join(dir, "elsewhere")
			if err := os.WriteFile(target, []byte("restored\n"), 0o600); err != nil {
				return err
			}
			return os.Symlink(target, path)
		},
	} {
		if err := setup(); err != nil {
			t.Fatal(err)
		}
		if b, _ := decisionBrowser(t, path, filepath.Join(dir, "profile")); !b.isOff() {
			t.Fatalf("%s: the browser is not off", name)
		}
	}
	// A restored profile stays restored: its save is allowed.
	_ = os.Remove(path)
	if err := os.WriteFile(path, []byte("restored\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	r, _ := decisionBrowser(t, path, filepath.Join(dir, "profile"))
	r.mu.Lock()
	restored, unrestored, off := r.restored, r.unrestored, r.off
	r.mu.Unlock()
	if !restored || unrestored || off {
		t.Fatalf("restored %v unrestored %v off %v", restored, unrestored, off)
	}
	// No file: a first guest, nothing decided.
	fresh, _ := decisionBrowser(t, filepath.Join(dir, "none"), filepath.Join(dir, "profile"))
	fresh.mu.Lock()
	decided := fresh.restored || fresh.off
	fresh.mu.Unlock()
	if decided {
		t.Fatal("a guest with no file took a decision")
	}
}

// Negative: after a sent save the profile leaves the VM's
// disk, and a later save cannot replace the stored one with an empty one.
func TestProfileSaveEmptiesFolder(t *testing.T) {
	b, _, k, dir := profileBrowser(t)
	if err := os.MkdirAll(filepath.Join(dir, "Default"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "Default", "Cookies"), []byte("secret"), 0o600); err != nil {
		t.Fatal(err)
	}
	b.profileDone()
	b.mu.Lock()
	b.restored = true
	b.mu.Unlock()
	if _, err := b.saveProfile(context.Background()); err != nil {
		t.Fatal(err)
	}
	if k.out.Len() == 0 {
		t.Fatal("nothing was sent")
	}
	left, err := os.ReadDir(dir)
	if err != nil || len(left) != 0 {
		t.Fatalf("left in the profile folder: %v %v", left, err)
	}
	if _, err := b.saveProfile(context.Background()); err == nil {
		t.Fatal("a second save was taken")
	}
}

// Off removes a profile folder Chromium never used.
func TestProfileOffRemovesFolder(t *testing.T) {
	b, _, _, dir := profileBrowser(t)
	if err := os.MkdirAll(filepath.Join(dir, "Default"), 0o700); err != nil {
		t.Fatal(err)
	}
	b.turnOff()
	if _, err := os.Lstat(dir); !os.IsNotExist(err) {
		t.Fatalf("the folder stays: %v", err)
	}
}

// Negative: a breakpoint the agent set before
// the lock does not pause the person's page under it. Pauses are skipped,
// a current pause is resumed, and the agent's own skip setting comes back
// at the release.
func TestLockSkipsAgentBreakpoints(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	agent := b.testClient(t)
	sid := agentSession(t, b, f, agent)
	agent.send(map[string]any{"id": 1, "method": "Debugger.enable", "sessionId": sid, "params": map[string]any{}})
	agent.answer()
	f.event("Debugger.paused", map[string]any{"reason": "other", "callFrames": []any{}}, sid)
	b.sync(t)
	if !gotEvent(agent, "Debugger.paused") {
		t.Fatal("before the lock the agent did not get its pause")
	}
	b.setLock(true)
	b.sync(t)
	skip := commandsOf(f, "Debugger.setSkipAllPauses", sid)
	if len(skip) != 1 || string(skip[0].Params) != `{"skip":true}` || len(commandsOf(f, "Debugger.resume", sid)) != 1 {
		t.Fatalf("at the lock: %v", methods(f.commands()))
	}
	f.event("Debugger.paused", map[string]any{"reason": "other", "callFrames": []any{}}, sid)
	// The sync's answer comes after the pause, so the pause was handled. Its
	// resume may still be queued behind the sync's own command, so the fake
	// may not have it yet: wait for it.
	b.sync(t)
	until(t, "the second resume", func() bool { return len(commandsOf(f, "Debugger.resume", sid)) >= 2 })
	if gotEvent(agent, "Debugger.paused") || len(commandsOf(f, "Debugger.resume", sid)) != 2 {
		t.Fatal("a pause under the lock reached the agent or was not resumed")
	}
	b.setLock(false)
	b.sync(t)
	skip = commandsOf(f, "Debugger.setSkipAllPauses", sid)
	if len(skip) != 2 || string(skip[1].Params) != `{"skip":false}` {
		t.Fatalf("at the release: %v", skip)
	}
	if s := b.stepsOf(lockSkippedPauses); len(s) != 1 || s[0].Detail != "2" {
		t.Fatalf("steps %+v", s)
	}
	// The agent's own skip stays at the next release.
	agent.send(map[string]any{"id": 2, "method": "Debugger.setSkipAllPauses", "sessionId": sid, "params": map[string]any{"skip": true}})
	agent.answer()
	b.setLock(true)
	b.setLock(false)
	b.sync(t)
	for _, c := range commandsOf(f, "Debugger.setSkipAllPauses", sid) {
		if string(c.Params) == `{"skip":false}` && c.ID > skip[1].ID {
			t.Fatal("the agent's own skip was undone")
		}
	}
}
