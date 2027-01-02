package keeper

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/netip"
	"regexp"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

func TestARunFromEndToEnd(t *testing.T) {
	t.Parallel()
	g := &guest{probe: false, onStart: func(g *guest, _ link.Start) { g.run("hello", strings.Repeat("e", 2000), 3) }}
	b := newBench(t, request, g, nil)
	b.ends(run.Completed, run.EndExited)
	if b.err != nil || *b.run.End.ExitStatus != 3 {
		t.Errorf("%+v %v", b.run.End, b.err)
	}
	if g.config.MAC != testMAC || !strings.Contains(g.config.CertificateAuthority, "BEGIN CERTIFICATE") || len(g.config.Probes) != 2 {
		t.Errorf("the machine got %+v", g.config)
	}
	if g.start.Dir != DefaultDir || g.start.Input || g.start.Terminal != nil {
		t.Errorf("the start was %+v", g.start)
	}
	for name, want := range map[string]string{
		"injector": "injector-config block-ranges start stop", "proxy": "start stop", "netstack": "start stop",
	} {
		if got := b.h.ends[name].kinds(); got != want {
			t.Errorf("%s got %q, not %q", name, got, want)
		}
	}
	if b.file("stdout") != "hello" || len(b.file("stderr")) != 2000 {
		t.Error("the output is not kept")
	}
	// The whole order of the log: the last words of the helpers stand before the end marker.
	order := strings.Fields(b.core.words())
	for _, l := range b.core.records() {
		if l.Attrs["step"] == "closed" && l.Attrs["stderrBytes"] != 2000.0 {
			t.Errorf("the closing counts %v", l.Attrs)
		}
	}
	if got := strings.Join(order, " "); got != "start targets opened system injector proxy netstack closed end" {
		t.Errorf("the log has the order %s", got)
	}
	if err := b.k.LogFault(); err != nil || string(b.core.files["result/result.json"]) != b.file("result.json") {
		t.Errorf("the core does not have all: %v", err)
	}
	if !strings.Contains(b.file("result.json"), `"complete":true`) {
		t.Error(b.file("result.json"))
	}
}

func TestStopReachesTheMachine(t *testing.T) {
	t.Parallel()
	b := newBench(t, request, &guest{onStart: stays}, nil)
	b.until(run.Running)
	b.k.Driver().Stop(context.Background(), run.Actor{Kind: "person", ID: "ann", VouchedBy: "cluster"})
	b.ends(run.Interrupted, run.EndStopped)
	if b.g.stops != 1 || b.run.End.Signal != "SIGTERM" || *b.run.End.ExitStatus != 143 {
		t.Errorf("%d stops, %+v", b.g.stops, b.run.End)
	}
	if b.err != nil {
		t.Error(b.err)
	}
}

func TestTheKeeperIsToldToGo(t *testing.T) {
	t.Parallel()
	b := newBench(t, request, &guest{onStart: stays}, nil)
	b.until(run.Running)
	b.cancel()
	b.ends(run.Interrupted, run.EndKeeperLost)
	if b.g.stops != 1 {
		t.Error("the program was not ended")
	}
}

// A helper that dies, or says what it may not, ends the run, and no packet passes any more.
func TestAHelperIsLost(t *testing.T) {
	t.Parallel()
	send := func(h *helpers, name string, m pod.Message) {
		if err := pod.Send(h.ends[name].records, m); err != nil {
			t.Error(err)
		}
	}
	for name, hurt := range map[string]func(*helpers){
		"netstack dies": func(h *helpers) { _ = h.ends["netstack"].records.Close() },
		"proxy dies":    func(h *helpers) { _ = h.ends["proxy"].records.Close() },
		"injector dies": func(h *helpers) { _ = h.ends["injector"].records.Close() },
		"netstack speaks for the proxy": func(h *helpers) {
			send(h, "netstack", pod.Alert{Ts: 1, Kind: "placeholder-misuse", Host: "example.com", Detail: "x"})
		},
		"a second authority": func(h *helpers) {
			send(h, "proxy", pod.CACertificate{Certificate: testCA(t)})
		},
		"a control message as a record": func(h *helpers) { send(h, "proxy", pod.Stop{}) },
		"no message at all":             func(h *helpers) { _, _ = h.ends["injector"].records.Write([]byte{0xff, 0xff, 0xff, 0xff}) },
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			b := newBench(t, request, &guest{onStart: stays}, nil)
			b.until(run.Running)
			hurt(b.h)
			b.ends(run.Interrupted, run.EndKeeperLost)
			if b.g.stops != 1 {
				t.Error("the program was not ended")
			}
			if b.err == nil {
				t.Error("nothing says that a helper was lost")
			}
			if passes(b.k.gateway) {
				t.Error("packets still pass")
			}
		})
	}
}

