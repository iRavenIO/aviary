package agent

import (
	"context"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
	"gitlab.com/koushamad/aviary/guest/linux/internal/run"
)

const ctID = "0123456789abcdef"

// fakePodmanDir serves a one-container list on <dir>/<uid>/podman/podman.sock
// and returns dir.
func fakePodmanDir(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "ag") // a Unix socket path is short on macOS
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	podman := filepath.Join(dir, strconv.Itoa(os.Getuid()), "podman")
	if err := os.MkdirAll(podman, 0o700); err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("unix", filepath.Join(podman, "podman.sock"))
	if err != nil {
		t.Fatal(err)
	}
	srv := &http.Server{ReadHeaderTimeout: 5 * time.Second, Handler: http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`[{"Id":"` + ctID + `","Names":["web"],"Image":"nginx","State":"running"}]`))
	})}
	go func() { _ = srv.Serve(ln) }()
	t.Cleanup(func() { _ = srv.Close() })
	return dir
}

// withRealContainers uses run.ContainerWatcher on the fake Podman of dir.
func withRealContainers(dir string) func(*Config) {
	return func(c *Config) {
		withRun(nil)(c)
		c.NewContainers = func(uid int, send func(proto.GuestControl) bool) Containers {
			return run.NewContainerWatcher(run.ContainerConfig{UID: uid, RunUserDir: dir, Send: send,
				Interval: 20 * time.Millisecond})
		}
	}
}

// fakeContainers records what the agent asks of it. Act blocks until release
// is closed or its context ends.
type fakeContainers struct {
	mu      sync.Mutex
	uid     int
	send    func(proto.GuestControl) bool
	calls   []string
	closed  bool
	acting  chan string
	release chan struct{}
}

func (f *fakeContainers) record(s string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, s)
}

func (f *fakeContainers) Watch(on bool) {
	f.record("watch " + strconv.FormatBool(on))
	if on {
		f.send(proto.Containers{Rows: []proto.ContainerRow{{ID: ctID, State: "running"}}})
	}
}

func (f *fakeContainers) WatchLog(m proto.ContainerLogWatch) error {
	f.record("log " + m.ID)
	return nil
}

func (f *fakeContainers) Act(ctx context.Context, m proto.ContainerAction) error {
	f.record(m.Action + " " + m.ID)
	f.acting <- m.Action
	select {
	case <-f.release:
	case <-ctx.Done():
		f.record("action cancelled")
	}
	return nil
}

func (f *fakeContainers) Close() {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.closed = true
}

func (f *fakeContainers) snapshot() ([]string, bool) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]string(nil), f.calls...), f.closed
}

func withFakeContainers(fc *fakeContainers) func(*Config) {
	return func(c *Config) {
		withRun(nil)(c)
		c.NewContainers = func(uid int, send func(proto.GuestControl) bool) Containers {
			fc.uid, fc.send = uid, send
			return fc
		}
	}
}

// startLiveRun configures a run and starts an agent that runs argv.
func startLiveRun(t *testing.T, f *fixture, h *host, argv ...string) {
	t.Helper()
	h.send(runMessage(t, argv...))
	if _, ok := h.next().(proto.Ready); !ok {
		t.Fatal("no ready")
	}
	f.terminal() // the run's output goes somewhere, so its end is reported
	h.send(pipeStart())
	// The worker runs host messages in order, so once this is answered the
	// agent runs and the run is live. Container messages skip the queue.
	contextAnswer(t, h, 100)
}

// contextAnswer sends a contextList and returns the next message, which must
// be its answer: nothing came between.
func contextAnswer(t *testing.T, h *host, request int64) {
	t.Helper()
	h.send(proto.ContextList{Request: request, Entry: "nope"})
	m := h.next()
	if l, ok := m.(proto.ContextListed); !ok || l.Request != request {
		t.Fatalf("got %#v, want the contextListed of %d", m, request)
	}
}

// TestContainerFramesOnlyWhenWatched is the real watcher end to end: a host
// that never sends containerWatch (any host of protocol 9 or older) gets no
// container frame; one that does gets the list; after the run ends none comes.
func TestContainerFramesOnlyWhenWatched(t *testing.T) {
	f := newFixture(t, withRealContainers(fakePodmanDir(t)))
	h := f.connect(true)
	h.hello()
	// Not live yet: configured, the agent not started.
	h.send(proto.ContainerWatch{On: true})
	h.send(runMessage(t, "/bin/sh", "-c", "read x; exit 0"))
	if m, ok := h.next().(proto.Ready); !ok {
		t.Fatalf("got %#v before ready", m)
	}
	f.terminal()
	h.send(pipeStart())
	contextAnswer(t, h, 1)
	time.Sleep(200 * time.Millisecond) // ten reads of the list, were it watched
	contextAnswer(t, h, 2)

	h.send(proto.ContainerWatch{On: true})
	m := h.next()
	c, ok := m.(proto.Containers)
	if !ok || len(c.Rows) != 1 || c.Rows[0].ID != ctID {
		t.Fatalf("got %#v, want the list", m)
	}
	h.send(proto.Signal{Name: "KILL"})
	for {
		m := h.next()
		if _, ok := m.(proto.AgentExited); ok {
			break
		}
		if _, ok := m.(proto.Containers); !ok {
			t.Fatalf("got %#v", m)
		}
	}
	h.send(proto.ContainerWatch{On: true})
	time.Sleep(200 * time.Millisecond)
	contextAnswer(t, h, 5)
}

