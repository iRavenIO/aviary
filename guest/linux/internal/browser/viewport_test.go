package browser

import (
	"context"
	"encoding/base64"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// A watch with the pane's size sets the page's viewport to it,
// at the Mac's scale, and screencasts at that size times the scale.
func TestWatchSetsViewportToThePane(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://a.example/")}, "")
	b.sync(t)
	h := connectHost(t, b)
	h.send(proto.BrowserWatch{Target: "P1", MaxWidth: 1600, MaxHeight: 1000,
		ViewWidth: 800, ViewHeight: 500, Scale: 2})
	m := f.waitMethod("Emulation.setDeviceMetricsOverride")
	for _, want := range []string{`"width":800`, `"height":500`, `"deviceScaleFactor":2`, `"mobile":false`} {
		if !contains(m.Params, want) {
			t.Fatalf("override %s", m.Params)
		}
	}
	start := f.waitMethod("Page.startScreencast")
	if !contains(start.Params, `"maxWidth":1600`) || !contains(start.Params, `"maxHeight":1000`) {
		t.Fatalf("startScreencast %s", start.Params)
	}
}

// Negative: a pane whose size times the scale passes BrowserFrameSide gets
// a smaller scale, so Chromium never draws more than the frame limit.
func TestViewMetricsCapTheScale(t *testing.T) {
	metrics, w, h := viewMetrics(proto.BrowserWatch{ViewWidth: 4096, ViewHeight: 1024, Scale: 3})
	if metrics["deviceScaleFactor"].(float64) != 1 || w != 4096 || h != 1024 {
		t.Fatalf("metrics %v %d %d", metrics, w, h)
	}
	_, w, h = viewMetrics(proto.BrowserWatch{ViewWidth: 3000, ViewHeight: 100, Scale: 2})
	if w > proto.BrowserFrameSide || h > proto.BrowserFrameSide {
		t.Fatalf("picture %dx%d", w, h)
	}
}

// An older host sends no view: no override, the screencast as before.
func TestWatchWithoutViewSetsNoOverride(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://a.example/")}, "")
	b.sync(t)
	h := connectHost(t, b)
	h.send(proto.BrowserWatch{Target: "P1", MaxWidth: 640, MaxHeight: 400})
	f.waitMethod("Page.startScreencast")
	if f.has("Emulation.setDeviceMetricsOverride") {
		t.Fatal("override without a view")
	}
}

// The host's point is in the picture's pixels; the guest maps it
// to the page's CSS pixels by the frame's metadata, so a click lands on
// what the person saw.
func TestClickMapsPicturePixelsToPage(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://a.example/")}, "")
	b.sync(t)
	h := connectHost(t, b)
	h.send(proto.BrowserWatch{Target: "P1", MaxWidth: 16, MaxHeight: 8})
	start := f.waitMethod("Page.startScreencast")
	// The picture is 16x8 pixels of a 1280x640 viewport.
	f.event("Page.screencastFrame", map[string]any{"data": base64.StdEncoding.EncodeToString(tinyJPEG(t)),
		"sessionId": 1, "metadata": map[string]any{"deviceWidth": 1280, "deviceHeight": 640}}, start.SessionID)
	// the mapping follows the picture only once the host took it.
	if x, _ := b.pagePoint("P1", 8, 4); x != 8 {
		t.Fatalf("mapped by a picture the host has not taken: %v", x)
	}
	h.next("browserFrame")
	waitMapped(t, b)
	h.send(proto.BrowserLock{Held: true, Epoch: 1})
	h.send(proto.BrowserInput{Target: "P1", Kind: "mouse", Event: "mousePressed", X: 8, Y: 4,
		Button: "left", ClickCount: 1})
	c := f.waitMethod("Input.dispatchMouseEvent")
	if !contains(c.Params, `"x":640`) || !contains(c.Params, `"y":320`) {
		t.Fatalf("mouse %s", c.Params)
	}
}

// Before any picture a point passes as it is.
func TestPagePointWithoutPicture(t *testing.T) {
	b := New(Config{Launch: newFakeChrome(t).launch, Clock: &fakeClock{}})
	t.Cleanup(b.Stop)
	if x, y := b.pagePoint("P1", 10, 20); x != 10 || y != 20 {
		t.Fatalf("%v %v", x, y)
	}
}

// The start page of browserProfile restore reaches Chromium's
// launch, and a watch with no target starts the browser (the Browser tab
// opened), so its first tab opens the start page with no step of the agent.
func TestStartPageReachesLaunchOnEmptyWatch(t *testing.T) {
	f := newFakeChrome(t)
	var mu sync.Mutex
	var page string
	launch := func(ctx context.Context) (*Pipe, error) {
		mu.Lock()
		page = StartPageOf(ctx)
		mu.Unlock()
		return f.launch(ctx)
	}
	b := New(Config{Launch: launch, Clock: &fakeClock{}})
	t.Cleanup(b.Stop)
	b.mu.Lock()
	b.startPage = "https://start.example/"
	b.mu.Unlock()
	b.profileDone()
	h := connectHost(t, b)
	h.send(proto.BrowserWatch{Target: "", MaxWidth: 640, MaxHeight: 400})
	h.next("browserTabs")
	f.waitMethod("Target.setDiscoverTargets")
	mu.Lock()
	defer mu.Unlock()
	if page != "https://start.example/" {
		t.Fatalf("launch page %q", page)
	}
}

func waitMapped(t *testing.T, b *Browser) {
	t.Helper()
	deadline := time.Now().Add(wait)
	for time.Now().Before(deadline) {
		if x, _ := b.pagePoint("P1", 8, 4); x != 8 {
			return
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatal("the mapping never followed the picture")
}

// A tab the person left loses the pane's viewport and the forced
// focus; a new size on the same tab clears nothing.
func TestLeftTabGetsItsViewportBack(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	for _, id := range []string{"P1", "P2"} {
		f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo(id, "https://a.example/")}, "")
	}
	b.sync(t)
	h := connectHost(t, b)
	view := proto.BrowserWatch{Target: "P1", MaxWidth: 64, MaxHeight: 64, ViewWidth: 32, ViewHeight: 32, Scale: 2}
	h.send(view)
	first := f.waitMethod("Page.startScreencast")
	view.ViewWidth = 40
	h.send(view)
	f.waitFor(func(c command) bool { return c.Method == "Page.startScreencast" && c.ID != first.ID })
	if f.has("Emulation.clearDeviceMetricsOverride") {
		t.Fatal("cleared on a resize of the same tab")
	}
	h.send(proto.BrowserWatch{Target: "P2", MaxWidth: 64, MaxHeight: 64})
	c := f.waitMethod("Emulation.clearDeviceMetricsOverride")
	if c.SessionID != first.SessionID {
		t.Fatalf("cleared on %s, want %s", c.SessionID, first.SessionID)
	}
	off := f.waitFor(func(c command) bool {
		return c.Method == "Emulation.setFocusEmulationEnabled" && contains(c.Params, `"enabled":false`)
	})
	if off.SessionID != first.SessionID {
		t.Fatalf("focus off on %s", off.SessionID)
	}
}
