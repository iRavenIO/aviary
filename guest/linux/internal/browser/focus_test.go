package browser

import (
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// heldInput is closed by a test to let a held input's answer go.
var heldInput chan struct{}

// focusBrowser answers the focus probe with what mode says.
func focusBrowser(t *testing.T, mode *atomic.Value) (*Browser, *fakeChrome) {
	f := newFakeChrome(t)
	f.setAnswer(func(c command) (any, bool) {
		switch c.Method {
		case "Input.dispatchMouseEvent":
			// F4: "hold" keeps Chromium's answer back until held is closed.
			if mode.Load().(string) == "hold" {
				<-heldInput
				mode.Store("secret")
			}
		case "DOM.getDocument":
			return map[string]any{"root": map[string]any{"nodeId": 1}}, true
		case "DOM.querySelector":
			if mode.Load().(string) == "nofocus" {
				return map[string]any{"nodeId": 0}, true
			}
			return map[string]any{"nodeId": 5}, true
		case "DOM.describeNode":
			switch mode.Load().(string) {
			case "secret":
				return map[string]any{"node": map[string]any{"nodeId": 0, "backendNodeId": 50, "localName": "input",
					"attributes": []string{"type", "password", "autocomplete", "current-password"}}}, true
			case "throw":
				return map[string]any{}, true
			case "lie":
				return map[string]any{"node": map[string]any{"backendNodeId": 50, "localName": "input",
					"attributes": []string{"type"}}}, true
			case "user":
				return map[string]any{"node": map[string]any{"backendNodeId": 40, "localName": "input",
					"attributes": []string{"name", "username"}}}, true
			case "userpw":
				return map[string]any{"node": map[string]any{"backendNodeId": 40, "localName": "input",
					"attributes": []string{"name", "username", "type", "password"}}}, true
			}
		}
		return nil, false
	})
	b := New(Config{Launch: f.launch, Clock: &fakeClock{}})
	t.Cleanup(b.Stop)
	if err := b.Start(t.Context()); err != nil {
		t.Fatal(err)
	}
	b.sync(t)
	return b, f
}

func TestFocusSecretThenThrowIsNone(t *testing.T) {
	var mode atomic.Value
	mode.Store("secret")
	b, f := focusBrowser(t, &mode)
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://login.example:8443/a")}, "")
	b.sync(t)
	h := connectHost(t, b)
	h.send(proto.BrowserWatch{Target: "P1", MaxWidth: 640, MaxHeight: 400})
	got := h.next("browserFocus").(proto.BrowserFocus)
	want := proto.BrowserFocus{Target: "P1", Kind: "secret", Autocomplete: "current-password", Host: "login.example",
		Field: "f1", Reason: "type"}
	if got != want {
		t.Fatalf("focus %+v", got)
	}
	// The probe reads the DOM only: no script, no world.
	for _, c := range f.commands() {
		if (strings.HasPrefix(c.Method, "Runtime.") && c.Method != "Runtime.enable") || c.Method == "Page.createIsolatedWorld" { // Runtime.enable is the console forwarding
			t.Fatalf("the probe sent %s", c.Method)
		}
	}
	if q := f.waitMethod("DOM.querySelector"); !contains(q.Params, `":focus"`) {
		t.Fatalf("query %s", q.Params)
	}
	// Negative: a probe that throws leaves kind none.
	mode.Store("throw")
	h.send(proto.BrowserInput{Target: "P1", Kind: "key", Event: "keyDown", Key: "Tab", Code: "Tab"})
	got = h.next("browserFocus").(proto.BrowserFocus)
	if got.Kind != "none" || got.Autocomplete != "" || got.Field != "" {
		t.Fatalf("after a throw: %+v", got)
	}
	// Negative: a kind the page made up is none.
	mode.Store("lie")
	tc := b.testClient(t)
	tc.send(map[string]any{"id": 1, "method": "Input.dispatchMouseEvent",
		"params": map[string]any{"type": "mousePressed", "x": 1, "y": 1}})
	tc.answer()
	mode.Store("secret")
	tc.send(map[string]any{"id": 2, "method": "Input.dispatchMouseEvent",
		"params": map[string]any{"type": "mouseReleased", "x": 1, "y": 1}})
	tc.answer()
	got = h.next("browserFocus").(proto.BrowserFocus)
	if got.Kind != "secret" {
		t.Fatalf("after agent input: %+v", got)
	}
}

// After a click, after Tab and after an action the guest reports the
// focus with the input's number even when the focus did not change, and
// only after Chromium answered the input. A report without the echo never
// went out before (the focus stayed secret).
func TestFocusEchoesInputNumber(t *testing.T) {
	var mode atomic.Value
	mode.Store("secret")
	heldInput = make(chan struct{})
	b, f := focusBrowser(t, &mode)
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://login.example/a")}, "")
	b.sync(t)
	h := connectHost(t, b)
	h.send(proto.BrowserWatch{Target: "P1", MaxWidth: 640, MaxHeight: 400})
	first := h.next("browserFocus").(proto.BrowserFocus)
	if first.Kind != "secret" || first.Echo != 0 {
		t.Fatalf("first %+v", first)
	}
	want := first
	// Negative: while Chromium has not answered the click, no report
	// echoes it.
	mode.Store("hold")
	h.send(proto.BrowserInput{Target: "P1", Kind: "mouse", Event: "mousePressed", X: 3, Y: 4,
		Button: "left", ClickCount: 1, N: 7})
	f.waitMethod("Input.dispatchMouseEvent")
	// The fake answers in order, so b.sync would wait on the held answer.
	time.Sleep(50 * time.Millisecond)
	b.mu.Lock()
	echo := b.echoLocked()
	b.mu.Unlock()
	if echo >= 7 {
		t.Fatalf("echo %d before the answer", echo)
	}
	close(heldInput)
	want.Echo = 7
	if got := h.next("browserFocus").(proto.BrowserFocus); got != want {
		t.Fatalf("after the click %+v", got)
	}
	h.send(proto.BrowserInput{Target: "P1", Kind: "key", Event: "rawKeyDown", Key: "Tab", Code: "Tab",
		KeyCode: 9, N: 8})
	want.Echo = 8
	if got := h.next("browserFocus").(proto.BrowserFocus); got != want {
		t.Fatalf("after Tab %+v", got)
	}
	h.send(proto.BrowserAction{Kind: "reload", Target: "P1", N: 9})
	want.Echo = 9
	if got := h.next("browserFocus").(proto.BrowserFocus); got != want {
		t.Fatalf("after reload %+v", got)
	}
}

// A dialog on a page nobody watches reaches the host, and a dialog that is
// not answered does not hold the other tabs.
func TestDialogOnUnwatchedPage(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://a.example/")}, "")
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P2", "https://b.example/")}, "")
	b.sync(t)
	h := connectHost(t, b)
	var sid string
	deadline := time.Now().Add(wait)
	for sid == "" {
		b.mu.Lock()
		s := b.own["P2"]
		b.mu.Unlock()
		if s != "" && hasOn(f, "Page.enable", s) {
			sid = s
		}
		if time.Now().After(deadline) {
			t.Fatal("the proxy did not watch P2's dialogs")
		}
		time.Sleep(5 * time.Millisecond)
	}
	f.event("Page.javascriptDialogOpening", map[string]any{"message": "Leave?", "type": "beforeunload"}, sid)
	d := h.next("browserDialog").(proto.BrowserDialog)
	if d.Target != "P2" || d.DialogType != "beforeunload" {
		t.Fatalf("dialog %+v", d)
	}
	h.send(proto.BrowserAction{Kind: "reload", Target: "P1"})
	r := f.waitMethod("Page.reload")
	b.mu.Lock()
	p1 := b.own["P1"]
	b.mu.Unlock()
	if r.SessionID != p1 || p1 == sid {
		t.Fatalf("reload on %q, P1 is %q", r.SessionID, p1)
	}
}

func hasOn(f *fakeChrome, method, sid string) bool {
	for _, c := range f.commands() {
		if c.Method == method && c.SessionID == sid {
			return true
		}
	}
	return false
}

func TestFocusKind(t *testing.T) {
	for _, c := range []struct {
		n          domNode
		kind, auto string
	}{
		{domNode{LocalName: "input"}, "text", ""},
		{domNode{LocalName: "INPUT", Attributes: []string{"TYPE", "Password"}}, "secret", ""},
		{domNode{LocalName: "input", Attributes: []string{"autocomplete", "section-a one-time-code"}}, "secret", "section-a one-time-code"},
		{domNode{LocalName: "input", Attributes: []string{"autocomplete", "cc-number"}}, "secret", "cc-number"},
		{domNode{LocalName: "input", Attributes: []string{"autocomplete", "billing CC-CSC"}}, "secret", "billing cc-csc"},
		{domNode{LocalName: "input", Attributes: []string{"type", "text", "autocomplete", "cc-exp-month"}}, "secret", "cc-exp-month"},
		{domNode{LocalName: "input", Attributes: []string{"autocomplete", "cc-name"}}, "text", "cc-name"},
		{domNode{LocalName: "input", Attributes: []string{"type", "checkbox"}}, "none", ""},
		{domNode{LocalName: "input", Attributes: []string{"readonly", ""}}, "none", ""},
		{domNode{LocalName: "textarea"}, "text", ""},
		{domNode{LocalName: "div", Attributes: []string{"contenteditable", ""}}, "text", ""},
		{domNode{LocalName: "div", Attributes: []string{"contenteditable", "false"}}, "none", ""},
		{domNode{LocalName: "button"}, "none", ""},
		{domNode{LocalName: "input", Attributes: []string{"type"}}, "none", ""},
		// A card field of type tel with no
		// autocomplete, and names and labels that say password, PIN or
		// security code.
		{domNode{LocalName: "input", Attributes: []string{"type", "tel", "name", "cardNumber"}}, "secret", ""},
		{domNode{LocalName: "input", Attributes: []string{"type", "number", "id", "card-cvc"}}, "secret", ""},
		{domNode{LocalName: "input", Attributes: []string{"aria-label", "Your PWD"}}, "secret", ""},
		{domNode{LocalName: "input", Attributes: []string{"name", "cardPin"}}, "secret", ""},
		{domNode{LocalName: "input", Attributes: []string{"placeholder", "CVV"}}, "secret", ""},
		// Not the word "pin": shipping stays text.
		{domNode{LocalName: "input", Attributes: []string{"name", "shipping"}}, "text", ""},
	} {
		if k, a, _ := focusKind(c.n, ""); k != c.kind || a != c.auto {
			t.Fatalf("%+v: %s %q", c.n, k, a)
		}
	}
}

// The focus follows a same-process frame down to the field in it.
func TestFocusFollowsFrame(t *testing.T) {
	f := newFakeChrome(t)
	f.setAnswer(func(c command) (any, bool) {
		switch c.Method {
		case "DOM.getDocument":
			return map[string]any{"root": map[string]any{"nodeId": 1}}, true
		case "DOM.querySelector":
			if contains(c.Params, `"nodeId":1,`) || contains(c.Params, `"nodeId":1}`) {
				return map[string]any{"nodeId": 2}, true
			}
			return map[string]any{"nodeId": 9}, true
		case "DOM.describeNode":
			if contains(c.Params, `"nodeId":2,`) {
				return map[string]any{"node": map[string]any{"localName": "iframe", "contentDocument": map[string]any{"backendNodeId": 77}}}, true
			}
			return map[string]any{"node": map[string]any{"localName": "input", "attributes": []string{"type", "password"}}}, true
		case "DOM.pushNodesByBackendIdsToFrontend":
			return map[string]any{"nodeIds": []int{8}}, true
		}
		return nil, false
	})
	b := New(Config{Launch: f.launch, Clock: &fakeClock{}})
	t.Cleanup(b.Stop)
	if err := b.Start(t.Context()); err != nil {
		t.Fatal(err)
	}
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://a.example/")}, "")
	b.sync(t)
	sid, err := b.ownSession(t.Context(), "P1")
	if err != nil {
		t.Fatal(err)
	}
	if got := b.probeFocus("P1", sid); got.Kind != "secret" {
		t.Fatalf("focus %+v", got)
	}
}

func TestFocusKindLabel(t *testing.T) {
	n := domNode{LocalName: "input", Attributes: []string{"type", "text", "id", "x1"}}
	if k, _, why := focusKind(n, "Enter your Password "); k != "secret" || why != "name" {
		t.Fatalf("label: %s %s", k, why)
	}
	if k, _, _ := focusKind(n, "City"); k != "text" {
		t.Fatalf("plain label: %s", k)
	}
}

// watchedFocus starts a focus browser watching P1 and returns the first
// report.
func watchedFocus(t *testing.T, mode *atomic.Value) (*Browser, *fakeChrome, *hostSide, proto.BrowserFocus) {
	b, f := focusBrowser(t, mode)
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://login.example/a")}, "")
	b.sync(t)
	h := connectHost(t, b)
	h.send(proto.BrowserWatch{Target: "P1", MaxWidth: 640, MaxHeight: 400})
	return b, f, h, h.next("browserFocus").(proto.BrowserFocus)
}

func sentKey(f *fakeChrome, text string) bool {
	for _, c := range f.commands() {
		if (c.Method == "Input.dispatchKeyEvent" || c.Method == "Input.insertText") && contains(c.Params, `"text":"`+text+`"`) {
			return true
		}
	}
	return false
}

// The person typed a user name and pressed
// Return; the page's script then focuses the password field. A key the app
// sends for the user name field is dropped, with every later key of the
// burst, and a report says so. Without the gate the key went out real.
func TestKeyDroppedAfterScriptFocusMove(t *testing.T) {
	var mode atomic.Value
	mode.Store("user")
	b, f, h, first := watchedFocus(t, &mode)
	if first.Kind != "text" || first.Field != "f1" {
		t.Fatalf("first %+v", first)
	}
	mode.Store("secret") // password.focus() after an XHR: no probe
	h.send(proto.BrowserInput{Target: "P1", Kind: "key", Event: "keyDown", Key: "p", Code: "KeyP", Text: "p",
		KeyCode: 80, Field: "f1", N: 3})
	got := h.next("browserFocus").(proto.BrowserFocus)
	if got.Kind != "secret" || got.Field != "f2" || !got.Dropped || got.Echo != 3 {
		t.Fatalf("report %+v", got)
	}
	h.send(proto.BrowserInput{Target: "P1", Kind: "key", Event: "keyUp", Key: "p", Code: "KeyP", KeyCode: 80, Field: "f1", N: 4})
	h.send(proto.BrowserInput{Target: "P1", Kind: "key", Event: "keyDown", Key: "q", Code: "KeyQ", Text: "q",
		KeyCode: 81, Field: "f1", N: 5})
	// A fake for the field the report names goes.
	h.send(proto.BrowserInput{Target: "P1", Kind: "text", Text: "#", Field: "f2", Secret: true, N: 6})
	f.waitMethod("Input.insertText")
	b.sync(t)
	if sentKey(f, "p") || sentKey(f, "q") {
		t.Fatal("a real key went into the password field")
	}
	for _, c := range f.commands() {
		if c.Method == "Input.dispatchKeyEvent" && contains(c.Params, "KeyP") {
			t.Fatalf("the key-up named the real key: %s", c.Params)
		}
	}
}

// The person types fakes in a password
// field; the agent moves the focus to another field. The fakes sent for
// the password field are dropped; a non-secret key never goes into a
// field that became secret (type text to password, then sticky).
func TestKeyDroppedWhenFieldChangesMidTyping(t *testing.T) {
	var mode atomic.Value
	mode.Store("secret")
	b, f, h, first := watchedFocus(t, &mode)
	if first.Field != "f1" {
		t.Fatalf("first %+v", first)
	}
	mode.Store("user") // the agent focused another input
	h.send(proto.BrowserInput{Target: "P1", Kind: "text", Text: "%", Field: "f1", Secret: true, N: 2})
	got := h.next("browserFocus").(proto.BrowserFocus)
	if got.Field != "f2" || got.Kind != "text" || !got.Dropped {
		t.Fatalf("report %+v", got)
	}
	b.sync(t)
	if sentKey(f, "%") {
		t.Fatal("a key went to a field the app did not send it for")
	}
	// The user name field turns into a password field: a plain key for it
	// is dropped, and it stays secret when it turns back.
	h.send(proto.BrowserInput{Target: "P1", Kind: "mouse", Event: "mousePressed", X: 1, Y: 1, Button: "left", ClickCount: 1, N: 3})
	h.next("browserFocus")
	mode.Store("userpw")
	h.send(proto.BrowserInput{Target: "P1", Kind: "key", Event: "keyDown", Key: "z", Code: "KeyZ", Text: "z", KeyCode: 90, Field: "f2", N: 4})
	got = h.next("browserFocus").(proto.BrowserFocus)
	if got.Field != "f2" || got.Kind != "secret" || !got.Dropped {
		t.Fatalf("report %+v", got)
	}
	b.sync(t)
	if sentKey(f, "z") {
		t.Fatal("a plain key went into a field that is now secret")
	}
	mode.Store("user")
	h.send(proto.BrowserInput{Target: "P1", Kind: "key", Event: "rawKeyDown", Key: "Tab", Code: "Tab", KeyCode: 9, N: 5})
	got = h.next("browserFocus").(proto.BrowserFocus)
	if got.Kind != "secret" || got.Reason != "sticky" || got.Dropped {
		t.Fatalf("after type back to text %+v", got)
	}
}

// A card field in a cross-site frame is read
// through the proxy's own session on that frame, bound to the frame's
// site; with no session on it the frame is secret with no site. A field
// in a closed shadow root is read too.
func TestFocusInCrossSiteFrameAndClosedShadow(t *testing.T) {
	var shadow atomic.Bool
	f := newFakeChrome(t)
	f.setAnswer(func(c command) (any, bool) {
		child := c.SessionID == "CS1"
		switch c.Method {
		case "DOM.getDocument":
			if child {
				return map[string]any{"root": map[string]any{"nodeId": 1, "documentURL": "https://js.pay.example/card"}}, true
			}
			return map[string]any{"root": map[string]any{"nodeId": 1, "documentURL": "https://shop.example/checkout"}}, true
		case "DOM.querySelector":
			switch {
			case child:
				return map[string]any{"nodeId": 3}, true
			case contains(c.Params, `"nodeId":7`):
				return map[string]any{"nodeId": 8}, true
			case contains(c.Params, `"nodeId":1,`):
				return map[string]any{"nodeId": 2}, true
			}
			return map[string]any{"nodeId": 0}, true
		case "DOM.describeNode":
			switch {
			case child:
				return map[string]any{"node": map[string]any{"backendNodeId": 31, "localName": "input",
					"attributes": []string{"type", "tel", "name", "cardnumber"}}}, true
			case contains(c.Params, `"nodeId":8`):
				return map[string]any{"node": map[string]any{"backendNodeId": 81, "localName": "input",
					"attributes": []string{"type", "password"}}}, true
			case shadow.Load():
				return map[string]any{"node": map[string]any{"backendNodeId": 21, "localName": "pay-box",
					"shadowRoots": []map[string]any{{"backendNodeId": 60, "shadowRootType": "closed"}}}}, true
			}
			return map[string]any{"node": map[string]any{"backendNodeId": 20, "localName": "iframe", "frameId": "FR1"}}, true
		case "DOM.pushNodesByBackendIdsToFrontend":
			return map[string]any{"nodeIds": []int{7}}, true
		}
		return nil, false
	})
	b := New(Config{Launch: f.launch, Clock: &fakeClock{}})
	t.Cleanup(b.Stop)
	if err := b.Start(t.Context()); err != nil {
		t.Fatal(err)
	}
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://shop.example/checkout")}, "")
	b.sync(t)
	sid, err := b.ownSession(t.Context(), "P1")
	if err != nil {
		t.Fatal(err)
	}
	if got := b.probeFocus("P1", sid); got.Kind != "secret" || got.Reason != "frame" || got.Host != "" {
		t.Fatalf("no frame session: %+v", got)
	}
	f.event("Target.attachedToTarget", map[string]any{"sessionId": "CS1",
		"targetInfo": map[string]any{"targetId": "FR1", "type": "iframe", "url": "https://js.pay.example/card"}}, sid)
	b.sync(t)
	if got := b.probeFocus("P1", sid); got.Kind != "secret" || got.Reason != "name" || got.Host != "js.pay.example" {
		t.Fatalf("in the frame: %+v", got)
	}
	shadow.Store(true)
	if got := b.probeFocus("P1", sid); got.Kind != "secret" || got.Reason != "type" || got.Host != "shop.example" {
		t.Fatalf("closed shadow root: %+v", got)
	}
}