// The proxy counts, and the run ends when it says that the limit is reached. No other helper can say so.
func TestTheProxyReachesTheLimitOfModelCalls(t *testing.T) {
	t.Parallel()
	for name, why := range map[string]run.EndReason{"proxy": run.EndModelCalls, "netstack": run.EndKeeperLost} {
		b := newBench(t, request, &guest{onStart: stays}, nil)
		b.until(run.Running)
		if err := pod.Send(b.h.ends[name].records, pod.ModelCallLimit{Limit: 3}); err != nil {
			t.Error(err)
		}
		b.ends(run.Interrupted, why)
	}
}

// A ceiling of the run ends it. Another ends a run with nobody there, and leaves a person the time to raise it.
func TestTheModelGatewayRefusesMoreCost(t *testing.T) {
	t.Parallel()
	for of, alone := range map[string]bool{"run": false, "user": true} {
		b := newBench(t, request, &guest{onStart: stays}, nil)
		b.k.gateway.alone = alone
		b.until(run.Running)
		if err := pod.Send(b.h.ends["proxy"].records, pod.ModelGatewayCeiling{Of: of}); err != nil {
			t.Error(err)
		}
		b.ends(run.Interrupted, run.EndModelCeiling)
	}
	w, _ := newTestWalls(t)
	g := newGateway(nil, nil, w, nil, nil)
	if !g.heard(pod.ModelGatewayCeiling{Of: "user"}) {
		t.Error("it is a word of the gateway")
	}
	select {
	case <-g.Ceiling():
		t.Error("the ceiling of a person ended a session")
	default:
	}
}

