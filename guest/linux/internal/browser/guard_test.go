package browser

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"golang.org/x/net/websocket"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// refused sends one command and checks it got errDenied (or want) and never
// reached Chromium.
func refused(t *testing.T, b *Browser, f *fakeChrome, tc *testClient, id int, method string, params any, sid string) {
	t.Helper()
	m := map[string]any{"id": id, "method": method, "params": params}
	if sid != "" {
		m["sessionId"] = sid
	}
	if !tc.send(m) {
		t.Fatalf("%s closed the connection", method)
	}
	a := tc.answer()
	var e CDPError
	_ = json.Unmarshal(a["error"], &e)
	if e.Message != errDenied.Message {
		t.Fatalf("%s %s: answer %s", method, mustJSON(params), a["error"])
	}
	b.sync(t)
	for _, c := range f.commands() {
		if c.Method == method && c.SessionID == sid && bytes.Equal(c.Params, mustJSON(params)) {
			t.Fatalf("%s reached chromium", method)
		}
	}
}

// No non-flat session, no message into one, nothing that undoes
// the permission or download rules or opens another way to Chromium.
func TestAgentFlatSessionsOnlyAndDeniedMethods(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://a.example/")}, "")
	b.sync(t)
	tc := b.testClient(t)
	b.setLock(true)
	id := 1
	for _, c := range []struct {
		method string
		params map[string]any
	}{
		{"Target.attachToTarget", map[string]any{"targetId": "P1"}},
		{"Target.attachToTarget", map[string]any{"targetId": "P1", "flatten": false}},
		{"Target.attachToTarget", map[string]any{"targetId": "P1", "flatten": "true"}},
		{"Target.setAutoAttach", map[string]any{"autoAttach": true, "waitForDebuggerOnStart": false}},
		{"Target.autoAttachRelated", map[string]any{"targetId": "P1", "waitForDebuggerOnStart": false}},
		{"Target.sendMessageToTarget", map[string]any{"sessionId": "S1",
			"message": `{"id":1,"method":"Input.dispatchMouseEvent","params":{"type":"mousePressed"}}`}},
		{"Target.exposeDevToolsProtocol", map[string]any{"targetId": "P1"}},
		{"Target.attachToBrowserTarget", map[string]any{}},
		{"Target.createBrowserContext", map[string]any{}},
		{"Tethering.bind", map[string]any{"port": 9333}},
		{"Tethering.anything", map[string]any{}},
		{"Browser.setDownloadBehavior", map[string]any{"behavior": "allow", "downloadPath": "/tmp"}},
		{"Page.setDownloadBehavior", map[string]any{"behavior": "allow", "downloadPath": "/tmp"}},
		{"Browser.setPermission", map[string]any{"permission": map[string]any{"name": "geolocation"}, "setting": "granted"}},
		{"Browser.grantPermissions", map[string]any{"permissions": []string{"geolocation"}}},
		{"Browser.resetPermissions", map[string]any{}},
		{"Fetch.enable", map[string]any{"patterns": []any{map[string]any{"urlPattern": "*"}}}},
		{"Target.setAutoAttach", map[string]any{"autoAttach": true, "waitForDebuggerOnStart": true, "flatten": false}},
	} {
		refused(t, b, f, tc, id, c.method, c.params, "")
		id++
	}
	// A flat attach passes.
	b.setLock(false)
	tc.send(map[string]any{"id": 100, "method": "Target.attachToTarget", "params": map[string]any{"targetId": "P1", "flatten": true}})
	if a := tc.answer(); len(a["error"]) != 0 {
		t.Fatalf("flat attach: %s", a["error"])
	}
}

