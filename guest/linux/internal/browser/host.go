package browser

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"slices"
	"strconv"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// HostQueue is how many messages may wait for the host. Beyond it a message
// is dropped (a frame is acknowledged, so the screencast goes on). 1024.
const HostQueue = 1024

type hostItem struct {
	m     proto.Message
	after func() // runs once the host took the message
	sent  func() // runs before after, only when the message was written
}

// hostConn is the host's connection on PortBrowser. One goroutine writes, so
// the pipe never waits for the host.
type hostConn struct {
	conn      net.Conn
	q         chan hostItem
	urgent    chan hostItem // dialogs: never dropped
	dropped   atomic.Int64  // browserEvents dropped from a full q
	closed    chan struct{}
	closeOnce sync.Once
}

func newHostConn(conn net.Conn) *hostConn {
	h := &hostConn{conn: conn, q: make(chan hostItem, HostQueue), urgent: make(chan hostItem, HostUrgent),
		closed: make(chan struct{})}
	go h.write()
	return h
}

func (h *hostConn) queue(m proto.Message, after func()) { h.queueSent(m, nil, after) }

// queueSent is queue with sent, which runs only when the message was
// written to the host, never when it was dropped.
func (h *hostConn) queueSent(m proto.Message, sent, after func()) {
	q := h.q
	switch m.(type) {
	case proto.BrowserDialog, proto.BrowserFileChooser, proto.BrowserAuth:
		q = h.urgent
	}
	select {
	case <-h.closed:
	case q <- hostItem{m, after, sent}:
		return
	default:
		if _, ok := m.(proto.BrowserEvent); ok {
			h.dropped.Add(1)
		}
	}
	if after != nil {
		go after()
	}
}

// gap is the browserEvent that shows how many steps were dropped, so the
// trace never loses steps silently.
func gap(n int64) proto.BrowserEvent {
	return proto.BrowserEvent{Actor: "agent", Method: "Aviary.stepsDropped", Detail: strconv.FormatInt(n, 10)}
}

func (h *hostConn) write() {
	put := func(it hostItem) {
		if err := proto.WriteBrowser(h.conn, it.m); err != nil {
			h.close()
		} else if it.sent != nil {
			it.sent()
		}
		if it.after != nil {
			it.after()
		}
	}
	for {
		select {
		case it := <-h.urgent:
			put(it)
			continue
		default:
		}
		select {
		case it := <-h.urgent:
			put(it)
		case it := <-h.q:
			put(it)
			if n := h.dropped.Swap(0); n > 0 {
				put(hostItem{m: gap(n)})
			}
		case <-h.closed:
			return
		}
	}
}

func (h *hostConn) close() {
	h.closeOnce.Do(func() {
		close(h.closed)
		_ = h.conn.Close()
	})
}

// ServeHost serves the host's connection on PortBrowser until it ends. A
// newer connection replaces an older one. When the host goes, the lock is
// given back and the screencast stops. The person who is not
// connected cannot hold the browser.
func (b *Browser) ServeHost(ctx context.Context, conn net.Conn) {
	h := newHostConn(conn)
	b.mu.Lock()
	if b.ended {
		b.mu.Unlock()
		b.serveEnded(ctx, conn)
		h.close()
		return
	}
	old := b.host
	b.host = h
	for _, ev := range b.events {
		h.queue(ev, nil)
	}
	if b.eventsLost > 0 {
		h.queue(gap(b.eventsLost), nil)
		b.eventsLost = 0
	}
	b.events = nil
	h.queue(b.tabsLocked(), nil)
	if old != nil && b.locked {
		// A new host has no lock: the daemon sends it again if the person
		// still holds the browser.
		b.releaseLocked("host replaced")
	}
	b.mu.Unlock()
	if old != nil {
		old.close()
	}
	r := proto.NewHostBrowserReader(conn)
	for {
		m, err := r.Read()
		if err != nil {
			if !errors.Is(err, io.EOF) && !errors.Is(err, net.ErrClosed) {
				b.logf("host: %v; connection closed", err)
			}
			break
		}
		if err := b.serveOne(ctx, m); err != nil {
			b.logf("host: %s: %v", m.Type(), err)
		}
	}
	b.mu.Lock()
	if b.host == h {
		b.host = nil
		if b.watch.session != "" {
			b.callLocked("Page.stopScreencast", map[string]any{}, b.watch.session, nil)
		}
		b.watch = watchState{}
		if b.locked {
			b.releaseLocked("")
		}
	}
	b.mu.Unlock()
	h.close()
}

