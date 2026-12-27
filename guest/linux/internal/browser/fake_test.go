package browser

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"sync"
	"testing"
	"time"
)

// wait is the bound of a test's wait for another goroutine. It is not a
// timing under test: no test depends on how long anything takes.
const wait = 10 * time.Second

// fakeChrome answers canned CDP on a pipe pair, like Chromium on fds 3 and 4.
type fakeChrome struct {
	t       *testing.T
	mu      sync.Mutex
	cond    *sync.Cond
	got     []command
	toProxy *io.PipeWriter
	nextT   int
	nextS   int
	// answer, when set, answers a method instead of the defaults; ok false
	// falls back to them.
	answer   func(c command) (result any, ok bool)
	launches int
	stopped  bool
	// steps records "close" (Browser.close), "exit" (the pipe ended after
	// it) and "stop" (Pipe.Stop) in order; ignoreClose keeps the fake
	// running after Browser.close, like a Chromium that hangs.
	steps       []string
	ignoreClose bool
}

func newFakeChrome(t *testing.T) *fakeChrome {
	f := &fakeChrome{t: t}
	f.cond = sync.NewCond(&f.mu)
	return f
}

func (f *fakeChrome) launch(context.Context) (*Pipe, error) {
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	f.mu.Lock()
	f.launches++
	f.toProxy = outW
	f.mu.Unlock()
	go f.serve(inR)
	var once sync.Once
	return &Pipe{In: inW, Out: outR, Stop: func() {
		once.Do(func() {
			f.mu.Lock()
			f.stopped = true
			f.steps = append(f.steps, "stop")
			f.mu.Unlock()
			_ = inR.Close()
			_ = outW.Close()
		})
	}}, nil
}

func (f *fakeChrome) serve(r io.Reader) {
	br := bufio.NewReader(r)
	for {
		raw, err := br.ReadBytes(0)
		if err != nil {
			return
		}
		var c command
		if err := json.Unmarshal(raw[:len(raw)-1], &c); err != nil {
			f.t.Errorf("fake chrome: %v", err)
			return
		}
		f.mu.Lock()
		f.got = append(f.got, c)
		f.cond.Broadcast()
		f.mu.Unlock()
		f.reply(c)
	}
}

// setAnswer replaces the answer hook; the fake reads it on its own
// goroutine.
func (f *fakeChrome) setAnswer(a func(c command) (result any, ok bool)) {
	f.mu.Lock()
	f.answer = a
	f.mu.Unlock()
}

// emit sends one message to the proxy.
func (f *fakeChrome) emit(v any) {
	f.mu.Lock()
	w := f.toProxy
	f.mu.Unlock()
	b, _ := json.Marshal(v)
	_, _ = w.Write(append(b, 0))
}

func (f *fakeChrome) event(method string, params any, sid string) {
	m := map[string]any{"method": method, "params": params}
	if sid != "" {
		m["sessionId"] = sid
	}
	f.emit(m)
}

func pageInfo(id, url string) map[string]any {
	return map[string]any{"targetId": id, "type": "page", "title": "t " + id, "url": url, "attached": false}
}

func (f *fakeChrome) reply(c command) {
	f.mu.Lock()
	answer := f.answer
	f.mu.Unlock()
	if answer != nil {
		if r, ok := answer(c); ok {
			f.emit(map[string]any{"id": c.ID, "result": r})
			return
		}
	}
	var result any = map[string]any{}
	switch c.Method {
	case "Browser.getVersion":
		result = map[string]any{"product": "Chrome/161.0.8219.4", "protocolVersion": "1.3"}
	case "Target.createTarget":
		f.mu.Lock()
		f.nextT++
		id := fmt.Sprintf("NEW%d", f.nextT)
		f.mu.Unlock()
		f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo(id, "about:blank")}, "")
		result = map[string]any{"targetId": id}
	case "Target.closeTarget":
		id := stringParam(c.Params, "targetId")
		f.event("Target.targetDestroyed", map[string]any{"targetId": id}, "")
		result = map[string]any{"success": true}
	case "Target.attachToTarget":
		f.mu.Lock()
		f.nextS++
		sid := fmt.Sprintf("S%d", f.nextS)
		f.mu.Unlock()
		tid := stringParam(c.Params, "targetId")
		f.event("Target.attachedToTarget", map[string]any{"sessionId": sid,
			"targetInfo": pageInfo(tid, ""), "waitingForDebugger": false}, "")
		result = map[string]any{"sessionId": sid}
	}
	f.emit(map[string]any{"id": c.ID, "result": result})
	if c.Method == "Browser.close" {
		f.mu.Lock()
		f.steps = append(f.steps, "close")
		w, ignore := f.toProxy, f.ignoreClose
		if !ignore {
			f.steps = append(f.steps, "exit")
		}
		f.mu.Unlock()
		if !ignore {
			_ = w.Close()
		}
	}
}

