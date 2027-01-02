package pod

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"slices"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/link"
)

func (p *pod) wantEnd(good bool) {
	p.t.Helper()
	select {
	case err := <-p.result:
		if (err == nil) != good {
			p.t.Fatalf("the guest ended with: %v", err)
		}
	case <-time.After(patience):
		p.t.Fatal("the guest goes on")
	}
}

func TestARunFromStartToEnd(t *testing.T) {
	p := startPod(t, &fakeMachine{drops: 3}, nil)
	k := p.keeper.greet().configure()
	// The kernel and the boot id are empty where /proc has none.
	kernel, boot := link.ThisKernel()
	if k.hello != (link.Hello{Contract: link.ContractVersion, Version: "test", Kernel: kernel, BootID: boot}) {
		t.Errorf("hello: %+v", k.hello)
	}
	m := shell(link.MainExec, `read a; echo "got $a $B"; echo bad >&2; exit 7`)
	m.Input, m.Env = true, append(m.Env, "B=b")
	k.send(m)
	want[link.Started](k)
	if _, err := io.WriteString(k.stream("input/main"), "hello\n"); err != nil {
		t.Fatal(err)
	}
	if got := want[link.Exited](k); got != (link.Exited{ID: "main", Status: 7}) {
		t.Errorf("exited: %+v", got)
	}
	if out, errOut := k.all("output/main"), k.all("error/main"); out != "got hello b\n" || errOut != "bad\n" {
		t.Errorf("output %q, error %q", out, errOut)
	}
	if m, err := link.ReadMessage(k.stream("reports"), link.ReportsChannel, link.GuestSide); m != (link.Drops{Packets: 3}) {
		t.Errorf("the reports: %+v, %v", m, err)
	}

	// Several at once, an end of the input, and a signal.
	m = shell("x-1", `cat; echo end; exec sleep 100`)
	m.Input = true
	k.send(m)
	want[link.Started](k)
	in := k.stream("input/x-1")
	if _, err := io.WriteString(in, "one"); err != nil {
		t.Fatal(err)
	}
	_ = in.CloseWrite()
	buf := make([]byte, 7)
	if _, err := io.ReadFull(k.stream("output/x-1"), buf); err != nil || string(buf) != "oneend\n" {
		t.Errorf("%q, %v", buf, err)
	}
	k.send(link.Signal{ID: "x-1", Signal: "SIGINT"})
	if got := want[link.Exited](k); got != (link.Exited{ID: "x-1", Signal: int(syscall.SIGINT)}) {
		t.Errorf("exited: %+v", got)
	}
	k.send(link.Signal{ID: "x-1", Signal: "SIGINT"}) // it is over, which is no fault

	k.send(link.Start{ID: "x-2", Argv: []string{"/does/not/exist"}, Dir: "/"})
	if got := want[link.NotStarted](k); got.ID != "x-2" || got.Error == "" {
		t.Errorf("not started: %+v", got)
	}

	k.send(link.Stop{})
	want[link.Stopped](k)
	eventually(t, "the network is off after the last program", func() bool { return !p.machine.dev.plugged() })
	k.send(shell("x-3", "true"))
	if got := want[link.NotStarted](k); got.ID != "x-3" {
		t.Errorf("not started: %+v", got)
	}
	_ = k.link.Close()
	p.wantEnd(true)
}