// The valve closes with the fault itself, not only when the driver has ended the run.
func TestAFaultClosesTheValve(t *testing.T) {
	t.Parallel()
	h := newHelpers(t)
	w, _ := newTestWalls(t)
	g := newGateway(func(context.Context) (*pod.Conns, error) { return &h.conns, nil }, nil, w, func(string, pod.Message) {}, func(Fall) {})
	if err := g.Open(context.Background()); err != nil {
		t.Fatal(err)
	}
	if passes(g) {
		t.Error("packets pass before the start")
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
	if !passes(g) {
		t.Error("no packet passes after the start")
	}
	_ = h.ends["proxy"].records.Close()
	<-g.Down()
	if passes(g) {
		t.Error("packets pass without the proxy")
	}
	if err := g.Cut(context.Background(), false); err == nil || passes(g) {
		t.Errorf("the network was opened again: %v", err)
	}
	if g.Close(context.Background()) == nil {
		t.Error("the end does not say that the proxy was lost")
	}
}

// What the guest program may not do ends the run, in the state in which it does it.
func TestAGuestThatBreaksTheRules(t *testing.T) {
	t.Parallel()
	early := func(m link.Message) func(*guest, link.Configure) {
		return func(g *guest, _ link.Configure) { g.send(m) }
	}
	openEarly := func(ch link.Channel, id string) func(*guest, link.Configure) {
		return func(g *guest, _ link.Configure) { g.open(ch, id) }
	}
	for name, g := range map[string]*guest{
		"another contract":            {hello: link.Hello{Contract: 99}},
		"it had a keeper before":      {hello: link.Hello{Contract: link.ContractVersion, Ended: true}},
		"it is not ready":             {configured: link.Configured{Error: "no tap"}},
		"it reached an address":       {configured: link.Configured{Reached: []string{"10.0.0.1:443"}}},
		"started before a start":      {onConfig: early(link.Started{ID: link.MainExec})},
		"exited before a start":       {onConfig: early(link.Exited{ID: link.MainExec})},
		"stopped before a stop":       {onConfig: early(link.Stopped{})},
		"configured twice":            {onConfig: early(link.Configured{})},
		"a second hello":              {onConfig: early(link.Hello{Contract: link.ContractVersion})},
		"output before a start":       {onConfig: openEarly(link.OutputChannel, link.MainExec)},
		"output of an exec never had": {onConfig: openEarly(link.OutputChannel, "x1")},
		"input nobody asked for":      {onConfig: openEarly(link.InputChannel, link.MainExec)},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			g.onStart = func(*guest, link.Start) { t.Error("a program was started") }
			b := newBench(t, request, g, nil)
			b.over()
			if b.run.State != run.Failed || b.err == nil {
				t.Errorf("the run is %s: %v", b.run.State, b.err)
			}
			if strings.Contains(b.core.text(), `"marker":"start"`) {
				t.Error("the log has a start")
			}
		})
	}

	t.Run("the same stream twice", func(t *testing.T) {
		t.Parallel()
		b := newBench(t, request, &guest{onStart: func(g *guest, s link.Start) { stays(g, s); g.open(link.OutputChannel, link.MainExec) }}, nil)
		b.over()
		if b.run.State != run.Failed {
			t.Errorf("the run is %s", b.run.State)
		}
	})
	t.Run("a packet that is none", func(t *testing.T) {
		t.Parallel()
		b := newBench(t, request, &guest{onStart: func(g *guest, s link.Start) {
			stays(g, s)
			_, _ = g.open(link.TunnelChannel, "").Write([]byte{0, 1, 2})
		}}, nil)
		b.over()
		if b.run.State != run.Failed {
			t.Errorf("the run is %s", b.run.State)
		}
	})
}

// A cluster without the rule: the machine reaches the keeper's listener. The guest lies about it, and the
// keeper still sees it.
func TestWallThreeIsProven(t *testing.T) {
	t.Parallel()
	t.Run("the guest tells", func(t *testing.T) {
		t.Parallel()
		b := newBench(t, request, &guest{probe: true, onStart: stays}, nil)
		b.ends(run.Failed, run.EndNotStarted)
		if got := b.k.Cause(b.run, b.err); b.g.start != nil || got != run.CauseVisitor {
			t.Errorf("a program was started, or the cause is %q", got)
		}
	})
	t.Run("the guest lies", func(t *testing.T) {
		t.Parallel()
		g := &guest{onStart: stays}
		g.onConfig = func(g *guest, c link.Configure) { Probe(context.Background(), c.Probes, time.Second) }
		b := newBench(t, request, g, nil)
		b.over()
		if b.run.State != run.Failed || b.g.start != nil || !errors.Is(b.err, ErrWall) {
			t.Errorf("the run is %s: %v", b.run.State, b.err)
		}
		if got := b.k.Cause(b.run, b.err); got != run.CauseVisitor {
			t.Errorf("the cause is %q", got)
		}
	})
	t.Run("the probe pod comes through during the run", func(t *testing.T) {
		t.Parallel()
		b := newBench(t, request, &guest{onStart: stays}, nil)
		b.until(run.Running)
		Probe(context.Background(), b.k.walls.Addresses(), time.Second)
		b.ends(run.Interrupted, run.EndKeeperLost)
		if got := b.k.Cause(b.run, b.err); got != "" {
			t.Errorf("a run that began has the cause %q", got)
		}
	})
	t.Run("a listener is gone", func(t *testing.T) {
		t.Parallel()
		b := newBench(t, request, &guest{onStart: stays}, nil)
		b.until(run.Running)
		b.k.walls.Close()
		b.ends(run.Interrupted, run.EndKeeperLost)
	})
}

func frame(b byte) []byte {
	f := make([]byte, 60)
	f[0] = b
	return f
}