// serveEnded serves the host after the run ended: only the profile save
// which packs what Chromium left on disk. Anything else is dropped.
func (b *Browser) serveEnded(ctx context.Context, conn net.Conn) {
	r := proto.NewHostBrowserReader(conn)
	for {
		m, err := r.Read()
		if err != nil {
			return
		}
		if p, ok := m.(proto.BrowserProfile); ok && p.Action == "save" {
			n, err := b.saveProfile(ctx)
			if err != nil {
				b.logf("host: %v", err)
			}
			// The result goes back on the same connection; a host
			// that has gone away gets nothing.
			_ = proto.WriteBrowser(conn, ProfileResult("save", n, err))
			continue
		}
		b.logf("host: %s after the run ended; dropped", m.Type())
	}
}

// serveOne handles one message of the host. While it runs the host is not
// taken as quiet, and a handler that waits on Chromium gives up after
// HostCallWait, so the next message is read. A profile save
// or restore has no such limit: it moves a whole profile.
func (b *Browser) serveOne(ctx context.Context, m proto.Message) error {
	b.mu.Lock()
	b.hostBusy++
	b.mu.Unlock()
	defer func() {
		b.mu.Lock()
		b.hostBusy--
		b.mu.Unlock()
	}()
	if _, ok := m.(proto.BrowserProfile); !ok {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, HostCallWait)
		defer cancel()
	}
	return b.fromHost(ctx, m)
}

// fromHost handles one message of the host.
func (b *Browser) fromHost(ctx context.Context, m proto.Message) error {
	switch m.(type) {
	case proto.BrowserWatch, proto.BrowserAction, proto.BrowserInput:
		// The host shows it sends no profile restore first.
		b.profileDone()
	}
	switch m := m.(type) {
	case proto.BrowserWatch:
		return b.startWatch(ctx, m)
	case proto.BrowserLock:
		b.hostLock(m)
		return nil
	case proto.BrowserInput:
		return b.input(ctx, m)
	case proto.BrowserAction:
		err := b.action(ctx, m)
		// An action may move the focus; its N is echoed by a probe
		// after it, whose commands follow the action's on the pipe.
		b.mu.Lock()
		b.focus.dropping = false
		b.hostInputLocked(m.N, false)
		if m.N > 0 {
			b.scheduleFocusLocked()
		}
		b.mu.Unlock()
		return err
	case proto.BrowserDialogAnswer:
		return b.answerDialog(m)
	case proto.BrowserFileChooserAnswer:
		return b.answerChooser(m)
	case proto.BrowserAuthAnswer:
		return b.answerAuth(m)
	case proto.BrowserProfile:
		if m.Action == "off" {
			b.turnOff()
			return nil
		}
		var n int64
		var err error
		if m.StartPage != "" {
			b.mu.Lock()
			b.startPage = m.StartPage
			b.mu.Unlock()
		}
		if m.Action == "save" {
			n, err = b.saveProfile(ctx)
		} else {
			n, err = b.restoreProfile(ctx)
		}
		b.mu.Lock()
		b.emitLocked(ProfileResult(m.Action, n, err))
		b.mu.Unlock()
		return err
	}
	return errors.New("not a host message")
}

// send sends one of the proxy's commands without waiting for its answer.
func (b *Browser) send(method string, params any, sid string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.callLocked(method, params, sid, func(_ json.RawMessage, err *CDPError) {
		if err != nil {
			b.logf("%s: %v", method, err)
		}
	})
}