// TestContainerMessagesAreRoutedAndActionsDoNotBlock: the three host
// messages reach the watcher; a slow action holds neither the control
// channel nor the queue of host messages.
func TestContainerMessagesAreRoutedAndActionsDoNotBlock(t *testing.T) {
	fc := &fakeContainers{acting: make(chan string, 8), release: make(chan struct{})}
	f := newFixture(t, withFakeContainers(fc))
	h := f.connect(true)
	h.hello()
	startLiveRun(t, f, h, "/bin/sh", "-c", "read x; exit 0")
	h.send(proto.ContainerWatch{On: true})
	if _, ok := h.next().(proto.Containers); !ok {
		t.Fatal("no list")
	}
	h.send(proto.ContainerAction{ID: ctID, Action: "remove"})
	select {
	case <-fc.acting:
	case <-time.After(wait):
		t.Fatal("the action did not start")
	}
	// The action blocks; the channel and the queue go on.
	h.send(proto.ContainerLogWatch{ID: ctID, On: true})
	contextAnswer(t, h, 3)
	h.send(proto.ContainerWatch{On: true})
	if _, ok := h.next().(proto.Containers); !ok {
		t.Fatal("no list while an action runs")
	}
	calls, _ := fc.snapshot()
	want := []string{"watch true", "remove " + ctID, "log " + ctID, "watch true"}
	if len(calls) != len(want) {
		t.Fatalf("calls %v", calls)
	}
	for i := range want {
		if calls[i] != want[i] {
			t.Fatalf("calls %v, want %v", calls, want)
		}
	}
	if fc.uid != os.Getuid() {
		t.Fatalf("watcher for uid %d", fc.uid)
	}
	close(fc.release)
}

// TestContainerWatcherStopsWhenTheRunEnds: at agentExited the watcher is
// closed, an action under way is cancelled and waited for, and nothing more
// is sent or routed.
func TestContainerWatcherStopsWhenTheRunEnds(t *testing.T) {
	fc := &fakeContainers{acting: make(chan string, 8), release: make(chan struct{})}
	f := newFixture(t, withFakeContainers(fc))
	h := f.connect(true)
	h.hello()
	startLiveRun(t, f, h, "/bin/sh", "-c", "read x; exit 0")
	h.send(proto.ContainerWatch{On: true})
	if _, ok := h.next().(proto.Containers); !ok {
		t.Fatal("no list")
	}
	h.send(proto.ContainerAction{ID: ctID, Action: "stop"})
	<-fc.acting
	h.send(proto.Signal{Name: "KILL"})
	if m, ok := h.next().(proto.AgentExited); !ok {
		t.Fatalf("got %#v, want agentExited", m)
	}
	calls, closed := fc.snapshot()
	if !closed || calls[len(calls)-1] != "action cancelled" {
		t.Fatalf("closed %v, calls %v", closed, calls)
	}
	if fc.send(proto.Containers{Rows: []proto.ContainerRow{}}) {
		t.Fatal("a container frame was taken after the run ended")
	}
	h.send(proto.ContainerWatch{On: true})
	h.send(proto.ContainerAction{ID: ctID, Action: "start"})
	contextAnswer(t, h, 4)
	if after, _ := fc.snapshot(); len(after) != len(calls) {
		t.Fatalf("routed after the run ended: %v", after[len(calls):])
	}
}

// TestContainerFramesWaitForTheHost: with ContainerHeldMax answers kept, a
// container frame is not taken, so it can never push out agentExited.
func TestContainerFramesWaitForTheHost(t *testing.T) {
	a := &Agent{containersLive: true}
	for i := range ContainerHeldMax {
		a.answers = append(a.answers, heldAnswer{number: int64(i + 1)})
	}
	if a.sendContainerFrame(proto.Containers{Rows: []proto.ContainerRow{}}) {
		t.Fatal("taken with ContainerHeldMax answers kept")
	}
	a.answers = a.answers[1:]
	if !a.sendContainerFrame(proto.Containers{Rows: []proto.ContainerRow{}}) {
		t.Fatal("not taken below ContainerHeldMax")
	}
	if ContainerHeldMax+1+run.ContainerLogWatches >= HeldLimit {
		t.Fatal("container frames could reach HeldLimit")
	}
}

// TestContainerFramesNeverPassTheKeptLimit is review SF-2: many senders at
// once (the list, the logs, a watch started again) keep at most
// ContainerHeldMax answers in all.
func TestContainerFramesNeverPassTheKeptLimit(t *testing.T) {
	for range 20 {
		a := &Agent{containersLive: true}
		start := make(chan struct{})
		var wg sync.WaitGroup
		for range 64 {
			wg.Add(1)
			go func() {
				defer wg.Done()
				<-start
				a.sendContainerFrame(proto.Containers{Rows: []proto.ContainerRow{}})
			}()
		}
		close(start)
		wg.Wait()
		if n := len(a.answers); n > ContainerHeldMax {
			t.Fatalf("%d answers kept, more than %d", n, ContainerHeldMax)
		}
	}
}
