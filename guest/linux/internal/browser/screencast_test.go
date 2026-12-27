package browser

import (
	"bytes"
	"context"
	"encoding/base64"
	"image"
	"image/jpeg"
	"net"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

func tinyJPEG(t *testing.T) []byte {
	var buf bytes.Buffer
	if err := jpeg.Encode(&buf, image.NewRGBA(image.Rect(0, 0, 16, 8)), nil); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

// hostSide is the host's end of PortBrowser.
type hostSide struct {
	t    *testing.T
	conn net.Conn
	r    *proto.BrowserReader
}

func connectHost(t *testing.T, b *Browser) *hostSide {
	guest, host := net.Pipe()
	done := make(chan struct{})
	go func() {
		b.ServeHost(context.Background(), guest)
		close(done)
	}()
	t.Cleanup(func() {
		_ = host.Close()
		<-done
	})
	return &hostSide{t: t, conn: host, r: proto.NewGuestBrowserReader(host)}
}

func (h *hostSide) send(m proto.Message) {
	h.t.Helper()
	_ = h.conn.SetWriteDeadline(time.Now().Add(wait))
	if err := proto.WriteBrowser(h.conn, m); err != nil {
		h.t.Fatal(err)
	}
}

// next returns the next message of a type.
func (h *hostSide) next(typ string) proto.Message {
	h.t.Helper()
	_ = h.conn.SetReadDeadline(time.Now().Add(wait))
	for {
		m, err := h.r.Read()
		if err != nil {
			h.t.Fatal(err)
		}
		if m.Type() == typ {
			return m
		}
	}
}

func TestScreencastAckAfterHostTookFrame(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://a.example/")}, "")
	b.sync(t)
	h := connectHost(t, b)
	h.send(proto.BrowserWatch{Target: "P1", MaxWidth: 1280, MaxHeight: 800})
	start := f.waitMethod("Page.startScreencast")
	for _, want := range []string{`"format":"jpeg"`, `"quality":60`, `"maxWidth":1280`, `"maxHeight":800`} {
		if !contains(start.Params, want) {
			t.Fatalf("startScreencast %s", start.Params)
		}
	}
	if tabs := h.next("browserTabs").(proto.BrowserTabs); len(tabs.Tabs) != 1 {
		t.Fatalf("tabs %+v", tabs)
	}
	f.event("Page.screencastFrame", map[string]any{"data": base64.StdEncoding.EncodeToString(tinyJPEG(t)),
		"sessionId": 7, "metadata": map[string]any{}}, start.SessionID)
	b.sync(t)
	// Negative: no ack while the host has not read the frame (net.Pipe
	// blocks the write until it is read).
	if f.has("Page.screencastFrameAck") {
		t.Fatal("frame acknowledged before the host took it")
	}
	fr := h.next("browserFrame").(proto.BrowserFrame)
	if fr.Target != "P1" || fr.Width != 16 || fr.Height != 8 || fr.Seq != 1 {
		t.Fatalf("frame %+v", fr)
	}
	ack := f.waitMethod("Page.screencastFrameAck")
	if ack.SessionID != start.SessionID || !contains(ack.Params, `"sessionId":7`) {
		t.Fatalf("ack %+v", ack)
	}
}

// The person's input passes the lock, and the guest writes no step of it:
// the daemon writes the person's steps itself.
func TestPersonInputPassesLockAndTraceHasNoText(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://a.example/")}, "")
	b.sync(t)
	h := connectHost(t, b)
	h.send(proto.BrowserLock{Held: true, Epoch: 1})
	h.send(proto.BrowserInput{Target: "P1", Kind: "text", Text: "hunter2"})
	c := f.waitMethod("Input.insertText")
	if !contains(c.Params, "hunter2") {
		t.Fatalf("insertText %s", c.Params)
	}
	b.sync(t)
	b.mu.Lock()
	n := len(b.events)
	b.mu.Unlock()
	if n != 0 {
		t.Fatalf("%d steps kept", n)
	}
	// A marker step from the agent is the next event the host gets, once the
	// lock is given back (Page.close waits under it).
	h.send(proto.BrowserLock{Epoch: 1})
	agent := b.testClient(t)
	agent.send(map[string]any{"id": 1, "method": "Page.close", "params": map[string]any{}})
	ev := h.next("browserEvent").(proto.BrowserEvent)
	if ev.Actor != "agent" || ev.Method != "Page.close" {
		t.Fatalf("event %+v", ev)
	}
}

func TestAgentStepEvent(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://a.example/")}, "")
	b.sync(t)
	agent := b.testClient(t)
	agent.send(map[string]any{"id": 1, "method": "Target.attachToTarget", "params": map[string]any{"targetId": "P1", "flatten": true}})
	sid := stringParam(agent.answer()["result"], "sessionId")
	h := connectHost(t, b)
	agent.send(map[string]any{"id": 2, "method": "Input.dispatchKeyEvent", "sessionId": sid,
		"params": map[string]any{"type": "keyDown", "key": "s", "text": "s"}})
	agent.send(map[string]any{"id": 3, "method": "Page.navigate", "sessionId": sid,
		"params": map[string]any{"url": "https://b.example/"}})
	ev := h.next("browserEvent").(proto.BrowserEvent)
	// Negative: a typed character is not a detail.
	if ev.Actor != "agent" || ev.Method != "Input.dispatchKeyEvent" || ev.Detail != "" || ev.Target != "P1" {
		t.Fatalf("event %+v", ev)
	}
	ev = h.next("browserEvent").(proto.BrowserEvent)
	if ev.Method != "Page.navigate" || ev.URL != "https://b.example/" {
		t.Fatalf("event %+v", ev)
	}
	b.mu.Lock()
	tabs := b.tabsLocked()
	b.mu.Unlock()
	if tabs.AgentTarget != "P1" {
		t.Fatalf("tabs %+v", tabs)
	}
}

func TestDialogAnswer(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://a.example/")}, "")
	b.sync(t)
	h := connectHost(t, b)
	h.send(proto.BrowserWatch{Target: "P1", MaxWidth: 640, MaxHeight: 400})
	start := f.waitMethod("Page.startScreencast")
	f.event("Page.javascriptDialogOpening", map[string]any{"message": "Sure?\x07", "type": "confirm"}, start.SessionID)
	d := h.next("browserDialog").(proto.BrowserDialog)
	if d.Target != "P1" || d.DialogType != "confirm" || d.Message != "Sure?" {
		t.Fatalf("dialog %+v", d)
	}
	h.send(proto.BrowserDialogAnswer{ID: d.ID, Accept: true})
	c := f.waitMethod("Page.handleJavaScriptDialog")
	if c.SessionID != start.SessionID || !contains(c.Params, `"accept":true`) {
		t.Fatalf("answer %+v", c)
	}
}

func TestHostLeavingReleasesLock(t *testing.T) {
	b, _, _ := newTestBrowser(t)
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
	_ = host.Close()
	<-done
	b.mu.Lock()
	locked := b.locked
	b.mu.Unlock()
	if locked {
		t.Fatal("the lock outlived the host connection")
	}
}