// input sends the person's input to the page. The lock never holds it.
// Of pointer and key events only a press is a step of the
// trace, like the agent's.
//
// The focus is probed after Chromium answered the input's command, so
// the report, sent even when the focus did not change, echoes an N whose
// input has been handled. Every input but a wheel or a pointer move may
// move the focus: the guest rules out no key.
func (b *Browser) input(ctx context.Context, m proto.BrowserInput) error {
	b.mu.Lock()
	b.hostInputLocked(m.N, false)
	b.mu.Unlock()
	sid, err := b.ownSession(ctx, m.Target)
	if err != nil {
		return err
	}
	if b.keyDropped(ctx, m, sid) {
		return nil
	}
	var method string
	var p map[string]any
	switch m.Kind {
	case "mouse":
		x, y := b.pagePoint(m.Target, m.X, m.Y)
		method, p = "Input.dispatchMouseEvent", map[string]any{"type": m.Event, "x": x, "y": y,
			"button": m.Button, "clickCount": m.ClickCount, "modifiers": m.Modifiers}
	case "wheel":
		x, y := b.pagePoint(m.Target, m.X, m.Y)
		method, p = "Input.dispatchMouseEvent", map[string]any{"type": "mouseWheel", "x": x, "y": y,
			"deltaX": m.DeltaX, "deltaY": m.DeltaY, "modifiers": m.Modifiers}
	case "key":
		method, p = "Input.dispatchKeyEvent", map[string]any{"type": m.Event, "key": m.Key, "code": m.Code,
			"windowsVirtualKeyCode": m.KeyCode, "modifiers": m.Modifiers}
		if m.Text != "" {
			p["text"] = m.Text
		}
	case "text":
		method, p = "Input.insertText", map[string]any{"text": m.Text}
	default:
		return nil
	}
	probe := m.Kind != "wheel" && focusInput(m.Event)
	b.mu.Lock()
	defer b.mu.Unlock()
	b.hostInputLocked(m.N, true)
	b.callLocked(method, p, sid, func(_ json.RawMessage, err *CDPError) {
		if err != nil {
			b.logf("%s: %v", method, err)
		}
		b.hostInputDoneLocked(m.N, probe)
	})
	return nil
}

// printableInput tells whether a host input types a character: text, or a
// key that carries text or whose key is one character (a key-up names the
// real key too).
func printableInput(m proto.BrowserInput) bool {
	switch m.Kind {
	case "text":
		return true
	case "key":
		if m.Key == "Enter" || m.Key == "Tab" {
			return false
		}
		return m.Text != "" || utf8.RuneCountInString(m.Key) == 1
	}
	return false
}

