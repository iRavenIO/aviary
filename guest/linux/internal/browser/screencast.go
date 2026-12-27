package browser

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// ScreencastQuality is the JPEG quality of the screencast.
const ScreencastQuality = 60

// watchState is the page the host watches and the proxy's session on it.
type watchState struct {
	target  string
	session string
	seq     int64
	// The last picture's size in pixels and the page's viewport in CSS
	// pixels (the frame's metadata), so a host point, which is in the
	// picture's pixels, maps to the page.
	frameW, frameH int64
	cssW, cssH     float64
}

// pagePoint maps a point of the host, in the pixels of the watched page's
// last picture, to the page's CSS pixels, which Input.dispatchMouseEvent
// takes. The picture is the viewport scaled to the host's
// maxWidth and maxHeight, and by the scale factor, so without this a click
// lands off the link the person saw; the wheel hid it, since it scrolls
// from any point. Before the first picture, or on another target, the
// point passes as it is.
func (b *Browser) pagePoint(target string, x, y int64) (float64, float64) {
	b.mu.Lock()
	w := b.watch
	b.mu.Unlock()
	if w.target != target || w.frameW <= 0 || w.frameH <= 0 || w.cssW <= 0 || w.cssH <= 0 {
		return float64(x), float64(y)
	}
	return float64(x) * w.cssW / float64(w.frameW), float64(y) * w.cssH / float64(w.frameH)
}

// viewMetrics is the device metrics override of a watch that names the
// pane's size, and the picture's largest size. The scale is cut
// so that the page in pixels stays within BrowserFrameSide.
//
// Emulation.setDeviceMetricsOverride, not Browser.setWindowBounds: the
// override acts on the watched page alone (the window holds every tab, and
// the agent may work in another one), it sets the device scale factor so a
// Retina pane gets a sharp picture, and Chromium lays the page out and
// takes Page.captureScreenshot at the overridden viewport, so the agent's
// screenshots show what the person sees. Window bounds cannot set the scale.
func viewMetrics(m proto.BrowserWatch) (metrics map[string]any, maxW, maxH int64) {
	scale := float64(m.Scale)
	side := float64(max(m.ViewWidth, m.ViewHeight))
	if limit := float64(proto.BrowserFrameSide) / side; scale > limit {
		scale = limit
	}
	metrics = map[string]any{"width": m.ViewWidth, "height": m.ViewHeight,
		"deviceScaleFactor": scale, "mobile": false}
	maxW = min(int64(float64(m.ViewWidth)*scale), proto.BrowserFrameSide)
	maxH = min(int64(float64(m.ViewHeight)*scale), proto.BrowserFrameSide)
	return metrics, max(maxW, 1), max(maxH, 1)
}

// dialog is a JavaScript dialog open in a page the proxy has a session on.
type dialog struct {
	session string
	target  string
}

// ownSession returns the proxy's session on a page, attaching first when
// there is none. b.mu must not be held.
func (b *Browser) ownSession(ctx context.Context, targetID string) (string, error) {
	b.mu.Lock()
	t := b.tabs.find(targetID)
	sid := b.own[targetID]
	switch {
	case t == nil || t.Type != "page":
		b.mu.Unlock()
		return "", fmt.Errorf("browser: %s is not a page", targetID)
	case sid != "":
		b.mu.Unlock()
		return sid, nil
	case !b.running:
		b.mu.Unlock()
		return "", errNotRunning
	}
	ch := make(chan *CDPError, 1)
	p := &pending{method: "Target.attachToTarget", params: mustJSON(map[string]any{"targetId": targetID, "flatten": true}),
		done: func(_ json.RawMessage, err *CDPError) { ch <- err }}
	b.nextID++
	b.pending[b.nextID] = p
	b.attaching[targetID] = append(b.attaching[targetID], attachWait{p: p})
	b.out.push(mustJSON(command{ID: b.nextID, Method: p.method, Params: p.params}))
	b.mu.Unlock()
	select {
	case err := <-ch:
		if err != nil {
			return "", err
		}
	case <-ctx.Done():
		return "", ctx.Err()
	}
	b.mu.Lock()
	sid = b.own[targetID]
	b.mu.Unlock()
	if sid == "" {
		return "", errors.New("browser: no session on the page")
	}
	return sid, nil
}

// ownAutoAttach attaches the proxy's session to the frames of a page, not
// paused, and to iframes only.
var ownAutoAttach = map[string]any{"autoAttach": true, "waitForDebuggerOnStart": false, "flatten": true,
	"filter": []map[string]any{{"type": "iframe", "exclude": false}}}

