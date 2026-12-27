package keeper

import (
	"context"
	"crypto/tls"
	"errors"
	"net"
	"net/netip"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// prober stands in for the probe pod.
type prober struct {
	own    tls.Certificate
	keeper string
	pin    link.Pin
	node   string // the kubelet of the node. Nobody connects to it here
	tried  func() []string
	quiet  atomic.Bool
	open   atomic.Bool // the own node answers
}

func listen(t *testing.T) net.Listener {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	return ln
}

// testWalls gives walls of a cluster whose rule holds, and the probe for them. The report comes far more often
// than it must, so that a busy Mac is no silence.
func testWalls(t *testing.T) (WallsConfig, *prober) {
	t.Helper()
	keeperCert, keeperPin, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	own, pin, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	reports := listen(t)
	p := &prober{own: own, keeper: reports.Addr().String(), pin: keeperPin, node: "192.0.2.10:10250"}
	return WallsConfig{
		Listen: []string{"127.0.0.1:0"}, Canary: "127.0.0.1:0", Others: []Target{seen(listen(t).Addr().String())}, Nodes: []Target{seen(p.node)},
		Reports: reports, Probe: pin, Identity: keeperCert, Every: 20 * time.Second,
	}, p
}

func seen(address string) Target {
	return Target{Name: "a test", Address: address, Confirmed: time.Now()}
}

func (p *prober) report() Report {
	r := Report{Tried: append(p.tried(), p.node), Node: p.node}
	if p.open.Load() {
		r.Reached = []string{p.node}
	}
	return r
}

func (p *prober) serve(ctx context.Context) {
	for ctx.Err() == nil {
		if !p.quiet.Load() {
			_ = p.report().Send(ctx, p.keeper, p.own, p.pin)
		}
		select {
		case <-time.After(200 * time.Millisecond):
		case <-ctx.Done():
		}
	}
}

func newTestWalls(t *testing.T) (*Walls, *prober) {
	t.Helper()
	c, p := testWalls(t)
	w, err := NewWalls(c)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(w.Close)
	p.tried = w.Addresses
	return w, p
}

func TestWallsNeedWhatProvesThem(t *testing.T) {
	t.Parallel()
	for name, change := range map[string]func(*WallsConfig){
		"no listener":          func(c *WallsConfig) { c.Listen = nil },
		"every address":        func(c *WallsConfig) { c.Listen = []string{"0.0.0.0:0"} },
		"no host":              func(c *WallsConfig) { c.Listen = []string{":0"} },
		"a name":               func(c *WallsConfig) { c.Listen = []string{"localhost:0"} },
		"nothing elsewhere":    func(c *WallsConfig) { c.Others = nil },
		"a name elsewhere":     func(c *WallsConfig) { c.Others = []Target{seen("example.com:1")} },
		"no port elsewhere":    func(c *WallsConfig) { c.Others = []Target{seen("127.0.0.1:0")} },
		"no name of a target":  func(c *WallsConfig) { c.Others[0].Name = "" },
		"nobody confirmed it":  func(c *WallsConfig) { c.Others[0].Confirmed = time.Time{} },
		"confirmed long ago":   func(c *WallsConfig) { c.Others[0].Confirmed = time.Now().Add(-wallFresh - time.Minute) },
		"confirmed later":      func(c *WallsConfig) { c.Others[0].Confirmed = time.Now().Add(wallSkew + time.Minute) },
		"a node seen long ago": func(c *WallsConfig) { c.Nodes[0].Confirmed = time.Now().Add(-wallFresh - time.Minute) },
		"no way for reports":   func(c *WallsConfig) { c.Reports = nil },
		"no key of the probe":  func(c *WallsConfig) { c.Probe = link.Pin{} },
		"no time for a report": func(c *WallsConfig) { c.Every = 0 },
	} {
		c, _ := testWalls(t)
		change(&c)
		if w, err := NewWalls(c); !errors.Is(err, ErrWall) {
			t.Errorf("%s: %v", name, err)
			if w != nil {
				w.Close()
			}
		}
	}
}

func TestAVisitSaysWhoCameAndWhere(t *testing.T) {
	t.Parallel()
	w, _ := newTestWalls(t)
	address := netip.MustParseAddrPort(w.Addresses()[0])
	Probe(context.Background(), []string{address.String()}, time.Second)
	select {
	case <-w.Broken():
	case <-time.After(time.Minute):
		t.Fatal("the wall holds")
	}
	v := w.fall.visit()
	if v == nil || v.From != "127.0.0.1" || v.Port != int(address.Port()) || v.AfterMS < 0 || v.Reports != 0 {
		t.Errorf("%+v", v)
	}
	if v := (Fall{Why: cameThrough, Listener: "10.0.0.1:1", Visitor: "10.0.0.2:2"}).visit(); v != nil {
		t.Errorf("a report that came through is no visit: %+v", v)
	}
}

// The canary answers and a visit there is no fall, unlike one at a wall. It is not among what the machine must try.
func TestTheCanaryIsNotWatched(t *testing.T) {
	t.Parallel()
	w, _ := newTestWalls(t)
	if w.Canary() == "" || slices.Contains(w.Addresses(), w.Canary()) || link.CanaryClosed(context.Background(), w.Canary()) {
		t.Fatalf("the canary %q", w.Canary())
	}
	if err := w.alive(context.Background()); err != nil {
		t.Error(err)
	}
	if w.end() {
		t.Error("a visit at the canary broke the walls")
	}
}

// A canary that is gone would read as a rule that is there.
func TestACanaryThatIsGoneIsAFall(t *testing.T) {
	t.Parallel()
	w, _ := newTestWalls(t)
	_ = w.canary.Close()
	select {
	case <-w.Broken():
	case <-time.After(time.Minute):
		t.Fatal("the walls hold")
	}
	if err := w.alive(context.Background()); !errors.Is(err, ErrWall) {
		t.Error(err)
	}
}

// The canary is looked at before the start only, and waits as long as the walls do. A keeper that answers late during the
// run is no fall.
func TestTheCanaryIsLookedAtBeforeTheStartOnly(t *testing.T) {
	t.Parallel()
	serve := func(after time.Duration, answer bool) string {
		ln := listen(t)
		go func() {
			for {
				c, err := ln.Accept()
				if err != nil {
					return
				}
				time.Sleep(after)
				if answer {
					_, _ = c.Write([]byte{link.CanaryByte})
				}
				_ = c.Close()
			}
		}()
		return ln.Addr().String()
	}
	w, p := newTestWalls(t)
	w.canaryAt = serve(2*time.Second, true)
	if err := w.canaryAnswers(context.Background()); err != nil {
		t.Errorf("a slow canary: %v", err)
	}
	w.canaryAt = serve(0, false)
	if err := w.canaryAnswers(context.Background()); !errors.Is(err, ErrWall) {
		t.Errorf("a mute canary: %v", err)
	}
	if err := w.alive(context.Background()); err != nil {
		t.Errorf("the look during the run reads the canary: %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go p.serve(ctx)
	if err := w.proven(ctx); !errors.Is(err, ErrWall) {
		t.Errorf("proven with a mute canary: %v", err)
	}
}

// Only the machine that came through is a late rule. A canary that does not answer its keeper, and a probe that says
// nothing, are walls that nobody can prove.
func TestTheCauseOfAStartThatTheWallsStopped(t *testing.T) {
	t.Parallel()
	w, _ := newTestWalls(t)
	k := &Keeper{walls: w, machine: &machine{}}
	failed := run.Run{Failure: &run.Failure{Code: "start_failed"}}
	short, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()
	silent := w.proven(short)
	ln := listen(t)
	w.canaryAt = ln.Addr().String()
	_ = ln.Close()
	for name, c := range map[string]struct {
		err  error
		want string
	}{
		"the probe never reported":   {silent, run.CauseWall},
		"the canary does not answer": {w.canaryAnswers(context.Background()), run.CauseWall},
		"the machine came through":   {w.reached([]string{"10.0.0.1:443"}), run.CauseRuleLate},
	} {
		if got := k.Cause(failed, c.err); got != c.want {
			t.Errorf("%s: %q: %v", name, got, c.err)
		}
	}
}

// Only a report with the key of the probe, on everything the machine tries, is worth anything.
func TestOnlyAWholeReportOfTheProbeCounts(t *testing.T) {
	t.Parallel()
	w, p := newTestWalls(t)
	stranger, _, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	good := p.report()
	for name, c := range map[string]struct {
		own tls.Certificate
		r   Report
	}{
		"another key":           {stranger, good},
		"an address is missing": {p.own, Report{Tried: good.Tried[1:], Node: p.node}},
		"the node is not tried": {p.own, Report{Tried: w.Addresses(), Node: p.node}},
		"no node":               {p.own, Report{Tried: good.Tried}},
	} {
		if c.r.Send(context.Background(), p.keeper, c.own, p.pin) == nil {
			t.Errorf("%s: the report was taken", name)
		}
	}
	w.mu.Lock()
	last := w.last
	w.mu.Unlock()
	if !last.IsZero() {
		t.Error("a bad report counts")
	}
	if err := good.Send(context.Background(), p.keeper, p.own, p.pin); err != nil {
		t.Fatal(err)
	}
	other := w.cfg.Others[0].Address
	good.Reached = []string{p.node, other}
	if err := good.Send(context.Background(), p.keeper, p.own, p.pin); !errors.Is(err, ErrWall) {
		t.Fatal(err)
	}
	select {
	case <-w.Broken():
		if w.fall.Listener != other || w.fall.Visitor == "" {
			t.Errorf("%+v", w.fall)
		}
	case <-time.After(time.Minute):
		t.Fatal("the probe came through and nobody is told")
	}
}

// A lost listener is told by itself. Nobody has to look at it first.
func TestALostListenerIsToldAtOnce(t *testing.T) {
	t.Parallel()
	for name, which := range map[string]func(*Walls) net.Listener{
		"a wall":      func(w *Walls) net.Listener { return w.listeners[0] },
		"the reports": func(w *Walls) net.Listener { return w.cfg.Reports },
	} {
		w, _ := newTestWalls(t)
		_ = which(w).Close()
		select {
		case <-w.Broken():
		case <-time.After(time.Minute):
			t.Errorf("%s: nobody is told", name)
		}
	}
}

// The machine's own node may answer: the run starts, its record says so, and it never gets root.
func TestTheOwnNodeAnswers(t *testing.T) {
	t.Parallel()
	const open = "Wall 3 does not cover the machine's own node."
	for name, c := range map[string]struct {
		change func(*Config)
		begin  func(*bench)
		text   string // what the record says, and why there is no root
	}{
		"it is closed":            {nil, nil, ""},
		"the probe reaches it":    {nil, func(b *bench) { b.p.open.Store(true) }, open},
		"the machine reaches it":  {nil, nil, open},
		"nobody saw it listen":    {func(c *Config) { c.Walls.Nodes = nil }, nil, "It is not known whether wall 3 covers the machine's own node."},
		"it opens during the run": {nil, nil, open},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			node := make(chan string, 1)
			g := &guest{onStart: stays}
			if name == "the machine reaches it" {
				g.onConfig = func(g *guest, _ link.Configure) { g.configured.Reached = []string{<-node} }
			}
			b := newBench(t, request, g, c.change)
			node <- b.p.node
			if c.begin != nil {
				c.begin(b)
			}
			b.until(run.Running)
			if name == "it opens during the run" {
				b.p.open.Store(true)
				eventually(t, "the news of the node", func() bool { return b.k.walls.ownNode().State == run.NodeOpen })
			}
			var e *run.Error
			if err := b.k.Driver().GrantRoot(); !errors.As(err, &e) || (e.Details["wall"] == "node") != (c.text != "") || !strings.Contains(e.Message, c.text) {
				t.Errorf("root: %v", err)
			}
			if name == "nobody saw it listen" {
				b.p.open.Store(true)
				eventually(t, "the second record", func() bool {
					return strings.Contains(b.core.text(), open)
				})
			}
			records := b.core.text
			if c.text == "" {
				if strings.Contains(records(), "own node") {
					t.Error("the record says that the node is open")
				}
				return
			}
			eventually(t, "the record of the node", func() bool { return strings.Contains(records(), c.text) })
		})
	}
}

// The API server of a cluster with one node is on the machine's own node, also behind the address of its service.
// On any other node, or on more than the one, it still ends the run.
func TestATargetOnTheOwnNode(t *testing.T) {
	t.Parallel()
	const service = "10.43.0.1:443"
	for name, c := range map[string]struct {
		address   string
		endpoints []string
		fell      bool
	}{
		"on the node itself":        {"192.0.2.10:6443", nil, false},
		"a service there":           {service, []string{"192.0.2.10:6443"}, false},
		"on another node":           {"192.0.2.11:6443", nil, true},
		"a service on another node": {service, []string{"192.0.2.11:6443"}, true},
		"a service on two nodes":    {service, []string{"192.0.2.10:6443", "192.0.2.11:6443"}, true},
		"a service nobody knows":    {service, nil, true},
	} {
		conf, p := testWalls(t)
		target := seen(c.address)
		target.Name, target.Endpoints = "api-server", c.endpoints
		conf.Others = append(conf.Others, target)
		w, err := NewWalls(conf)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(w.Close)
		const node = "192.0.2.10:10250"
		r := Report{Tried: append(w.Addresses(), node), Reached: []string{c.address}, Node: node}
		if err := r.Send(context.Background(), p.keeper, p.own, p.pin); errors.Is(err, ErrWall) != c.fell || err != nil && !c.fell {
			t.Errorf("%s: the probe hears %v", name, err)
		}
		if err := w.reached(r.Reached); !c.fell && err != nil || c.fell && !errors.Is(err, ErrWall) {
			t.Errorf("%s: the machine hears %v", name, err)
		}
		if text := w.ownNode().Text(); !c.fell && !strings.Contains(text, "own node. The machine reaches there: api-server.") {
			t.Errorf("%s: the record says %q", name, text)
		}
	}
}

// Every other address that answers the machine refuses the start, also when only the machine says so.
func TestTheMachineReachesSomethingElse(t *testing.T) {
	t.Parallel()
	g := &guest{onStart: stays, onConfig: func(g *guest, c link.Configure) { g.configured.Reached = c.Probes[1:] }}
	b := newBench(t, request, g, nil)
	b.over()
	if b.run.State != run.Failed || g.start != nil || !errors.Is(b.err, ErrWall) {
		t.Errorf("the run is %s: %v", b.run.State, b.err)
	}
}

func TestAProbeThatIsSilent(t *testing.T) {
	t.Parallel()
	t.Run("before the start", func(t *testing.T) {
		t.Parallel()
		g := &guest{onStart: stays}
		b := newBench(t, request, g, func(c *Config) { c.Limits.Prepare = 6 * time.Second })
		b.p.quiet.Store(true)
		b.over()
		if b.run.State != run.Failed || g.start != nil {
			t.Errorf("the run is %s: %v", b.run.State, b.err)
		}
	})
	t.Run("during the run", func(t *testing.T) {
		t.Parallel()
		b := newBench(t, request, &guest{onStart: stays}, func(c *Config) { c.Walls.Every = 2 * time.Second })
		b.until(run.Running)
		b.p.quiet.Store(true)
		b.ends(run.Interrupted, run.EndKeeperLost)
		if !errors.Is(b.err, ErrWall) {
			t.Error(b.err)
		}
	})
}

// The log says which wall fell and who came, before the end of the run.
func TestAFallenWallIsRecorded(t *testing.T) {
	t.Parallel()
	b := newBench(t, request, &guest{onStart: stays}, nil)
	b.until(run.Running)
	address := b.k.walls.Addresses()[0]
	Probe(context.Background(), []string{address}, time.Second)
	b.ends(run.Interrupted, run.EndKeeperLost)
	text := b.core.text()
	alert, end := strings.Index(text, `"Kind":"alert"`), strings.Index(text, `"marker":"end"`)
	if alert < 0 || end < alert || !strings.Contains(text, `"listener":"`+address+`"`) || !strings.Contains(text, `"visitor":"127.0.0.1:`) {
		t.Errorf("alert at %d, end at %d:\n%s", alert, end, text)
	}
	if v := b.k.Visit(); v == nil || v.From != "127.0.0.1" || v.Reports < 1 {
		t.Errorf("who came: %+v", v)
	}
	target := b.cfg.Walls.Others[0]
	confirmed := `{"address":"` + target.Address + `","confirmedAt":"` + target.Confirmed.UTC().Format(time.RFC3339) + `","name":"a test"}`
	if at := strings.Index(text, confirmed); at < 0 || at > strings.Index(text, `"step":"opened"`) {
		t.Errorf("the start does not say %s:\n%s", confirmed, text)
	}
	if err := b.k.LogFault(); err != nil {
		t.Error(err) // the fault of the wall is not one of the log
	}
}
