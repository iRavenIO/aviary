package agent

import (
	"context"
	"net"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/agent/agenttest"
	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// fakeBrowser records what the agent asks of the browser.
type fakeBrowser struct {
	mu      sync.Mutex
	hosts   int
	stops   int
	allowed func() bool
	served  chan struct{}
}

func (b *fakeBrowser) ServeHost(_ context.Context, c net.Conn) {
	b.mu.Lock()
	b.hosts++
	b.mu.Unlock()
	_ = c.Close()
}

func (b *fakeBrowser) ServeAgent(ctx context.Context, l net.Listener, allowed func() bool) error {
	b.mu.Lock()
	b.allowed = allowed
	b.mu.Unlock()
	close(b.served)
	<-ctx.Done()
	return l.Close()
}

func (b *fakeBrowser) Stop() {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.stops++
}

func (b *fakeBrowser) counts() (hosts, stops int, allowed func() bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.hosts, b.stops, b.allowed
}

func withBrowser(fb *fakeBrowser) func(*Config) {
	return func(c *Config) {
		c.Browser = fb
		c.BrowserListen = func() (net.Listener, error) { return agenttest.NewListener(9222), nil }
	}
}

// Negative: before configureRun the browser port is closed at once, the
// agent endpoint refuses, and the browser is never asked to serve.
func TestBrowserPortRefusedWithoutRun(t *testing.T) {
	fb := &fakeBrowser{served: make(chan struct{})}
	f := newFixture(t, func(c *Config) {
		withRun(nil)(c)
		withBrowser(fb)(c)
	})
	select {
	case <-fb.served:
	case <-time.After(wait):
		t.Fatal("the agent endpoint was not served")
	}
	endedBeforeAnyByte(t, f.dial(proto.PortBrowser, agenttest.HostCID))
	hosts, _, allowed := fb.counts()
	if hosts != 0 || allowed() {
		t.Fatalf("hosts %d, allowed %v before the run", hosts, allowed())
	}

	h := f.connect(true)
	h.hello()
	h.send(runMessage(t, "/bin/true"))
	if _, ok := h.next().(proto.Ready); !ok {
		t.Fatal("no ready")
	}
	if !allowed() {
		t.Fatal("the agent endpoint is refused in a run")
	}
	// The guest closes a connection before it frees the port for the next.
	f.portFree(proto.PortBrowser)
	c := f.dial(proto.PortBrowser, agenttest.HostCID)
	endedBeforeAnyByte(t, c) // the fake closes it after counting
	if hosts, _, _ := fb.counts(); hosts != 1 {
		t.Fatalf("%d host connections served", hosts)
	}
}

// Negative: a build VM has no browser either.
func TestBrowserPortRefusedInBuildVM(t *testing.T) {
	fb := &fakeBrowser{served: make(chan struct{})}
	f := newFixture(t, withBrowser(fb))
	endedBeforeAnyByte(t, f.dial(proto.PortBrowser, agenttest.HostCID))
	<-fb.served
	if hosts, _, allowed := fb.counts(); hosts != 0 || allowed() {
		t.Fatal("a build VM served the browser")
	}
}

func (f *fixture) portFree(port uint32) {
	f.t.Helper()
	deadline := time.Now().Add(wait)
	for {
		f.agent.mu.Lock()
		taken := f.agent.slots[port]
		f.agent.mu.Unlock()
		if !taken {
			return
		}
		if time.Now().After(deadline) {
			f.t.Fatalf("port %d stays taken", port)
		}
		time.Sleep(time.Millisecond)
	}
}