func TestPacketsPassOnlyWhileTheRunIsNotCutOff(t *testing.T) {
	t.Parallel()
	tunnel := make(chan *link.Stream, 2)
	socket := &counted{}
	// The disk is put below the spool while the sender waits for its first answer, so before it reads any file.
	ready, made, bad := make(chan struct{}), make(chan *Keeper, 1), &atomic.Bool{}
	b := newBench(t, request, &guest{onConfig: func(g *guest, _ link.Configure) {
		s := g.open(link.TunnelChannel, "")
		_ = link.WritePacket(s, frame(1)) // before the start: it must not come through
		// The start waits until the packet has been dropped: afterwards it would pass.
		k := <-made
		for late := time.Now().Add(time.Minute); k.gateway.frames.dropped.Load() == 0 && time.Now().Before(late); {
			time.Sleep(5 * time.Millisecond)
		}
		if k.gateway.frames.dropped.Load() == 0 {
			t.Error("the packet before the start was not dropped")
		}
		tunnel <- s
	}, onStart: stays}, func(c *Config) {
		c.Core = lateHello{c.Core, ready}
		connect := c.Connect
		c.Connect = func(ctx context.Context) (*pod.Conns, error) {
			conns, err := connect(ctx)
			socket.Conn = conns.Netstack.Frames
			conns.Netstack.Frames = socket
			return conns, err
		}
	})
	(&disk{sync: func() error {
		if bad.Load() {
			return errors.New("the disk fails")
		}
		return nil
	}}).under(b.k.store.spool)
	close(ready)
	made <- b.k
	h := b.h
	b.until(run.Running)
	stack, s := h.ends["netstack"].frames, <-tunnel
	buf := make([]byte, 2000)

	there := func(want byte) {
		t.Helper()
		_ = stack.SetReadDeadline(time.Now().Add(time.Minute))
		if n, err := stack.Read(buf); err != nil || n != 60 || buf[0] != want {
			t.Fatalf("av-netstack got %d bytes, %d first, %v; not %d", n, buf[0], err, want)
		}
	}
	back := func(want byte) {
		t.Helper()
		if f, err := link.ReadPacket(s, buf); err != nil || f[0] != want {
			t.Fatalf("the machine got %v, not %d", err, want)
		}
	}
	_ = link.WritePacket(s, frame(2))
	there(2)
	_, _ = stack.Write(frame(3))
	back(3)

	write := func() {
		_ = b.k.store.Record(context.Background(), run.Record{Kind: "system", Outcome: "ok", Summary: "The test writes"})
	}
	bad.Store(true)
	write()
	b.until(run.StateCutOff)
	eventually(t, "the mode that blocks", func() bool { return h.ends["proxy"].kinds() == "start set-mode:blocked" })
	read, dropped := socket.reads.Load(), b.k.gateway.frames.dropped.Load()
	_, _ = stack.Write(frame(4))
	_ = link.WritePacket(s, frame(5))
	// Both must have come to the valve while it was closed.
	eventually(t, "packet 4", func() bool { return socket.reads.Load() > read })
	eventually(t, "packet 5", func() bool { return b.k.gateway.frames.dropped.Load() > dropped+1 })
	_ = stack.SetReadDeadline(time.Now().Add(300 * time.Millisecond))
	if n, err := stack.Read(buf); err == nil {
		t.Errorf("a packet of %d bytes passed while the run was cut off", n)
	}

	bad.Store(false)
	write() // a write that is good says that the disk is back
	b.until(run.Running)
	_ = link.WritePacket(s, frame(6))
	there(6)
	_, _ = stack.Write(frame(7))
	back(7) // and not 4

	// After a break the guest opens a new tunnel, and the news of the old one's end can come later.
	s = b.g.open(link.TunnelChannel, "")
	_ = link.WritePacket(s, frame(8))
	there(8)
	_, _ = stack.Write(frame(9))
	back(9)
}