// watch starts the screencast of the page the host asked for, on that page
// only, and stops the one before. An empty target stops watching.
func (b *Browser) startWatch(ctx context.Context, m proto.BrowserWatch) error {
	b.mu.Lock()
	old := b.watch
	b.watch = watchState{}
	b.console.arming = ""
	if old.session != "" {
		b.callLocked("Page.stopScreencast", map[string]any{}, old.session, nil)
		// a tab the person left gets its own viewport and focus
		// back, so the agent's tab keeps no narrow pane size.
		if old.target != m.Target {
			b.callLocked("Emulation.clearDeviceMetricsOverride", map[string]any{}, old.session, nil)
			b.callLocked("Emulation.setFocusEmulationEnabled", map[string]any{"enabled": false}, old.session, nil)
		}
	}
	b.sendTabsLocked()
	b.mu.Unlock()
	if err := b.Start(ctx); err != nil {
		return err
	}
	// The host's Browser tab opening starts the browser, whose
	// first tab opens the start page; an empty target watches nothing.
	if m.Target == "" {
		return nil
	}
	sid, err := b.ownSession(ctx, m.Target)
	if err != nil {
		return err
	}
	if _, err := b.call(ctx, "Page.enable", map[string]any{}, sid); err != nil {
		return err
	}
	b.enableConsole(ctx, sid)
	// the proxy's own sessions on the page's out-of-process
	// frames, so the focus probe reads fields in cross-site frames.
	if _, err := b.call(ctx, "Target.setAutoAttach", ownAutoAttach, sid); err != nil {
		b.logf("Target.setAutoAttach: %v", err)
	}
	b.mu.Lock()
	b.watch = watchState{target: m.Target, session: sid}
	b.console.arming = ""
	b.focus.dropping = false
	b.sendTabsLocked()
	b.focus.sent = false
	b.scheduleFocusLocked()
	b.mu.Unlock()
	// The watched page acts as focused, so the person's Tab
	// and clicks move its focus also while it is not Chromium's active
	// tab (the headless window has no OS focus to give it).
	if _, err := b.call(ctx, "Emulation.setFocusEmulationEnabled", map[string]any{"enabled": true}, sid); err != nil {
		b.logf("Emulation.setFocusEmulationEnabled: %v", err)
	}
	maxW, maxH := m.MaxWidth, m.MaxHeight
	if m.ViewWidth > 0 {
		var metrics map[string]any
		metrics, maxW, maxH = viewMetrics(m)
		if _, err := b.call(ctx, "Emulation.setDeviceMetricsOverride", metrics, sid); err != nil {
			b.logf("Emulation.setDeviceMetricsOverride: %v", err)
			maxW, maxH = m.MaxWidth, m.MaxHeight
		}
	}
	_, err = b.call(ctx, "Page.startScreencast", map[string]any{
		"format": "jpeg", "quality": ScreencastQuality,
		"maxWidth": maxW, "maxHeight": maxH, "everyNthFrame": 1,
	}, sid)
	return err
}

// ownEventLocked handles an event of one of the proxy's sessions.
func (b *Browser) ownEventLocked(m pipeMessage, s *session) {
	switch m.Method {
	case "Page.screencastFrame":
		b.frameLocked(m, s)
	case "Page.frameStartedLoading", "Page.frameStoppedLoading":
		// The main frame's id is the page's target id.
		if t := b.tabs.find(s.target); t != nil && stringParam(m.Params, "frameId") == s.target {
			t.Loading = m.Method == "Page.frameStartedLoading"
			b.sendTabsLocked()
			// A page that ends loading may have focused a field
			// itself (autofocus), with no input of the person.
			if !t.Loading && m.SessionID == b.watch.session {
				b.scheduleFocusLocked()
			}
		}
	case "Page.javascriptDialogOpening":
		b.dialogLocked(m, s)
	case "Page.javascriptDialogClosed":
		b.dialogClosedLocked(m.SessionID)
	case "Page.frameNavigated":
		// A page's prompts end with its document.
		var p struct {
			Frame struct {
				ID       string `json:"id"`
				ParentID string `json:"parentId"`
			} `json:"frame"`
		}
		if json.Unmarshal(m.Params, &p) == nil && p.Frame.ParentID == "" && p.Frame.ID == s.target {
			b.pagePromptsGoneLocked(s.target, "")
		}
	case "Runtime.consoleAPICalled", "Runtime.exceptionThrown", "Log.entryAdded":
		b.consoleEventLocked(m, s)
	case "Page.fileChooserOpened":
		b.chooserLocked(m, s)
	case "Fetch.authRequired":
		b.authLocked(m, s)
	case "Fetch.requestPaused":
		// No pattern asks for this; a paused request goes on at once.
		if rid := stringParam(m.Params, "requestId"); rid != "" {
			b.callLocked("Fetch.continueRequest", map[string]any{"requestId": rid}, m.SessionID, nil)
		}
	}
}