// The proxy makes no execution context, so an agent's
// Debugger.* or HeapProfiler.* call has nothing of the proxy's to reach: it
// goes to Chromium on the agent's own session, and the probe sent no
// Runtime call that could leave an object behind.
func TestAgentDebuggerHasNothingOfTheProxy(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://a.example/")}, "")
	b.sync(t)
	h := connectHost(t, b)
	h.send(proto.BrowserWatch{Target: "P1", MaxWidth: 640, MaxHeight: 400})
	h.next("browserFocus")
	tc := b.testClient(t)
	tc.send(map[string]any{"id": 1, "method": "Target.attachToTarget", "params": map[string]any{"targetId": "P1", "flatten": true}})
	var res struct {
		SessionID string `json:"sessionId"`
	}
	_ = json.Unmarshal(tc.answer()["result"], &res)
	for i, m := range []string{"Debugger.enable", "HeapProfiler.enable", "Runtime.enable"} {
		tc.send(map[string]any{"id": 2 + i, "method": m, "params": map[string]any{}, "sessionId": res.SessionID})
		if a := tc.answer(); len(a["error"]) != 0 {
			t.Fatalf("%s: %s", m, a["error"])
		}
	}
	b.mu.Lock()
	own := map[string]bool{}
	for sid, s := range b.sessions {
		if s.own {
			own[sid] = true
		}
	}
	b.mu.Unlock()
	for _, c := range f.commands() {
		if own[c.SessionID] && ((strings.HasPrefix(c.Method, "Runtime.") && c.Method != "Runtime.enable") || strings.HasPrefix(c.Method, "Debugger.") ||
			strings.HasPrefix(c.Method, "HeapProfiler.") || c.Method == "Page.createIsolatedWorld") {
			t.Fatalf("the proxy sent %s", c.Method)
		}
	}
}

// A key twice or in two cases closes the agent's connection, so
// userGesture, type and url are what Chromium reads.
func TestAgentDuplicateOrCaseKeysRefused(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	for _, raw := range []string{
		`{"id":1,"method":"Runtime.evaluate","params":{"expression":"1","userGesture":true,"UserGesture":false}}`,
		`{"id":1,"method":"Input.dispatchMouseEvent","params":{"type":"mousePressed","Type":"mouseMoved","x":1,"y":1}}`,
		`{"id":1,"method":"Page.navigate","params":{"url":"https://evil.example/","URL":"https://ok.example/"}}`,
		`{"id":1,"method":"Page.navigate","params":{"url":"https://evil.example/","url":"https://ok.example/"}}`,
		`{"id":1,"method":"Page.navigate","Method":"Page.reload","params":{}}`,
		`{"id":1,"method":"Page.navigate","params":{"a":{"x":1,"X":2}}}`,
	} {
		c := newClient(nil)
		if b.fromAgent(c, []byte(raw)) {
			t.Fatalf("accepted %s", raw)
		}
	}
	b.sync(t)
	for _, c := range f.commands() {
		if c.Method == "Runtime.evaluate" || c.Method == "Page.navigate" || c.Method == "Input.dispatchMouseEvent" {
			t.Fatalf("%s reached chromium", c.Method)
		}
	}
	if strictJSON([]byte(`{"a":[{"b":1},{"b":2}],"c":{"d":{"e":[1,2]}}}`)) != nil {
		t.Fatal("a plain message refused")
	}
}

// A client that does not read is closed past its byte budget;
// the lock holds at most HeldPerClient commands of one client; at most
// AgentConnections sockets.
func TestAgentLimits(t *testing.T) {
	c := newClient(nil)
	big := bytes.Repeat([]byte("x"), 1<<20)
	for i := 0; i < AgentQueueBytes>>20+1; i++ {
		c.send(big)
	}
	if !c.isClosed() {
		t.Fatal("a client over its byte budget stayed open")
	}

	b, f, _ := newTestBrowser(t)
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://a.example/")}, "")
	b.sync(t)
	tc := b.testClient(t)
	b.setLock(true)
	for i := 0; i < HeldPerClient; i++ {
		tc.send(map[string]any{"id": i, "method": "Target.activateTarget", "params": map[string]any{"targetId": "P1"}})
	}
	tc.send(map[string]any{"id": HeldPerClient, "method": "Target.activateTarget", "params": map[string]any{"targetId": "P1"}})
	a := tc.answer()
	if string(a["id"]) != "1000" || !contains(a["error"], "Too many commands") {
		t.Fatalf("answer %v", a)
	}

	// Past 8 MiB of held params the connection ends.
	tc2 := b.testClient(t)
	chunk := strings.Repeat("x", 3<<20)
	for i := 0; i < 3; i++ {
		tc2.send(map[string]any{"id": i, "method": "Input.insertText", "params": map[string]any{"text": chunk}})
	}
	if a := tc2.answer(); string(a["id"]) != "2" || !contains(a["error"], "Too many commands") || !tc2.c.isClosed() {
		t.Fatalf("answer %v closed %v", a, tc2.c.isClosed())
	}

	b.mu.Lock()
	for i := 0; i < AgentConnections; i++ {
		b.clients[newClient(nil)] = true
	}
	b.mu.Unlock()
	srv := httptest.NewServer(b.Handler(func() bool { return true }))
	t.Cleanup(srv.Close)
	ws, err := websocket.Dial("ws://"+strings.TrimPrefix(srv.URL, "http://")+BrowserPath, "", "http://127.0.0.1/")
	if err != nil {
		return // refused at the handshake: also fine
	}
	defer func() { _ = ws.Close() }()
	_ = ws.SetDeadline(time.Now().Add(wait))
	var raw []byte
	if err := websocket.Message.Receive(ws, &raw); err == nil {
		t.Fatal("the 17th connection was served")
	}
}