func TestTheLogHasALimit(t *testing.T) {
	t.Parallel()
	b := newBench(t, request, &guest{onStart: stays}, func(c *Config) { c.LogBytes = 8 << 10 })
	b.until(run.Running)
	free := make(chan struct{})
	b.core.set(func() { b.core.hang = free })
	go func() {
		for i := uint64(1); i < 200; i++ {
			if pod.Send(b.h.ends["proxy"].records, pod.Connection{
				ID: i, StartTs: 1, Protocol: "tcp", Visibility: "blocked", Address: "192.0.2.1", Port: 1, Status: "blocked",
			}) != nil {
				return
			}
		}
	}()
	b.until(run.StateCutOff)
	if r, _ := b.k.Driver().Run(); r.CutOff.Reason != run.CutLogUnavailable {
		t.Errorf("%+v", r.CutOff)
	}
	b.k.Driver().Stop(context.Background(), run.Actor{Kind: "person", ID: "ann", VouchedBy: "cluster"})
	time.AfterFunc(time.Second, func() { close(free) })
	b.ends(run.Interrupted, run.EndStopped)
	if text := b.core.text(); !strings.Contains(text, `"marker":"end"`) || !strings.Contains(text, `"Kind":"loss"`) {
		t.Errorf("the log lacks its end or the loss: %v", b.err)
	}
	if b.k.LogFault() == nil {
		t.Error("a log with a loss is called whole")
	}
}

func TestEnvironment(t *testing.T) {
	t.Parallel()
	content := `{"nonce":"` + strings.Repeat("A", 43) + `=","variables":{"A":"1 2","PATH":"/x"}}`
	body := strings.TrimSuffix(request, "}") + `,"inputs":{"environment":{"bytes":` + jsonNumber(len(content)) + `,"digest":"` + run.DigestOf([]byte(content)) + `"}}}`
	b := newBench(t, body, &guest{onStart: func(g *guest, _ link.Start) { g.run("", "", 0) }}, nil)
	b.until(run.Waiting)
	if _, err := b.k.Driver().PutInput(context.Background(), run.InputEnvironment, 0, []byte(content)); err != nil {
		t.Fatal(err)
	}
	b.ends(run.Completed, run.EndExited)
	if got := strings.Join(b.g.start.Env, ","); got != "A=1 2,GIT_CONFIG_COUNT=1,GIT_CONFIG_KEY_0=safe.directory,GIT_CONFIG_VALUE_0=/workspace,HOME=/home/agent,LANG=C.UTF-8,LOGNAME=agent,PATH=/x,SHELL=/bin/bash,USER=agent" {
		t.Error(got)
	}
	if strings.Contains(b.core.text(), "1 2") {
		t.Error("the environment is in the log")
	}
}

// The program gets the placeholder of a secret, over a variable of the same name that the client sent, and the log
// names the secret.
func TestAProgramGetsThePlaceholderOfASecret(t *testing.T) {
	t.Parallel()
	content := `{"nonce":"` + strings.Repeat("A", 43) + `=","variables":{"KEY":"mine","A":"1"}}`
	body := strings.TrimSuffix(withSecrets(`"run.network.allow":["api.example.com"]`, secretJSON("a", "api.example.com", "KEY", "")), "}") +
		`,"inputs":{"environment":{"bytes":` + jsonNumber(len(content)) + `,"digest":"` + run.DigestOf([]byte(content)) + `"}}}`
	b := newBench(t, body, &guest{onStart: func(g *guest, _ link.Start) { g.run("", "", 0) }}, nil)
	b.until(run.Waiting)
	if _, err := b.k.Driver().PutInput(context.Background(), run.InputEnvironment, 0, []byte(content)); err != nil {
		t.Fatal(err)
	}
	b.ends(run.Completed, run.EndExited)
	env := strings.Join(b.g.start.Env, ",")
	if !regexp.MustCompile(`,KEY=avx_ph_a_[0-9a-f]{32},`).MatchString(env) || strings.Contains(env, "mine") {
		t.Error(env)
	}
	text := b.core.text()
	for _, want := range []string{`"note":"secret"`, `"host":"api.example.com"`, `"variable":"KEY"`, `"secret":"keys"`, `"key":"value"`} {
		if !strings.Contains(text, want) {
			t.Error("the log does not name", want)
		}
	}
}

