package browser

import (
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// watchedConsole starts a watch of P1 and returns the host and the session.
func watchedConsole(t *testing.T) (*Browser, *fakeChrome, *fakeClock, *hostSide, string) {
	b, f, clock := newTestBrowser(t)
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://a.example/")}, "")
	b.sync(t)
	h := connectHost(t, b)
	h.send(proto.BrowserWatch{Target: "P1", MaxWidth: 640, MaxHeight: 400})
	start := f.waitMethod("Page.startScreencast")
	if !f.has("Runtime.enable") {
		t.Fatal("Runtime was not enabled on the watched session")
	}
	return b, f, clock, h, start.SessionID
}

func TestConsoleForwarded(t *testing.T) {
	_, f, _, h, sid := watchedConsole(t)
	f.event("Runtime.consoleAPICalled", map[string]any{
		"type": "warning", "timestamp": 1765000000123.0,
		"args": []any{
			map[string]any{"type": "string", "value": "load failed:"},
			map[string]any{"type": "object", "description": "Error: boom"},
			map[string]any{"type": "number", "value": 7, "description": "7"},
		},
		"stackTrace": map[string]any{"callFrames": []any{map[string]any{"url": "https://a.example/app.js", "lineNumber": 41}}},
	}, sid)
	m := h.next("browserConsole").(proto.BrowserConsole)
	want := proto.BrowserConsole{Target: "P1", Level: "warning", Text: "load failed: Error: boom 7",
		URL: "https://a.example/app.js", Line: 42, TS: 1765000000123}
	if m != want {
		t.Fatalf("got %+v want %+v", m, want)
	}
	f.event("Runtime.exceptionThrown", map[string]any{"timestamp": 1765000000999.0,
		"exceptionDetails": map[string]any{"text": "Uncaught", "url": "https://a.example/x.js", "lineNumber": 2,
			"exception": map[string]any{"description": "TypeError: x is undefined"}}}, sid)
	m = h.next("browserConsole").(proto.BrowserConsole)
	if m.Level != "error" || m.Text != "TypeError: x is undefined" || m.Line != 3 {
		t.Fatalf("exception %+v", m)
	}
	// A call that is not a message (console.clear) is not forwarded.
	f.event("Runtime.consoleAPICalled", map[string]any{"type": "clear", "args": []any{}}, sid)
	long := strings.Repeat("a", 3*proto.BrowserConsoleBytes)
	f.event("Runtime.consoleAPICalled", map[string]any{"type": "log", "timestamp": 1.0,
		"args": []any{map[string]any{"type": "string", "value": long}}}, sid)
	m = h.next("browserConsole").(proto.BrowserConsole)
	if len(m.Text) != proto.BrowserConsoleBytes || m.Level != "log" {
		t.Fatalf("long text %d bytes, level %s", len(m.Text), m.Level)
	}
}

// Negative: the console of a page that is not watched is never forwarded.
func TestConsoleOfOtherPageNotForwarded(t *testing.T) {
	b, f, _, h, sid := watchedConsole(t)
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P2", "https://b.example/")}, "")
	b.sync(t)
	other := f.waitFor(func(c command) bool { return c.Method == "Page.enable" && c.SessionID != sid })
	f.event("Runtime.consoleAPICalled", map[string]any{"type": "log",
		"args": []any{map[string]any{"type": "string", "value": "from P2"}}}, other.SessionID)
	f.event("Runtime.consoleAPICalled", map[string]any{"type": "log",
		"args": []any{map[string]any{"type": "string", "value": "from P1"}}}, sid)
	if m := h.next("browserConsole").(proto.BrowserConsole); m.Text != "from P1" {
		t.Fatalf("got %+v", m)
	}
}

func TestConsoleRateCap(t *testing.T) {
	b, f, clock, h, sid := watchedConsole(t)
	b.mu.Lock()
	fixed := time.Unix(1765000000, 0)
	b.console.now = func() time.Time { return fixed }
	b.mu.Unlock()
	for i := 0; i < ConsolePerSecond+5; i++ {
		f.event("Runtime.consoleAPICalled", map[string]any{"type": "log", "timestamp": 1.0,
			"args": []any{map[string]any{"type": "string", "value": fmt.Sprint("m", i)}}}, sid)
	}
	for i := 0; i < ConsolePerSecond; i++ {
		if m := h.next("browserConsole").(proto.BrowserConsole); m.Text != fmt.Sprint("m", i) {
			t.Fatalf("message %d: %+v", i, m)
		}
	}
	b.sync(t)
	clock.Advance(time.Second)
	m := h.next("browserConsole").(proto.BrowserConsole)
	if m.Level != "warning" || m.Text != "5 console messages dropped" {
		t.Fatalf("summary %+v", m)
	}
}

// logCall is a console call of one string argument.
func logCall(typ, text string) map[string]any {
	return map[string]any{"type": typ, "timestamp": 1765000000000.0,
		"args": []any{map[string]any{"type": "string", "value": text}}}
}

// Every level shows, and the calls DevTools shows as a row map to
// one of the five levels.
func TestConsoleEveryLevel(t *testing.T) {
	_, f, _, h, sid := watchedConsole(t)
	if !f.has("Log.enable") {
		t.Fatal("Log was not enabled on the watched session")
	}
	for _, c := range []struct{ typ, want string }{
		{"log", "log"}, {"info", "info"}, {"warning", "warning"}, {"error", "error"}, {"debug", "debug"},
		{"assert", "error"}, {"table", "log"}, {"trace", "log"}, {"dir", "log"}, {"count", "log"},
	} {
		f.event("Runtime.consoleAPICalled", logCall(c.typ, "m-"+c.typ), sid)
		m := h.next("browserConsole").(proto.BrowserConsole)
		if m.Level != c.want || m.Text != "m-"+c.typ {
			t.Fatalf("%s: got %+v", c.typ, m)
		}
	}
}

// What the browser itself logs (failed loads, violations) comes
// as Log entries, at their level.
func TestConsoleLogEntries(t *testing.T) {
	_, f, _, h, sid := watchedConsole(t)
	f.event("Log.entryAdded", map[string]any{"entry": map[string]any{"source": "network", "level": "error",
		"text": "Failed to load resource: net::ERR_BLOCKED", "url": "https://a.example/x.png", "timestamp": 1765000000500.0}}, sid)
	m := h.next("browserConsole").(proto.BrowserConsole)
	want := proto.BrowserConsole{Target: "P1", Level: "error", Text: "Failed to load resource: net::ERR_BLOCKED",
		URL: "https://a.example/x.png", TS: 1765000000500}
	if m != want {
		t.Fatalf("got %+v want %+v", m, want)
	}
	for _, c := range []struct{ level, want string }{{"verbose", "debug"}, {"info", "info"}, {"warning", "warning"}} {
		f.event("Log.entryAdded", map[string]any{"entry": map[string]any{"source": "violation", "level": c.level,
			"text": "e-" + c.level, "lineNumber": 4, "timestamp": 1.0}}, sid)
		m := h.next("browserConsole").(proto.BrowserConsole)
		if m.Level != c.want || m.Text != "e-"+c.level || m.Line != 5 {
			t.Fatalf("%s: got %+v", c.level, m)
		}
	}
	// Negative: an unknown level, a line past the wire's bound and a time
	// past it never make a message the host would refuse.
	f.event("Log.entryAdded", map[string]any{"entry": map[string]any{"level": "fatal", "text": "x"}}, sid)
	f.event("Log.entryAdded", map[string]any{"entry": map[string]any{"level": "info", "text": "big",
		"lineNumber": int64(1) << 40, "timestamp": 1e300}}, sid)
	m = h.next("browserConsole").(proto.BrowserConsole)
	if m.Text != "big" || m.Line != 0 || m.TS <= 0 || m.TS > 1<<53-1 {
		t.Fatalf("got %+v", m)
	}
	if err := m.Validate(); err != nil {
		t.Fatal(err)
	}
}

// The messages a page logged before the person watched it are
// replayed by Chromium during Runtime.enable and Log.enable, while the watch
// is still being set up; they are kept.
func TestConsoleReplayAtWatch(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://a.example/")}, "")
	b.sync(t)
	f.setAnswer(func(c command) (any, bool) {
		switch c.Method {
		case "Runtime.enable":
			f.event("Runtime.consoleAPICalled", logCall("info", "before watch"), c.SessionID)
		case "Log.enable":
			f.event("Log.entryAdded", map[string]any{"entry": map[string]any{"level": "warning", "text": "logged before"}}, c.SessionID)
		}
		return nil, false
	})
	h := connectHost(t, b)
	h.send(proto.BrowserWatch{Target: "P1", MaxWidth: 640, MaxHeight: 400})
	if m := h.next("browserConsole").(proto.BrowserConsole); m.Text != "before watch" || m.Target != "P1" {
		t.Fatalf("got %+v", m)
	}
	if m := h.next("browserConsole").(proto.BrowserConsole); m.Text != "logged before" || m.Level != "warning" {
		t.Fatalf("got %+v", m)
	}
}

// ownSessionOf is the proxy's session on a page, waited for.
func ownSessionOf(t *testing.T, b *Browser, target string) string {
	t.Helper()
	deadline := time.Now().Add(wait)
	for time.Now().Before(deadline) {
		b.mu.Lock()
		sid := b.own[target]
		b.mu.Unlock()
		if sid != "" {
			return sid
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatalf("no own session on %s", target)
	return ""
}

// Negative: while a watch is being set up only the session being enabled
// is taken; another page's session logging at that time is not forwarded.
func TestConsoleReplayOfOtherSessionNotForwarded(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://a.example/")}, "")
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P2", "https://b.example/")}, "")
	b.sync(t)
	other := ownSessionOf(t, b, "P2")
	f.setAnswer(func(c command) (any, bool) {
		if c.Method == "Runtime.enable" && c.SessionID != other {
			f.event("Runtime.consoleAPICalled", logCall("log", "from P2"), other)
			f.event("Log.entryAdded", map[string]any{"entry": map[string]any{"level": "error", "text": "from P2 log"}}, other)
			f.event("Runtime.consoleAPICalled", logCall("log", "from P1"), c.SessionID)
		}
		return nil, false
	})
	h := connectHost(t, b)
	h.send(proto.BrowserWatch{Target: "P1", MaxWidth: 640, MaxHeight: 400})
	if m := h.next("browserConsole").(proto.BrowserConsole); m.Text != "from P1" {
		t.Fatalf("got %+v", m)
	}
}

// A navigation keeps the subscription, and a second tab watched
// gets its own; the tab left is no longer forwarded.
func TestConsoleAfterNavigationAndSecondTab(t *testing.T) {
	b, f, _, h, sid := watchedConsole(t)
	f.event("Page.frameNavigated", map[string]any{"frame": map[string]any{"id": "P1", "url": "https://a.example/next"}}, sid)
	f.event("Runtime.consoleAPICalled", logCall("debug", "after navigation"), sid)
	if m := h.next("browserConsole").(proto.BrowserConsole); m.Text != "after navigation" || m.Level != "debug" {
		t.Fatalf("got %+v", m)
	}
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P2", "https://b.example/")}, "")
	b.sync(t)
	h.send(proto.BrowserWatch{Target: "P2", MaxWidth: 640, MaxHeight: 400})
	second := f.waitFor(func(c command) bool { return c.Method == "Page.startScreencast" && c.SessionID != sid }).SessionID
	enabled := false
	for _, c := range f.commands() {
		if c.Method == "Log.enable" && c.SessionID == second {
			enabled = true
		}
	}
	if !enabled {
		t.Fatal("Log was not enabled on the second tab")
	}
	f.event("Runtime.consoleAPICalled", logCall("log", "from P1"), sid)
	f.event("Runtime.consoleAPICalled", logCall("warning", "from P2"), second)
	if m := h.next("browserConsole").(proto.BrowserConsole); m.Text != "from P2" || m.Target != "P2" {
		t.Fatalf("got %+v", m)
	}
}

// A Log.enable that failed is tried again at the next watch of
// the tab, and Runtime, which worked, is not enabled twice (a second enable
// would replay the old messages).
func TestConsoleRetriesFailedLogEnable(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://a.example/")}, "")
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P2", "https://b.example/")}, "")
	b.sync(t)
	sid := ownSessionOf(t, b, "P1")
	failed := false
	f.setAnswer(func(c command) (any, bool) {
		if c.Method == "Log.enable" && c.SessionID == sid && !failed {
			failed = true
			f.emit(map[string]any{"id": c.ID, "error": map[string]any{"code": -32000, "message": "not now"}})
			return nil, true
		}
		return nil, false
	})
	count := func(method string) int {
		n := 0
		for _, c := range f.commands() {
			if c.Method == method && c.SessionID == sid {
				n++
			}
		}
		return n
	}
	h := connectHost(t, b)
	h.send(proto.BrowserWatch{Target: "P1", MaxWidth: 640, MaxHeight: 400})
	f.waitFor(func(c command) bool { return c.Method == "Page.startScreencast" && c.SessionID == sid })
	if count("Log.enable") != 1 {
		t.Fatalf("Log.enable sent %d times", count("Log.enable"))
	}
	h.send(proto.BrowserWatch{Target: "P2", MaxWidth: 640, MaxHeight: 400})
	f.waitFor(func(c command) bool { return c.Method == "Page.startScreencast" && c.SessionID != sid })
	h.send(proto.BrowserWatch{Target: "P1", MaxWidth: 640, MaxHeight: 400})
	// waitFor holds the fake's lock and scans again on each wake, so the
	// predicate counts distinct commands by itself.
	seen := map[any]bool{}
	f.waitFor(func(c command) bool {
		if c.Method == "Page.startScreencast" && c.SessionID == sid {
			seen[c.ID] = true
		}
		return len(seen) >= 2
	})
	if n := count("Log.enable"); n != 2 {
		t.Fatalf("Log.enable sent %d times, want a retry", n)
	}
	if n := count("Runtime.enable"); n != 1 {
		t.Fatalf("Runtime.enable sent %d times, want once", n)
	}
	f.event("Log.entryAdded", map[string]any{"entry": map[string]any{"level": "error", "text": "after retry"}}, sid)
	if m := h.next("browserConsole").(proto.BrowserConsole); m.Text != "after retry" {
		t.Fatalf("got %+v", m)
	}
}
