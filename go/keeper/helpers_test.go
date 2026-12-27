package keeper

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/run"
)

// stuck is a socket for frames whose other end never reads: a write waits until its deadline passes.
type stuck struct {
	net.Conn
	writing chan struct{}
	once    sync.Once
}

func (s *stuck) Write(b []byte) (int, error) {
	s.once.Do(func() { close(s.writing) })
	return s.Conn.Write(b)
}

func started(t *testing.T, h *helpers) (*gateway, *Walls) {
	t.Helper()
	w, _ := newTestWalls(t)
	g := newGateway(func(context.Context) (*pod.Conns, error) { return &h.conns, nil }, nil, w, func(string, pod.Message) {}, func(Fall) {})
	if err := g.Open(context.Background()); err != nil {
		t.Fatal(err)
	}
	req, _, err := run.ParseRequest([]byte(request))
	if err != nil {
		t.Fatal(err)
	}
	terms, err := settings{most: 60}.Fold(context.Background(), req)
	if err != nil {
		t.Fatal(err)
	}
	if err := g.Start(context.Background(), terms); err != nil {
		t.Fatal(err)
	}
	return g, w
}

// A program that sends and never reads fills the socket to av-netstack. The alarm of a wall, the cut and the end
// do not wait for it.
func TestAFullSocketHoldsNothingUp(t *testing.T) {
	t.Parallel()
	in := func(t *testing.T, what string, done <-chan struct{}) {
		t.Helper()
		select {
		case <-done:
		case <-time.After(5 * time.Second):
			t.Fatalf("%s waits for the socket", what)
		}
	}
	do := func(f func()) <-chan struct{} {
		done := make(chan struct{})
		go func() { defer close(done); f() }()
		return done
	}
	for name, act := range map[string]func(*testing.T, *gateway, *Walls){
		"a wall falls": func(t *testing.T, g *gateway, w *Walls) {
			w.fail(Fall{Why: "a test"})
			in(t, "the alarm", g.Down())
		},
		"a cut": func(t *testing.T, g *gateway, _ *Walls) {
			in(t, "the cut", do(func() { _ = g.Cut(context.Background(), true) }))
		},
		"the end": func(t *testing.T, g *gateway, _ *Walls) {
			in(t, "Close", do(func() { _ = g.Close(context.Background()) }))
		},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			h := newHelpers(t)
			one, other := net.Pipe() // takes nothing unless somebody reads
			t.Cleanup(func() { _ = one.Close(); _ = other.Close() })
			s := &stuck{Conn: one, writing: make(chan struct{})}
			h.conns.Netstack.Frames = s
			g, w := started(t, h)
			wrote := do(func() { _, _ = g.frames.Write(make([]byte, 60)) })
			<-s.writing
			act(t, g, w)
			in(t, "the packet", wrote)
			if g.frames.pass.Load() {
				t.Error("packets still pass")
			}
			in(t, "the rest", do(func() { _ = g.Close(context.Background()) }))
		})
	}
}

// A helper that takes no message holds nobody longer than he wants to wait.
func TestAHelperThatTakesNothing(t *testing.T) {
	t.Parallel()
	h := newHelpers(t)
	g, _ := started(t, h)
	g.talk <- struct{}{} // somebody writes to it and does not come back
	ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()
	if err := g.Cut(ctx, true); !errors.Is(err, context.DeadlineExceeded) {
		t.Errorf("Cut: %v", err)
	}
	if g.frames.pass.Load() {
		t.Error("the packets waited for the helper")
	}
	if err := g.Close(ctx); err == nil {
		t.Error("Close says that all is well")
	}
}

// ordered writes down who got a message first.
type ordered struct {
	net.Conn
	name string
	mu   *sync.Mutex
	to   *[]string
}

func (o ordered) Write(b []byte) (int, error) {
	o.mu.Lock()
	if !slices.Contains(*o.to, o.name) {
		*o.to = append(*o.to, o.name)
	}
	o.mu.Unlock()
	return o.Conn.Write(b)
}