// waitFor waits until a command matches and returns it.
func (f *fakeChrome) waitFor(match func(command) bool) command {
	f.t.Helper()
	deadline := time.Now().Add(wait)
	stop := time.AfterFunc(wait, func() {
		f.mu.Lock()
		f.cond.Broadcast()
		f.mu.Unlock()
	})
	defer stop.Stop()
	f.mu.Lock()
	defer f.mu.Unlock()
	for {
		for _, c := range f.got {
			if match(c) {
				return c
			}
		}
		if time.Now().After(deadline) {
			f.t.Fatalf("fake chrome: no matching command; got %v", methods(f.got))
		}
		f.cond.Wait()
	}
}

func (f *fakeChrome) waitMethod(method string) command {
	f.t.Helper()
	return f.waitFor(func(c command) bool { return c.Method == method })
}

// has reports whether a command of method came.
func (f *fakeChrome) has(method string) bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	for _, c := range f.got {
		if c.Method == method {
			return true
		}
	}
	return false
}

func (f *fakeChrome) commands() []command {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]command(nil), f.got...)
}

func methods(cs []command) []string {
	var out []string
	for _, c := range cs {
		out = append(out, c.Method)
	}
	return out
}

// fakeClock fires its timers only when the test advances it.
type fakeClock struct {
	mu     sync.Mutex
	now    time.Duration
	timers []*fakeTimer
}

type fakeTimer struct {
	at      time.Duration
	f       func()
	stopped bool
	c       *fakeClock
}

func (c *fakeClock) AfterFunc(d time.Duration, f func()) Timer {
	c.mu.Lock()
	defer c.mu.Unlock()
	t := &fakeTimer{at: c.now + d, f: f, c: c}
	c.timers = append(c.timers, t)
	return t
}

func (t *fakeTimer) Stop() bool {
	t.c.mu.Lock()
	defer t.c.mu.Unlock()
	was := !t.stopped
	t.stopped = true
	return was
}

func (c *fakeClock) Advance(d time.Duration) {
	c.mu.Lock()
	c.now += d
	var due []*fakeTimer
	for _, t := range c.timers {
		if !t.stopped && t.at <= c.now {
			t.stopped = true
			due = append(due, t)
		}
	}
	c.mu.Unlock()
	for _, t := range due {
		t.f()
	}
}

// testClient is an agent connection without a WebSocket: the test reads its
// queue.
type testClient struct {
	t *testing.T
	b *Browser
	c *client
}

func (b *Browser) testClient(t *testing.T) *testClient {
	c := newClient(nil)
	b.mu.Lock()
	b.clients[c] = true
	b.mu.Unlock()
	return &testClient{t: t, b: b, c: c}
}

func (tc *testClient) send(v any) bool {
	raw, _ := json.Marshal(v)
	return tc.b.fromAgent(tc.c, raw)
}

// next returns the next message the client got.
func (tc *testClient) next() map[string]json.RawMessage {
	tc.t.Helper()
	select {
	case raw := <-tc.c.q:
		var m map[string]json.RawMessage
		if err := json.Unmarshal(raw, &m); err != nil {
			tc.t.Fatal(err)
		}
		return m
	case <-time.After(wait):
		tc.t.Fatal("the client got nothing")
	}
	return nil
}

// answer returns the next answer, skipping events.
func (tc *testClient) answer() map[string]json.RawMessage {
	tc.t.Helper()
	for {
		m := tc.next()
		if _, ok := m["id"]; ok {
			return m
		}
	}
}

// empty reports whether nothing waits in the client's queue.
func (tc *testClient) empty() bool { return len(tc.c.q) == 0 }

func newTestBrowser(t *testing.T) (*Browser, *fakeChrome, *fakeClock) {
	f := newFakeChrome(t)
	clock := &fakeClock{}
	b := New(Config{Launch: f.launch, Clock: clock})
	t.Cleanup(b.Stop)
	b.profileDone()
	if err := b.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	b.sync(t) // every setup command came before this one
	return b, f, clock
}

// sync waits until the proxy handled everything the fake sent before: a
// Browser.getVersion round trip through the pipe.
func (b *Browser) sync(t *testing.T) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), wait)
	defer cancel()
	if _, err := b.call(ctx, "Browser.getVersion", map[string]any{}, ""); err != nil {
		t.Fatal(err)
	}
}

func contains(raw []byte, s string) bool { return bytes.Contains(raw, []byte(s)) }