// keyDropped is the guest's check right before a printable key of the
// person goes to the page: the focused field, probed now after
// every earlier input was handled, must be the field the host sent the key
// for, and a key the host did not treat as secret never goes into a secret
// field. A key that fails, and every later key of its burst (same field
// and belief), is dropped, and a focus report that says so goes out. A
// mouse press, Tab, Return or an action ends the burst. The page's own
// script can still move the focus between this probe and the key's
// dispatch; that window stays.
func (b *Browser) keyDropped(ctx context.Context, m proto.BrowserInput, sid string) bool {
	if !printableInput(m) {
		if (m.Kind == "mouse" && m.Event == "mousePressed") ||
			(m.Kind == "key" && (m.Key == "Tab" || m.Key == "Enter")) {
			b.mu.Lock()
			b.focus.dropping = false
			b.mu.Unlock()
		}
		return false
	}
	b.mu.Lock()
	drop := b.focus.dropping && m.Field == b.focus.dropField && m.Secret == b.focus.dropSecret
	b.mu.Unlock()
	if !drop {
		if !b.waitInputsIdle() {
			drop = true
		} else {
			f := b.probeFocus(m.Target, sid)
			drop = f.Field != m.Field || (f.Kind == "secret" && !m.Secret)
		}
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if !drop {
		b.focus.dropping = false
		return false
	}
	b.focus.dropping, b.focus.dropField, b.focus.dropSecret = true, m.Field, m.Secret
	b.focus.sent = false
	b.scheduleFocusLocked()
	return true
}

// waitInputsIdle waits until Chromium answered every host input sent
// before, at most FocusProbeWait. False when it did not.
func (b *Browser) waitInputsIdle() bool {
	b.mu.Lock()
	if len(b.focus.pending) == 0 {
		b.mu.Unlock()
		return true
	}
	if b.focus.idle == nil {
		b.focus.idle = make(chan struct{})
	}
	ch := b.focus.idle
	b.mu.Unlock()
	t := time.NewTimer(FocusProbeWait)
	defer t.Stop()
	select {
	case <-ch:
		return true
	case <-t.C:
		return false
	}
}

// action runs the person's action.
func (b *Browser) action(ctx context.Context, m proto.BrowserAction) error {
	if err := b.Start(ctx); err != nil {
		return err
	}
	switch m.Kind {
	case "new":
		url := m.URL
		if url == "" {
			url = "about:blank"
		}
		b.mu.Lock()
		b.makeRoomLocked()
		b.mu.Unlock()
		b.send("Target.createTarget", map[string]any{"url": url}, "")
		return nil
	case "close":
		b.send("Target.closeTarget", map[string]any{"targetId": m.Target}, "")
		return nil
	case "activate":
		b.send("Target.activateTarget", map[string]any{"targetId": m.Target}, "")
		return nil
	case "moveDownload":
		return b.moveDownload(m.DownloadID)
	}
	sid, err := b.ownSession(ctx, m.Target)
	if err != nil {
		return err
	}
	switch m.Kind {
	case "navigate":
		b.send("Page.navigate", map[string]any{"url": m.URL}, sid)
	case "reload":
		b.send("Page.reload", map[string]any{}, sid)
	case "copySelection":
		b.mu.Lock()
		b.copySelectionLocked(m.Target, sid)
		b.mu.Unlock()
	case "back", "forward":
		raw, err := b.call(ctx, "Page.getNavigationHistory", map[string]any{}, sid)
		if err != nil {
			return err
		}
		var h struct {
			CurrentIndex int `json:"currentIndex"`
			Entries      []struct {
				ID int64 `json:"id"`
			} `json:"entries"`
		}
		if err := json.Unmarshal(raw, &h); err != nil {
			return err
		}
		i := h.CurrentIndex - 1
		if m.Kind == "forward" {
			i = h.CurrentIndex + 1
		}
		if i < 0 || i >= len(h.Entries) {
			return nil
		}
		b.send("Page.navigateToHistoryEntry", map[string]any{"entryId": h.Entries[i].ID}, sid)
	}
	return nil
}

// moveDownload moves a completed download into the run's project folder
// as the agent user, and takes it off the list.
func (b *Browser) moveDownload(id string) error {
	b.mu.Lock()
	name, ok := b.files[id]
	done := false
	for _, d := range b.downloads {
		if d.ID == id && d.State == "completed" {
			done = true
		}
	}
	project := b.run.Project
	b.mu.Unlock()
	if !ok || !done {
		return errors.New("no completed download with that id")
	}
	if project == nil {
		return errors.New("moving a download is not available")
	}
	dir, uid, gid, ok := project()
	if !ok {
		return errors.New("the run has no project folder yet")
	}
	// allowAndName saves the file under its id.
	if err := moveDownloadFile(b.cfg.DownloadDir, id, dir, name, uid, gid); err != nil {
		return err
	}
	b.mu.Lock()
	delete(b.files, id)
	b.downloads = slices.DeleteFunc(b.downloads, func(d proto.BrowserDownload) bool { return d.ID == id })
	if b.host != nil {
		b.host.queue(proto.BrowserDownloads{Items: append([]proto.BrowserDownload(nil), b.downloads...)}, nil)
	}
	b.mu.Unlock()
	return nil
}

// answerDialog answers a dialog the host was told of.
func (b *Browser) answerDialog(m proto.BrowserDialogAnswer) error {
	b.mu.Lock()
	d, ok := b.dialogs[m.ID]
	delete(b.dialogs, m.ID)
	if !ok {
		err := b.prompts.unknownErr(m.ID, "dialog")
		b.mu.Unlock()
		return err
	}
	b.prompts.markAnswered(m.ID, "person")
	b.prompts.personDialog.add(d.target)
	b.mu.Unlock()
	p := map[string]any{"accept": m.Accept}
	if m.PromptText != "" {
		p["promptText"] = m.PromptText
	}
	b.send("Page.handleJavaScriptDialog", p, d.session)
	return nil
}

// SetRun gives the browser the run's hooks: the bulk transfer for the
// profile and the project folder for downloads.
func (b *Browser) SetRun(h RunHooks) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.run = h
}