func jsonNumber(n int) string { b, _ := json.Marshal(n); return string(b) }

func TestNewRefusesWhatItCannotDo(t *testing.T) {
	t.Parallel()
	with := func(m string) string { return strings.TrimSuffix(request, "}") + "," + m + "}" }
	for name, body := range map[string]string{
		"a secret": with(`"secrets":[{"name":"a","use":{"hosts":["example.com"],"header":"x"}}]`),
	} {
		req, _, err := run.ParseRequest([]byte(body))
		if err != nil {
			t.Fatal(name, err)
		}
		if _, err := New(Config{Request: req}); !errors.Is(err, &run.Error{Code: run.NotOffered}) {
			t.Errorf("%s: %v", name, err)
		}
	}
	// Before anybody sends the value of a secret that cannot be carried out.
	sealed, _, err := run.ParseRequest([]byte(withSecrets("", secretJSON("b", "b.example.com", "B", ""), `{"name":"a","use":{"hosts":["example.com"],"header":"x"}}`)))
	if err != nil {
		t.Fatal(err)
	}
	var no *run.Error
	if _, err := New(Config{Request: sealed}); !errors.As(err, &no) || no.Code != run.NotOffered || !strings.Contains(no.Message, "variable") {
		t.Errorf("a sealed secret: %v", err)
	}
	given, _, err := run.ParseRequest([]byte(withSecrets("", secretJSON("b", "b.example.com", "B", ""))))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := New(Config{Request: given}); err == nil || errors.Is(err, &run.Error{Code: run.NotOffered}) {
		t.Errorf("a secret of the cluster: %v", err)
	}
	req, _, _ := run.ParseRequest([]byte(request))
	if _, err := New(Config{Request: req}); err == nil || errors.Is(err, &run.Error{Code: run.NotOffered}) {
		t.Errorf("a keeper that does not know the cluster's ranges: %v", err)
	}
}

func TestFold(t *testing.T) {
	t.Parallel()
	fold := func(set string) (run.Terms, error) {
		r, _, err := run.ParseRequest([]byte(strings.TrimSuffix(request, "}") + `,"settings":{` + set + `}}`))
		if err != nil {
			t.Fatal(set, err)
		}
		return settings{most: 90}.Fold(context.Background(), r)
	}
	for set, code := range map[string]run.Code{
		`"run.maxMinutes":91`:                              run.PolicyRefused,
		`"run.maxMinutes":"5"`:                             run.NotOffered,
		`"run.network.mode":"open"`:                        run.NotOffered,
		`"run.network.allowPrivate":["10.0.0.0/8"]`:        run.NotOffered,
		`"security.terminalFilter":false`:                  run.NotOffered,
		`"run.network.allow":[1]`:                          run.NotOffered,
		`"run.network.allow":"example.com"`:                run.NotOffered,
		`"run.network.allow":["exa mple.com"]`:             run.NotOffered,
		`"run.network.allow":["registry.aviary.internal"]`: run.NotOffered,
	} {
		if _, err := fold(set); !errors.Is(err, &run.Error{Code: code}) {
			t.Errorf("%s: %v", set, err)
		}
	}
	terms, err := fold(`"run.maxMinutes":30,"run.network.allow":["b.example.com","a.example.com","b.example.com"],"run.network.deny":["c.example.com"]`)
	if err != nil || *terms.MaxMinutes != 30 || *terms.MostMinutes != 90 {
		t.Fatalf("%+v %v", terms, err)
	}
	m, err := startMessage(terms)
	if err != nil || m.Mode != pod.ModeAllowlist || len(m.Policy.Rules) != 2 || m.Policy.Rules[0].Host != "a.example.com" || len(m.Policy.Deny) != 1 {
		t.Errorf("%+v %v", m, err)
	}
	terms, err = fold(``)
	if err != nil || *terms.MaxMinutes != 60 {
		t.Errorf("%+v %v", terms, err)
	}
	line, _, err := run.ParseRequest([]byte(lineAsked))
	if err != nil {
		t.Fatal(err)
	}
	if terms, err := (settings{most: 90}).Fold(context.Background(), line); err != nil || *terms.MaxMinutes != 90 {
		t.Errorf("a run with a line: %+v %v", terms, err)
	}
	if m, err := startMessage(terms); err != nil || len(m.Policy.Rules) != 0 || m.Mode != pod.ModeAllowlist {
		t.Errorf("a run that names nothing may reach something: %+v %v", m, err)
	}
	r, _, err := run.ParseRequest([]byte(strings.TrimSuffix(request, "}") + `,"policy":{"document":"x","sha384":"` + run.DigestOf([]byte("x")) + `"}}`))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := (settings{most: 90}).Fold(context.Background(), r); !errors.Is(err, &run.Error{Code: run.PolicyRefused}) {
		t.Errorf("a document that cannot be read was taken: %v", err)
	}
}