// The output of a program is never read as a message, whatever it holds.
func TestOutputCannotPoseAsControl(t *testing.T) {
	var forged bytes.Buffer
	for _, m := range []link.Message{link.Exited{ID: "main"}, link.Stopped{}, link.Drops{}} {
		if err := link.WriteMessage(&forged, m); err != nil {
			t.Fatal(err)
		}
	}
	k := startPod(t, &fakeMachine{}, nil).keeper.greet().configure()
	m := shell(link.MainExec, `cat; exit 9`)
	m.Input = true
	k.send(m)
	want[link.Started](k)
	in := k.stream("input/main")
	if _, err := in.Write(forged.Bytes()); err != nil {
		t.Fatal(err)
	}
	_ = in.CloseWrite()
	if got := want[link.Exited](k); got.Status != 9 {
		t.Errorf("the forged message counts: %+v", got)
	}
	if got := k.all("output/main"); got != forged.String() {
		t.Errorf("the output was changed: %q", got)
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	for label := range k.streams {
		if !slices.Contains([]string{"tunnel", "input/main", "output/main", "error/main"}, label) {
			t.Errorf("a stream %q came from it", label)
		}
	}
}

func packet(mark byte) []byte { return bytes.Repeat([]byte{mark}, 60) }

func (k *keeper) packet() byte {
	k.t.Helper()
	got := make(chan byte, 1)
	s := k.stream("tunnel")
	go func() {
		if b, err := link.ReadPacket(s, make([]byte, link.MaxPacket)); err == nil {
			got <- b[0]
		}
	}()
	select {
	case b := <-got:
		return b
	case <-time.After(patience):
		k.t.Fatal("no packet came")
	}
	return 0
}

// No packet of the program leaves while a connection is broken, and none from that time leaves later.
func TestABreakStopsTheNetwork(t *testing.T) {
	for lane, name := range []string{"main", "frames"} {
		t.Run(name, func(t *testing.T) {
			p := startPod(t, &fakeMachine{}, nil)
			k, dev := p.keeper.greet().configure(), p.machine.dev
			k.send(shell(link.MainExec, "exec sleep 100"))
			want[link.Started](k)
			dev.sent <- packet(1)
			if got := k.packet(); got != 1 {
				t.Fatalf("packet %d", got)
			}
			if err := link.WritePacket(k.stream("tunnel"), packet(2)); err != nil {
				t.Fatal(err)
			}
			if got := <-dev.got; !bytes.Equal(got, packet(2)) {
				t.Errorf("the device got %v", got)
			}

			old := k.stream("tunnel")
			k.forget("tunnel")
			p.cut(lane)
			eventually(t, "the device is pulled out", func() bool { return !dev.plugged() })
			for range 50 {
				dev.sent <- packet(3)
			}
			if p.machine.count() != 1 {
				t.Error("a short break ended the program")
			}
			if b, err := io.ReadAll(old); len(b) != 0 || err == nil {
				t.Errorf("%d bytes left after the break, %v", len(b), err)
			}
			p.mend()
			eventually(t, "the device is back", dev.plugged)
			dev.sent <- packet(4)
			if got := k.packet(); got != 4 {
				t.Errorf("packet %d left after the break", got)
			}
		})
	}
}

// A tunnel that ends while the link stands comes back, again and again.
func TestATunnelThatEndsIsOpenedAgain(t *testing.T) {
	p := startPod(t, &fakeMachine{}, nil)
	k, dev := p.keeper.greet().configure(), p.machine.dev
	for i, end := range []func(*link.Stream){
		func(s *link.Stream) { s.Reset(0) },
		func(s *link.Stream) { _ = s.CloseWrite() },
	} {
		old := k.stream("tunnel")
		k.forget("tunnel")
		end(old)
		k.stream("tunnel")
		eventually(t, "the device is back", dev.plugged)
		dev.sent <- packet(byte(i + 1))
		if got := k.packet(); got != byte(i+1) {
			t.Errorf("packet %d", got)
		}
	}
}

func TestTheKeeperMustKeepTheRules(t *testing.T) {
	raw := func(b ...byte) func(*testing.T, *keeper) {
		return func(t *testing.T, k *keeper) {
			if _, err := k.control.Write(b); err != nil {
				t.Error(err)
			}
		}
	}
	open := func(lane link.Lane, class link.Class, label string) func(*testing.T, *keeper) {
		return func(t *testing.T, k *keeper) {
			if _, err := k.link.Open(within(t), lane, class, label); err != nil {
				t.Error(err)
			}
		}
	}
	program := func(k *keeper) {
		m := shell(link.MainExec, "exec sleep 100")
		m.Input = true
		k.send(m)
		want[link.Started](k)
	}
	for name, c := range map[string]struct {
		bare bool // before configure
		do   func(*testing.T, *keeper)
	}{
		"an unknown stream":          {do: open(link.Main, link.Bulk, "shell")},
		"a second control":           {do: open(link.Main, link.Control, "control")},
		"a stream of the guest":      {do: open(link.Main, link.Interactive, "output/main")},
		"a stream beside a tunnel":   {do: open(link.Frames, link.Interactive, "tunnel")},
		"an unknown message":         {do: raw(0, 0, 0, 3, 9, '{', '}')},
		"a message that is too long": {do: raw(0xff, 0xff, 0xff, 0xff, 2)},
		"a start before configure":   {bare: true, do: func(_ *testing.T, k *keeper) { k.send(shell("main", "true")) }},
		"a second configure":         {do: func(_ *testing.T, k *keeper) { k.send(link.Configure{MAC: "02:00:00:00:00:01"}) }},
		"an id twice": {do: func(_ *testing.T, k *keeper) {
			program(k)
			k.send(shell(link.MainExec, "true"))
		}},
		"a signal for nobody": {do: func(_ *testing.T, k *keeper) { k.send(link.Signal{ID: "x", Signal: "SIGINT"}) }},
		"bytes on an output": {do: func(_ *testing.T, k *keeper) {
			program(k)
			_, _ = k.stream("output/main").Write([]byte("x"))
		}},
		"a packet that is too long": {do: func(_ *testing.T, k *keeper) {
			_, _ = k.stream("tunnel").Write(binary.BigEndian.AppendUint16(nil, link.MaxPacket+1))
		}},
		"a packet that is too short": {do: func(_ *testing.T, k *keeper) {
			_, _ = k.stream("tunnel").Write([]byte{0, 1, 0})
		}},
	} {
		t.Run(name, func(t *testing.T) {
			p := startPod(t, &fakeMachine{}, nil)
			k := p.keeper.greet()
			if !c.bare {
				k.configure()
			}
			c.do(t, k)
			k.wantFault()
			eventually(t, "the program ended and the network is off", func() bool {
				return p.machine.count() == 0 && !p.machine.dev.plugged()
			})
		})
	}
}

// With its keeper gone the program ends. Another keeper finds a guest that starts nothing.
func TestALostKeeper(t *testing.T) {
	p := startPod(t, &fakeMachine{}, nil)
	k := p.keeper.greet().configure()
	k.send(shell(link.MainExec, "exec sleep 100"))
	want[link.Started](k)
	p.newKeeper()
	p.cut(0)
	p.cut(1)
	p.mend()
	k = p.keeper.greet()
	if !k.hello.Ended || p.machine.count() != 0 || p.machine.dev.plugged() {
		t.Errorf("hello %+v, %d programs, network %v", k.hello, p.machine.count(), p.machine.dev.plugged())
	}
	k.send(link.Stop{})
	want[link.Stopped](k)
	k.send(link.Configure{MAC: "02:00:00:00:00:01"})
	k.wantFault()

	p.newKeeper()
	k = p.keeper.greet()
	k.send(shell("x-9", "true"))
	k.wantFault()

	p.newKeeper()
	k = p.keeper.greet()
	_ = k.link.Close()
	p.wantEnd(true)
}

func TestTheGuestDoesNotWaitForEver(t *testing.T) {
	for name, shape := range map[string]func(*Config){
		"links": func(c *Config) { c.Links = 2 },
		"time":  func(c *Config) { c.Wait = 50 * time.Millisecond },
	} {
		t.Run(name, func(t *testing.T) {
			dials := 0
			p := startPod(t, &fakeMachine{}, func(c *Config) {
				shape(c)
				first := c.Dial
				c.Dial = func() (*link.Link, error) {
					if dials++; dials > 1 {
						return nil, errors.New("no keeper")
					}
					return first()
				}
			})
			k := p.keeper.greet().configure()
			if _, err := k.link.Open(within(t), link.Main, link.Bulk, "shell"); err != nil {
				t.Fatal(err)
			}
			p.wantEnd(false)
			if name == "links" && dials != 3 {
				t.Errorf("%d links", dials)
			}
		})
	}
}

func TestStopEndsAProgramThatRefuses(t *testing.T) {
	p := startPod(t, &fakeMachine{}, nil)
	k := p.keeper.greet().configure()
	k.send(shell(link.MainExec, `trap "" TERM; echo ready; while :; do sleep 0.1; done`))
	want[link.Started](k)
	if _, err := io.ReadFull(k.stream("output/main"), make([]byte, 6)); err != nil {
		t.Fatal(err)
	}
	k.send(link.Stop{GraceSeconds: 600})
	eventually(t, "it got SIGTERM", func() bool {
		p.machine.mu.Lock()
		defer p.machine.mu.Unlock()
		return slices.Contains(p.machine.sigs, syscall.SIGTERM)
	})
	k.send(link.Stop{}) // a second one with less patience counts
	if got := want[link.Exited](k); got.Signal != int(syscall.SIGKILL) {
		t.Errorf("exited: %+v", got)
	}
	want[link.Stopped](k)
}

// A run stands still: what it has stops, what starts meanwhile waits, and a stop still lets the program end by itself.
func TestTheRunStandsStill(t *testing.T) {
	p := startPod(t, &fakeMachine{}, nil)
	k := p.keeper.greet().configure()
	k.send(shell(link.MainExec, `trap "echo over; exit 7" TERM; echo ready; while :; do sleep 0.05; done`))
	want[link.Started](k)
	out := k.stream("output/main")
	if _, err := io.ReadFull(out, make([]byte, 6)); err != nil {
		t.Fatal(err)
	}
	k.send(link.Halt{On: true})
	k.send(link.Halt{On: true})
	k.send(shell("second", "true"))
	started := make(chan struct{})
	go func() {
		want[link.Started](k)
		close(started)
	}()
	select {
	case <-started:
		t.Fatal("a program started while the run stood still")
	case <-time.After(300 * time.Millisecond):
	}
	k.send(link.Halt{})
	<-started
	if got := want[link.Exited](k); got.ID != "second" {
		t.Fatalf("%+v", got)
	}
	k.send(link.Halt{On: true})
	k.send(link.Stop{GraceSeconds: 60})
	if got := want[link.Exited](k); got.Status != 7 {
		t.Errorf("the program could not end by itself: %+v", got)
	}
	want[link.Stopped](k)
}

func TestStopDoesNotWaitForAStart(t *testing.T) {
	inside := make(chan struct{})
	hang := func(ctx context.Context) error { close(inside); <-ctx.Done(); return ctx.Err() }
	t.Run("start", func(t *testing.T) {
		k := startPod(t, &fakeMachine{startIt: hang}, nil).keeper.greet().configure()
		k.send(shell(link.MainExec, "true"))
		<-inside
		k.send(link.Stop{GraceSeconds: 600})
		want[link.NotStarted](k)
		want[link.Stopped](k)
	})
	inside = make(chan struct{})
	t.Run("configure", func(t *testing.T) {
		k := startPod(t, &fakeMachine{buildIt: hang}, nil).keeper.greet()
		k.send(link.Configure{MAC: "02:00:00:00:00:01"})
		<-inside
		k.send(link.Stop{GraceSeconds: 600})
		if got := want[link.Configured](k); got.Error == "" {
			t.Error("the machine stands")
		}
		want[link.Stopped](k)
	})
}

// The last report has its time and no more, whatever holds it up.
func TestStopDoesNotWaitForAReport(t *testing.T) {
	t.Run("the counter", func(t *testing.T) {
		m := &fakeMachine{dropsIt: func(ctx context.Context) { <-ctx.Done() }}
		k := startPod(t, m, nil).keeper.greet().configure()
		time.Sleep(50 * time.Millisecond) // the report of the ticker is in there now
		k.send(link.Stop{})
		want[link.Stopped](k)
	})
	t.Run("the keeper", func(t *testing.T) {
		m := &fakeMachine{window: 1 << 10}
		k := startPod(t, m, func(c *Config) { c.Report = time.Microsecond }).keeper.greet().configure()
		// Nobody reads the reports, and more come than the window of a stream holds.
		done := make(chan struct{})
		defer close(done)
		go func() {
			for {
				select {
				case <-done:
					return
				default:
					m.mu.Lock()
					m.drops++
					m.mu.Unlock()
				}
			}
		}()
		last, still := uint64(0), 0
		eventually(t, "the reports are full", func() bool {
			n := m.asked.Load()
			if n == last && n > 50 {
				still++
			} else {
				last, still = n, 0
			}
			return still > 20
		})
		k.send(link.Stop{})
		want[link.Stopped](k)
	})
}

func TestTheEndOfThePodEndsTheProgram(t *testing.T) {
	p := startPod(t, &fakeMachine{}, nil)
	k := p.keeper.greet().configure()
	k.send(shell(link.MainExec, "exec sleep 100"))
	want[link.Started](k)
	p.cancel()
	if got := want[link.Exited](k); got.Signal != int(syscall.SIGTERM) {
		t.Errorf("exited: %+v", got)
	}
	want[link.Stopped](k)
	p.wantEnd(true)
}

// The guest tells what answered and leaves it to the keeper. Nothing of the program is there until its start.
func TestAProbeThatAnswers(t *testing.T) {
	m := &fakeMachine{reached: []string{"10.0.0.1:10250"}}
	k := startPod(t, m, nil).keeper.greet()
	k.send(link.Configure{MAC: "02:00:00:00:00:01", Probes: []string{"10.0.0.1:10250", "10.0.0.2:443"}})
	if got := want[link.Configured](k); !slices.Equal(got.Reached, m.reached) || got.Error != "" {
		t.Errorf("configured: %+v", got)
	}
	time.Sleep(100 * time.Millisecond) // a program that started by itself would be here by now
	if n := m.started.Load(); n != 0 {
		t.Fatalf("%d programs were started without the keeper", n)
	}
	k.send(shell(link.MainExec, "true"))
	want[link.Started](k)
}

// The rule of the pod comes late, on a made clock. The guest tries no probe before the canary is closed, and gives up
// after CanaryWait.
func TestALateRuleOfTheNetwork(t *testing.T) {
	for name, late := range map[string]time.Duration{"at once": 0, "1 s": time.Second, "5 s": 5 * time.Second, "31 s": 31 * time.Second} {
		t.Run(name, func(t *testing.T) {
			var passed atomic.Int64
			m := &fakeMachine{closed: func() bool { return time.Duration(passed.Load()) >= late }}
			k := startPod(t, m, func(c *Config) {
				c.Settle = link.Pace{
					Now:   func() time.Time { return time.Unix(0, passed.Load()) },
					Sleep: func(_ context.Context, d time.Duration) { passed.Add(int64(d)) },
				}
			}).keeper.greet()
			k.send(link.Configure{MAC: "02:00:00:00:00:01", Canary: "10.0.0.3:7446", Probes: []string{"10.0.0.3:7444"}})
			got := want[link.Configured](k)
			if late <= link.CanaryWait {
				if got.RuleLate || got.Error != "" || m.probed.Load() != 1 || time.Duration(passed.Load()) < late {
					t.Errorf("configured: %+v, %d probes", got, m.probed.Load())
				}
				return
			}
			if !got.RuleLate || got.Error == "" || m.probed.Load() != 0 {
				t.Errorf("configured: %+v, %d probes", got, m.probed.Load())
			}
			k.send(shell(link.MainExec, "true"))
			k.wantFault()
			if m.started.Load() != 0 || m.dev.plugged() {
				t.Error("something was started")
			}
		})
	}
}

// The canary is closed at once, and an address away from the keeper still answers: the rule is not there yet. One that
// answers for good, as on the pod's own node can, is no late rule: the tries are made and the keeper judges them.
func TestAWayThatStaysOpenAfterTheCanary(t *testing.T) {
	const keeper, away = "10.0.0.3:7444", "10.0.0.9:443"
	for name, open := range map[string]time.Duration{"for five seconds": 5 * time.Second, "for good": time.Hour} {
		t.Run(name, func(t *testing.T) {
			var passed, lastAsked atomic.Int64
			m := &fakeMachine{answering: func(all []string) []string {
				if slices.Contains(all, keeper) {
					return nil // the tries of the whole list
				}
				lastAsked.Store(passed.Load())
				if time.Duration(passed.Load()) < open {
					return all
				}
				return []string{}
			}}
			if open == time.Hour {
				m.reached = []string{away}
			}
			k := startPod(t, m, func(c *Config) {
				c.Settle = link.Pace{
					Now:   func() time.Time { return time.Unix(0, passed.Load()) },
					Sleep: func(_ context.Context, d time.Duration) { passed.Add(int64(d)) },
				}
			}).keeper.greet()
			k.send(link.Configure{MAC: "02:00:00:00:00:01", Canary: "10.0.0.3:7446", Probes: []string{keeper, away}})
			got := want[link.Configured](k)
			if got.RuleLate || got.Error != "" || m.probed.Load() != 1 || !slices.Equal(got.Reached, m.reached) {
				t.Errorf("configured: %+v, %d probes", got, m.probed.Load())
			}
			if at := time.Duration(lastAsked.Load()); at < min(open, link.CanaryWait) {
				t.Errorf("it gave up after %s", at)
			}
		})
	}
}

// Without its network and filter the guest starts nothing, even if the keeper wants to.
func TestAMachineThatCannotBeBuilt(t *testing.T) {
	for name, m := range map[string]*fakeMachine{
		"a build":                       {buildIt: func(context.Context) error { return errors.New("no filter") }},
		"a build, and a probe answered": {reached: []string{"10.0.0.1:443"}, buildIt: func(context.Context) error { return errors.New("no filter") }},
	} {
		t.Run(name, func(t *testing.T) {
			k := startPod(t, m, nil).keeper.greet()
			k.send(link.Configure{MAC: "02:00:00:00:00:01", Probes: []string{"10.0.0.1:443"}})
			if got := want[link.Configured](k); !slices.Equal(got.Reached, m.reached) || got.Error == "" {
				t.Errorf("configured: %+v", got)
			}
			k.send(shell(link.MainExec, "true"))
			k.wantFault()
			if m.dev.plugged() {
				t.Error("the network is on")
			}
		})
	}
}

// A process that is left behind keeps the output open. The stream ends all the same.
func TestOutputEndsWithTheProgram(t *testing.T) {
	k := startPod(t, &fakeMachine{}, nil).keeper.greet().configure()
	k.send(shell(link.MainExec, `sleep 60 & printf %100000s x`))
	want[link.Started](k)
	want[link.Exited](k)
	if got := k.all("output/main"); len(got) != 100000 || !strings.HasSuffix(got, "x") {
		t.Errorf("%d bytes", len(got))
	}
	k.all("error/main")
}

// What the program wrote arrives in full, also when the keeper reads it long after the limit.
func TestALateReaderGetsAllOutput(t *testing.T) {
	before := allOutput
	allOutput = 300 * time.Millisecond
	t.Cleanup(func() { allOutput = before }) // after the guest of the test has ended
	k := startPod(t, &fakeMachine{}, nil).keeper.greet().configure()
	// A window on each side of the stream, what the guest holds, and a little that stays in the pipe. A pipe of a Mac under
	// load can be small, and the program must be able to end.
	const size = 2*256<<10 + 32<<10 + 2<<10
	k.send(shell(link.MainExec, fmt.Sprintf(`printf %%%ds x`, size)))
	want[link.Started](k)
	want[link.Exited](k)
	time.Sleep(3 * allOutput)
	if got := k.all("output/main"); len(got) != size || !strings.HasSuffix(got, "x") {
		t.Errorf("%d bytes of %d", len(got), size)
	}
}

// One that is left behind and writes for ever does not hold its place for ever, however slowly it is read.
func TestOutputAfterTheEndHasALimit(t *testing.T) {
	for name, c := range map[string]struct {
		time  time.Duration
		bytes int
		pause time.Duration
	}{
		"by time":       {300 * time.Millisecond, 1 << 40, 0},
		"by bytes":      {time.Hour, 2 << 20, 0},
		"a slow reader": {time.Hour, 2 << 20, 10 * time.Millisecond},
	} {
		t.Run(name, func(t *testing.T) {
			wasTime, wasBytes := allOutput, allBytes
			allOutput, allBytes = c.time, c.bytes
			t.Cleanup(func() { allOutput, allBytes = wasTime, wasBytes })
			k := startPod(t, &fakeMachine{}, nil).keeper.greet().configure()
			k.send(shell(link.MainExec, `yes &`))
			want[link.Started](k)
			want[link.Exited](k)
			s := k.stream("output/main")
			_ = s.CloseWrite()
			over := make(chan error, 1)
			go func() {
				buf := make([]byte, 32<<10)
				for {
					if _, err := s.Read(buf); err != nil {
						over <- err
						return
					}
					time.Sleep(c.pause)
				}
			}()
			select {
			case err := <-over:
				if !errors.Is(err, io.EOF) {
					t.Error(err)
				}
			case <-time.After(patience):
				t.Error("the output goes on")
			}
		})
	}
}

func TestWhatComesBeforeTheProgramRuns(t *testing.T) {
	proc := &fakeProcess{resized: make(chan link.Size, 1)}
	p := &program{}
	p.resize(link.Size{Columns: 1, Rows: 1})
	p.resize(link.Size{Columns: 9, Rows: 9})
	p.runs(proc)
	if got := <-proc.resized; got.Columns != 9 {
		t.Errorf("the size is %+v", got)
	}
}

// The guest tells what the hook of an agent says, and listens only for an agent with files of root.
func TestTheModeOfTheAgent(t *testing.T) {
	m := &fakeMachine{}
	k := startPod(t, m, nil).keeper.greet().configure()
	start := shell(link.MainExec, `cat`)
	start.Input, start.Form, start.Files = true, "{}", []link.RootFile{{Path: "/etc/agent/settings.json", Text: "{}"}}
	k.send(start)
	want[link.Started](k)
	m.mu.Lock()
	says := m.says
	m.mu.Unlock()
	if says == nil {
		t.Fatal("nobody listens to the hook")
	}
	says("plan")
	if got, err := link.ReadMessage(k.stream("reports"), link.ReportsChannel, link.GuestSide); err != nil || got != (link.Mode{Mode: "plan"}) {
		t.Errorf("the reports: %+v, %v", got, err)
	}
	_ = k.stream("input/main").CloseWrite()
	want[link.Exited](k)

	quiet := &fakeMachine{}
	k = startPod(t, quiet, nil).keeper.greet().configure()
	k.send(shell(link.MainExec, `exit 0`))
	want[link.Started](k)
	want[link.Exited](k)
	quiet.mu.Lock()
	defer quiet.mu.Unlock()
	if quiet.says != nil {
		t.Error("the guest listens for a command")
	}
}