func TestTheHelpersStopFromTheOutside(t *testing.T) {
	t.Parallel()
	h := newHelpers(t)
	g, _ := started(t, h)
	var mu sync.Mutex
	var order []string
	for _, p := range g.all {
		p.conn.Control = ordered{p.conn.Control, p.name, &mu, &order}
	}
	// Each takes its time, so a stop that comes before the outer one has ended shows every time.
	for _, name := range []string{"injector", "proxy", "netstack"} {
		e := h.ends[name]
		e.mu.Lock()
		e.last = func() {
			time.Sleep(50 * time.Millisecond)
			mu.Lock()
			order = append(order, name+" ended")
			mu.Unlock()
		}
		e.mu.Unlock()
	}
	if err := g.Close(context.Background()); err != nil {
		t.Fatal(err)
	}
	mu.Lock()
	defer mu.Unlock()
	if want := []string{"injector", "injector ended", "proxy", "proxy ended", "netstack", "netstack ended"}; !slices.Equal(order, want) {
		t.Errorf("stopped in the order %v, not %v", order, want)
	}
}

// A helper that ends without its last records leaves a gap in the log.
func TestAHelperWithoutItsLastRecordsIsAGap(t *testing.T) {
	t.Parallel()
	h := newHelpers(t)
	g, _ := started(t, h)
	if err := g.Close(context.Background()); err != nil || g.gap() != nil {
		t.Fatal(err, g.gap())
	}
	h = newHelpers(t)
	g, _ = started(t, h)
	_ = h.ends["proxy"].records.Close()
	<-g.Down()
	_ = g.Close(context.Background())
	if err := g.gap(); !errors.Is(err, ErrHelper) {
		t.Errorf("the gap is not told: %v", err)
	}
}

// The proxy and the injector get the same marked rules, the injector the given slot, and nobody a value: there is
// none in the keeper.
func TestTheHelpersGetASecretOfTheRun(t *testing.T) {
	t.Parallel()
	h := newHelpers(t)
	w, _ := newTestWalls(t)
	g := newGateway(func(context.Context) (*pod.Conns, error) { return &h.conns, nil }, nil, w, func(string, pod.Message) {}, func(Fall) {})
	body := withSecrets(`"run.network.allow":["api.example.com","b.example.com"]`, secretJSON("a", "api.example.com", "KEY", `,"format":"Bearer {secret}"`))
	terms, req, err := fold(t, body)
	if err != nil {
		t.Fatal(err)
	}
	g.secrets = req.Secrets
	if err := g.Open(context.Background()); err != nil {
		t.Fatal(err)
	}
	if err := g.Start(context.Background(), terms); err != nil {
		t.Fatal(err)
	}
	if err := g.Close(context.Background()); err != nil {
		t.Fatal(err)
	}
	ph := g.placeholders()["KEY"]
	if ph == "" {
		t.Fatal("no placeholder for the program")
	}
	bodyOf := func(helper, kind string) string {
		e := h.ends[helper]
		e.mu.Lock()
		defer e.mu.Unlock()
		for _, m := range e.got {
			if m.Type == kind {
				b, _ := json.Marshal(m.Body)
				return string(b)
			}
		}
		t.Fatal(helper, "did not get", kind)
		return ""
	}
	start := bodyOf("proxy", "start")
	if start != bodyOf("injector", "start") || !strings.Contains(start, `"credential":"a"`) || strings.Count(start, `"credential"`) != 1 {
		t.Error("the rules of the proxy and the injector:", start)
	}
	if other := bodyOf("netstack", "start"); strings.Contains(other, "credential") {
		t.Error("av-netstack got a marked rule:", other)
	}
	want := `"given":[{"header":"x-api-key","placeholder":"` + ph + `","prefix":"Bearer ","slot":"a"}]`
	if config := bodyOf("injector", "injector-config"); !strings.Contains(config, want) || strings.Contains(config, `"secret"`) {
		t.Error(config)
	}
}