func TestBlockMessages(t *testing.T) {
	t.Parallel()
	var in []netip.Prefix
	for _, p := range []string{"fd00::/8", "10.96.0.0/12", "10.42.0.0/16", "192.168.1.7/32", "10.0.0.0/8"} {
		in = append(in, netip.MustParsePrefix(p))
	}
	out := blockMessages(in, nil)
	if len(out) != 1 || out[0].Validate() != nil || out[0].Total != 3 {
		t.Fatalf("%+v", out)
	}
	var got []string
	for _, r := range out[0].Ranges {
		got = append(got, r.From+"-"+r.To)
	}
	if s := strings.Join(got, " "); s != "10.0.0.0-10.255.255.255 192.168.1.7-192.168.1.7 fd00::-fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff" {
		t.Error(s)
	}
}

func TestAFolderHasOneKeeper(t *testing.T) {
	t.Parallel()
	dir := t.TempDir() + "/s"
	s, err := newStore(dir, 1<<20)
	if err != nil {
		t.Fatal(err)
	}
	_ = s.close()
	if _, err := newStore(dir, 1<<20); err == nil {
		t.Error("a second keeper took over the folder")
	}
}

// The machine gets a canary that answers already, so that no answer means that the rule closes it. A machine that says
// that the rule was late starts nothing and ends the run as such. One that skips the wait changes nothing about the
// walls: what it or anybody reaches at them ends the run.
func TestTheWaitOfTheMachineForItsRule(t *testing.T) {
	t.Parallel()
	for name, c := range map[string]struct {
		g     *guest
		cause string
	}{
		"late": {&guest{configured: link.Configured{Error: "late", RuleLate: true}}, run.CauseRuleLate},
		"it does not wait and visits a wall": {&guest{onConfig: func(_ *guest, m link.Configure) {
			Probe(context.Background(), m.Probes[:1], time.Second)
		}}, run.CauseVisitor},
		"it lies about the rule and visits a wall": {&guest{configured: link.Configured{Error: "late", RuleLate: true},
			onConfig: func(_ *guest, m link.Configure) {
				// A visit without a word, held open: the word about the rule comes at once.
				if c, err := net.Dial("tcp", m.Probes[0]); err == nil {
					t.Cleanup(func() { _ = c.Close() })
				}
			}}, run.CauseVisitor},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			answered := make(chan bool, 1)
			g, before := c.g, c.g.onConfig
			g.onConfig = func(g *guest, m link.Configure) {
				answered <- m.Canary != "" && !link.CanaryClosed(context.Background(), m.Canary)
				if before != nil {
					before(g, m)
				}
			}
			g.onStart = func(*guest, link.Start) { t.Error("a program was started") }
			b := newBench(t, request, g, nil)
			b.over()
			if !<-answered {
				t.Error("the canary did not listen when the machine was told of it")
			}
			if got := b.k.Cause(b.run, b.err); got != c.cause || b.run.State != run.Failed {
				t.Errorf("%s: %q: %v", b.run.State, got, b.err)
			}
		})
	}
}