// frameLocked sends one screencast picture to the host. The frame is
// acknowledged only after the host connection took it, so a slow link
// drops frames in Chromium instead of queueing them here.
func (b *Browser) frameLocked(m pipeMessage, s *session) {
	var p struct {
		Data      string `json:"data"`
		SessionID int64  `json:"sessionId"`
		Metadata  struct {
			DeviceWidth  float64 `json:"deviceWidth"`
			DeviceHeight float64 `json:"deviceHeight"`
		} `json:"metadata"`
	}
	if json.Unmarshal(m.Params, &p) != nil {
		return
	}
	sid := m.SessionID
	ack := func() {
		b.mu.Lock()
		defer b.mu.Unlock()
		b.callLocked("Page.screencastFrameAck", map[string]any{"sessionId": p.SessionID}, sid, nil)
	}
	body, err := base64.StdEncoding.DecodeString(p.Data)
	w, h, ok := proto.JPEGSize(body)
	if err != nil || !ok || b.host == nil || b.watch.session != sid || !validID(s.target) {
		go ack()
		return
	}
	b.watch.seq++
	f := proto.BrowserFrame{Target: s.target, Seq: b.watch.seq, Width: int64(w), Height: int64(h), Body: body}
	if f.Validate() != nil {
		go ack()
		return
	}
	// the mapping follows a picture only once the host took
	// it, so a click is mapped by the picture the person could have seen.
	cssW, cssH := p.Metadata.DeviceWidth, p.Metadata.DeviceHeight
	b.host.queueSent(f, func() {
		b.mu.Lock()
		if b.watch.session == sid {
			b.watch.frameW, b.watch.frameH = int64(w), int64(h)
			b.watch.cssW, b.watch.cssH = cssW, cssH
		}
		b.mu.Unlock()
	}, ack)
}

// DialogAttachWait bounds the proxy's attach to a new page for its
// dialogs. 30 seconds.
const DialogAttachWait = 30 * time.Second

// watchDialogs attaches the proxy to a new page and enables its Page
// domain, so a dialog on any page reaches the host, watched or not. It runs
// on its own goroutine: a page that hangs holds nothing else.
func (b *Browser) watchDialogs(targetID string) {
	ctx, cancel := context.WithCancel(context.Background())
	timer := b.clock.AfterFunc(DialogAttachWait, cancel)
	defer func() {
		timer.Stop()
		cancel()
	}()
	sid, err := b.ownSession(ctx, targetID)
	if err != nil {
		return
	}
	if _, err := b.call(ctx, "Page.enable", map[string]any{}, sid); err != nil {
		b.logf("dialogs of %s: %v", targetID, err)
	}
}

// dialogLocked tells the host of a dialog and keeps its session for the
// answer.
func (b *Browser) dialogLocked(m pipeMessage, s *session) {
	var p struct {
		Message       string `json:"message"`
		Type          string `json:"type"`
		DefaultPrompt string `json:"defaultPrompt"`
	}
	// One dialog, one message: only the proxy's current session on the
	// page counts, not an older one it attached at the same time.
	if json.Unmarshal(m.Params, &p) != nil || !validID(s.target) || b.own[s.target] != m.SessionID {
		return
	}
	b.dialogSeq++
	id := fmt.Sprintf("d%d", b.dialogSeq)
	b.prompts.init()
	b.prompts.personDialog.remove(func(k string) bool { return k == s.target })
	b.dialogs[id] = dialog{session: m.SessionID, target: s.target}
	if b.host != nil {
		b.host.queue(proto.BrowserDialog{
			Target: s.target, ID: id, DialogType: p.Type,
			Message:       cleanText(p.Message, proto.BrowserDialogBytes, true),
			DefaultPrompt: cleanText(p.DefaultPrompt, proto.BrowserDialogBytes, true),
		}, nil)
	}
}

// downloadEventLocked keeps the download list and sends it to the host.
func (b *Browser) downloadEventLocked(m pipeMessage) {
	var p struct {
		GUID              string  `json:"guid"`
		SuggestedFilename string  `json:"suggestedFilename"`
		TotalBytes        float64 `json:"totalBytes"`
		ReceivedBytes     float64 `json:"receivedBytes"`
		State             string  `json:"state"`
	}
	if json.Unmarshal(m.Params, &p) != nil || !validID(p.GUID) {
		return
	}
	i := -1
	for j, d := range b.downloads {
		if d.ID == p.GUID {
			i = j
		}
	}
	if m.Method == "Browser.downloadWillBegin" {
		if i >= 0 {
			return
		}
		if len(b.downloads) == proto.BrowserDownloadsMax {
			delete(b.files, b.downloads[0].ID)
			b.downloads = b.downloads[1:]
		}
		name := downloadName(p.SuggestedFilename)
		b.files[p.GUID] = name
		b.downloads = append(b.downloads, proto.BrowserDownload{ID: p.GUID, Name: name, State: "inProgress"})
	} else {
		if i < 0 {
			return
		}
		d := &b.downloads[i]
		d.Bytes, d.Total = int64(max(0, p.ReceivedBytes)), int64(max(0, p.TotalBytes))
		switch p.State {
		case "inProgress", "completed", "canceled":
			d.State = p.State
		}
	}
	if b.host != nil {
		b.host.queue(proto.BrowserDownloads{Items: append([]proto.BrowserDownload(nil), b.downloads...)}, nil)
	}
}

// downloadName is a name a download may show: no '/', no leading dot, not
// empty. Anything else becomes "download".
func downloadName(s string) string {
	s = cleanText(proto.CleanDownloadName(s), proto.BrowserNameBytes, false)
	if s == "" || s[0] == '.' || containsSlash(s) {
		return "download"
	}
	return s
}

func containsSlash(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] == '/' {
			return true
		}
	}
	return false
}