// An agent before the restore waits; when no restore comes,
// Chromium starts but the save is refused, so the stored profile stays.
func TestAgentBeforeRestoreDoesNotReplaceStoredProfile(t *testing.T) {
	b, f, k, _ := profileBrowser(t)
	clock := b.clock.(*fakeClock)
	srv := httptest.NewServer(b.Handler(func() bool { return true }))
	t.Cleanup(srv.Close)
	got := make(chan int, 1)
	go func() {
		resp, err := http.Get(srv.URL + "/json/version")
		if err != nil {
			got <- 0
			return
		}
		_ = resp.Body.Close()
		got <- resp.StatusCode
	}()
	select {
	case <-got:
		t.Fatal("the agent's request did not wait for the restore")
	case <-time.After(100 * time.Millisecond):
	}
	f.mu.Lock()
	launches := f.launches
	f.mu.Unlock()
	if launches != 0 {
		t.Fatal("chromium started before the restore")
	}
	for {
		clock.Advance(ProfileWait)
		select {
		case code := <-got:
			if code != http.StatusOK {
				t.Fatalf("status %d", code)
			}
		case <-time.After(10 * time.Millisecond):
			continue
		}
		break
	}
	if _, err := b.saveProfile(context.Background()); err == nil {
		t.Fatal("a profile made without the restore was saved")
	}
	if calls, drops := k.counts(); calls != 0 || drops != 1 {
		t.Fatalf("calls %d drops %d", calls, drops)
	}
}

// What an agent leaves at browser level is set again when it
// goes.
func TestAgentLeavingResetsPolicy(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	count := func() int {
		n := 0
		for _, c := range f.commands() {
			if c.Method == "Browser.setDownloadBehavior" && contains(c.Params, DownloadDir) {
				n++
			}
		}
		return n
	}
	before := count()
	tc := b.testClient(t)
	b.dropClient(tc.c)
	b.sync(t)
	if count() != before+1 {
		t.Fatal("the download path was not set again")
	}
}

// Page.close and char keys are steps, without text; steps over
// the no-host buffer leave a gap step.
func TestTraceCoversCloseCharAndGaps(t *testing.T) {
	b, _, _ := newTestBrowser(t)
	tc := b.testClient(t)
	tc.send(map[string]any{"id": 1, "method": "Page.close", "params": map[string]any{}})
	tc.send(map[string]any{"id": 2, "method": "Input.dispatchKeyEvent", "params": map[string]any{"type": "char", "text": "s3cret", "key": "s"}})
	for i := 0; i < HeldEvents; i++ {
		tc.send(map[string]any{"id": 3 + i, "method": "Page.stopLoading", "params": map[string]any{}})
	}
	b.mu.Lock()
	lost := b.eventsLost
	first := append([]proto.BrowserEvent(nil), b.events...)
	b.mu.Unlock()
	if lost != 2 {
		t.Fatalf("lost %d", lost)
	}
	_ = first
	b2, _, _ := newTestBrowser(t)
	tc2 := b2.testClient(t)
	tc2.send(map[string]any{"id": 1, "method": "Page.close", "params": map[string]any{}})
	tc2.send(map[string]any{"id": 2, "method": "Input.dispatchKeyEvent", "params": map[string]any{"type": "char", "text": "s3cret", "key": "s"}})
	h := connectHost(t, b2)
	ev := h.next("browserEvent").(proto.BrowserEvent)
	if ev.Method != "Page.close" {
		t.Fatalf("first %+v", ev)
	}
	ev = h.next("browserEvent").(proto.BrowserEvent)
	if ev.Method != "Input.dispatchKeyEvent" || ev.Detail != "" || strings.Contains(ev.URL, "s3cret") {
		t.Fatalf("char %+v", ev)
	}
	h2 := connectHost(t, b)
	for {
		ev := h2.next("browserEvent").(proto.BrowserEvent)
		if ev.Method == "Aviary.stepsDropped" {
			if ev.Detail != "2" {
				t.Fatalf("gap %+v", ev)
			}
			break
		}
	}
}

// No save through a link in place of the profile folder, and a
// FIFO in the profile does not hold the save.
func TestProfileSaveRefusesLinkAndSkipsFifo(t *testing.T) {
	b, _, k, dir := profileBrowser(t)
	b.profileDone()
	target := realTemp(t)
	if err := os.Symlink(target, dir); err != nil {
		t.Fatal(err)
	}
	if _, err := b.saveProfile(context.Background()); err == nil {
		t.Fatal("saved through a link")
	}
	if calls, _ := k.counts(); calls != 0 {
		t.Fatal("a transfer ran")
	}
	src := realTemp(t)
	if err := syscall.Mkfifo(filepath.Join(src, "fifo"), 0o600); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- PackProfile(src, &bytes.Buffer{}) }()
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(wait):
		t.Fatal("a FIFO held the save")
	}
}

// Puppeteer's connect (chrome-devtools-mcp) sends this exact
// browser-level auto-attach. It passes, but Chromium gets it without the
// wait, so no new target of the shared browser session is paused.
func TestPuppeteerConnectAutoAttachHasNoWait(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	tc := b.testClient(t)
	tc.send(map[string]any{"id": 1, "method": "Target.getBrowserContexts", "params": map[string]any{}})
	if a := tc.answer(); len(a["error"]) != 0 {
		t.Fatalf("getBrowserContexts: %s", a["error"])
	}
	tc.send(map[string]any{"id": 2, "method": "Target.setDiscoverTargets", "params": map[string]any{
		"discover": true, "filter": []any{map[string]any{}}}})
	if a := tc.answer(); len(a["error"]) != 0 {
		t.Fatalf("setDiscoverTargets: %s", a["error"])
	}
	tc.send(map[string]any{"id": 3, "method": "Target.setAutoAttach", "params": map[string]any{
		"waitForDebuggerOnStart": true, "flatten": true, "autoAttach": true,
		"filter": []any{map[string]any{"type": "page", "exclude": true}, map[string]any{}}}})
	if a := tc.answer(); len(a["error"]) != 0 {
		t.Fatalf("setAutoAttach: %s", a["error"])
	}
	c := f.waitFor(func(c command) bool { return c.Method == "Target.setAutoAttach" && c.SessionID == "" })
	var p map[string]json.RawMessage
	if err := json.Unmarshal(c.Params, &p); err != nil {
		t.Fatal(err)
	}
	if string(p["waitForDebuggerOnStart"]) != "false" || string(p["flatten"]) != "true" ||
		string(p["autoAttach"]) != "true" || !bytes.Contains(p["filter"], []byte(`"exclude":true`)) {
		t.Fatalf("chromium got %s", c.Params)
	}

}

// The shared browser-level auto-attach goes off when the last agent
// that set it leaves, and an auto-attached session nobody owns is detached.
func TestAutoAttachResetWhenAgentLeaves(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	tc := b.testClient(t)
	tc.send(map[string]any{"id": 1, "method": "Target.setAutoAttach", "params": map[string]any{
		"waitForDebuggerOnStart": true, "flatten": true, "autoAttach": true}})
	if a := tc.answer(); len(a["error"]) != 0 {
		t.Fatalf("setAutoAttach: %s", a["error"])
	}
	b.dropClient(tc.c)
	off := f.waitFor(func(c command) bool {
		return c.Method == "Target.setAutoAttach" && c.SessionID == "" && bytes.Contains(c.Params, []byte(`"autoAttach":false`))
	})
	if !bytes.Contains(off.Params, []byte(`"waitForDebuggerOnStart":false`)) {
		t.Fatalf("reset %s", off.Params)
	}
	f.event("Target.attachedToTarget", map[string]any{"sessionId": "ORPHAN",
		"targetInfo": pageInfo("T9", ""), "waitingForDebugger": false}, "")
	f.waitFor(func(c command) bool {
		return c.Method == "Target.detachFromTarget" && bytes.Contains(c.Params, []byte(`"ORPHAN"`))
	})
	b.mu.Lock()
	kept := b.sessions["ORPHAN"] != nil
	b.mu.Unlock()
	if kept {
		t.Fatal("an owner-less auto-attached session is kept")
	}
}
