package keeper

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// asKeeper is a real core as one keeper of the run meets it.
type asKeeper struct {
	c   *core.Core
	who intake.Keeper
}

func (a asKeeper) Hello(ctx context.Context, h intake.Hello) (intake.Welcome, error) {
	return a.c.Hello(ctx, a.who, h)
}
func (a asKeeper) Send(ctx context.Context, b intake.Batch) (intake.Taken, error) {
	return a.c.Take(ctx, a.who, b)
}
func (a asKeeper) PutFile(ctx context.Context, kind, name string, content io.Reader) (intake.File, error) {
	return a.c.PutFile(ctx, a.who, kind, name, content)
}
func (a asKeeper) Files(ctx context.Context) ([]intake.File, error) { return a.c.Files(ctx, a.who) }
func (a asKeeper) OpenFile(context.Context, string, string) (io.ReadCloser, error) {
	return nil, errors.New("there is no state")
}

func (a asKeeper) OpenUpload(context.Context, string, int64, string) (io.ReadCloser, error) {
	return nil, io.EOF
}
func (a asKeeper) SignKeys(ctx context.Context, r intake.KeyRequest) ([]byte, error) {
	return a.c.SignKeys(ctx, a.who, r)
}
func (a asKeeper) DropUpload(context.Context, string, int64, string) error { return io.EOF }

func realCore(t *testing.T) func(number int64) asKeeper {
	t.Helper()
	out := t.TempDir()
	keys, err := core.MakeFileKeys(out)
	if err != nil {
		t.Fatal(err)
	}
	c, err := core.Open(context.Background(), core.Options{
		Dir: filepath.Join(t.TempDir(), "volume"), Keys: keys, StoreKey: keys, Marks: core.FileMarks(filepath.Join(out, "mark")),
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = c.Close() })
	return func(number int64) asKeeper {
		return asKeeper{c, intake.Keeper{Run: "run_01ARYZ6S410000000000000000", Number: number}}
	}
}

// A keeper dies in the middle of a run. The next one ends the run in the real core, and the first one is heard no
// more. A second try of the next one changes nothing.
func TestTheNextKeeperEndsTheRun(t *testing.T) {
	t.Parallel()
	of := realCore(t)
	b := newBench(t, request, &guest{onStart: stays}, func(c *Config) { c.Core = of(1) })
	b.until(run.Running)
	eventually(t, "the start at the core", func() bool { acked, _, _, _ := b.k.store.spool.state(); return acked > 0 })
	next, key, pin := laterConfig(t)
	next.Core = of(2)
	waiting(t, next, key, pin, &guest{hello: link.Hello{Ended: true}, files: func(_ *guest, m link.Message, s *link.Stream) {
		if m, ok := m.(link.Result); !ok {
			tellFiles(s, []link.Entry{aFile("out", "1")}, "1")
		} else if m.Form == link.PatchForm {
			tellFiles(s, []link.Entry{aFile(link.PatchName, "a patch")}, "a patch")
		} else {
			tellFiles(s, []link.Entry{aFile("new", "one")}, "one")
		}
	}})
	r, err := Succeed(context.Background(), next)
	if err != nil || r.State != run.Interrupted || r.End.Reason != run.EndKeeperLost {
		t.Fatalf("%+v %v", r, err)
	}
	there, err := of(2).Files(context.Background())
	if err != nil || !slices.ContainsFunc(there, func(f intake.File) bool { return f.Name == "outputs" }) || !slices.ContainsFunc(there, func(f intake.File) bool { return f.Name == ResultFile }) {
		t.Errorf("the files at the core: %+v %v", there, err)
	}
	_ = b.k.store.Record(context.Background(), run.Record{Kind: "system"}) // the first one is alive after all, and says something
	b.over()
	if b.k.Refusal() != intake.CodeOldKeeper || b.run.State == run.Completed {
		t.Errorf("the old keeper goes on: %q, %s", b.k.Refusal(), b.run.State)
	}
	if b.g.stops == 0 {
		t.Error("the old keeper did not end its program")
	}
	if w, err := of(3).Hello(context.Background(), intake.Hello{Spool: "0123456789abcdef0123456789abcdef"}); err != nil || w.State != intake.RunEnded {
		t.Errorf("the run is %q for the core: %v", w.State, err)
	}
}

func TestTheNextKeeperOfARunThatDidNotStart(t *testing.T) {
	t.Parallel()
	for state, want := range map[string]string{intake.RunNew: intake.ItemInterrupt, intake.RunLive: intake.ItemLoss + intake.ItemEnd, intake.RunEnded: ""} {
		c := &standCore{state: state}
		tries := 0
		c.batch = func(intake.Batch) error {
			if tries++; tries == 1 {
				return &intake.Fault{Code: intake.CodeUnavailable}
			}
			return nil
		}
		if _, err := Succeed(context.Background(), Config{Number: 2, Core: c}); err != nil {
			t.Errorf("%s: %v", state, err)
		}
		got := ""
		for _, i := range c.items {
			got += i.Kind
		}
		if got != want {
			t.Errorf("%s: %q", state, got)
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	if _, err := Succeed(ctx, Config{Number: 2, Core: &standCore{fault: &intake.Fault{Code: intake.CodeBusy}}}); !errors.Is(err, context.DeadlineExceeded) {
		t.Errorf("a core that is busy: %v", err)
	}
	if _, err := Succeed(context.Background(), Config{Number: 2, Core: &standCore{fault: &intake.Fault{Code: intake.CodeOldKeeper}}}); err == nil {
		t.Error("the core refused it, and nobody hears of it")
	}
}

// waiting is a guest that lost its keeper and has files, or whatever hello makes of it.
func waiting(t *testing.T, cfg Config, key tls.Certificate, keeper link.Pin, g *guest) {
	t.Helper()
	g.t, g.hello.Contract = t, link.ContractVersion
	var err error
	g.link, err = link.Guest(link.Config{Identity: key, Peer: keeper}, func(ctx context.Context) (net.Conn, error) {
		return new(net.Dialer).DialContext(ctx, "tcp", cfg.Listener.Addr().String())
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = g.link.Close() })
	go g.serve(t.Context())
}

func laterConfig(t *testing.T) (Config, tls.Certificate, link.Pin) {
	t.Helper()
	req, _, err := run.ParseRequest([]byte(strings.TrimSuffix(request, "}") + `,"results":{"changes":true,"outputs":["/w/out"]}}`))
	if err != nil {
		t.Fatal(err)
	}
	mine, minePin, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	guests, guestPin, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	return Config{
		Number: 2, Request: req, Run: run.Run{ID: "run_01ARYZ6S410000000000000000", CreatedBy: asker}, Identity: mine, Guest: guestPin, Listener: ln,
		Core: &standCore{state: intake.RunLive}, Dir: t.TempDir() + "/run", VolumeBytes: 1 << 30, Limits: run.DefaultLimits(), Resume: time.Second, TakeOver: 20 * time.Second,
	}, guests, minePin
}

// The files of a run outlive its keeper, as long as the machine does. What is missing is in the end of the run.
func TestTheNextKeeperTakesTheFiles(t *testing.T) {
	t.Parallel()
	files := func(broken bool) func(*guest, link.Message, *link.Stream) {
		return func(g *guest, m link.Message, s *link.Stream) {
			g.mu.Lock()
			if g.stops != 1 {
				t.Error("the files were asked for before the program was surely over")
			}
			g.mu.Unlock()
			switch m := m.(type) {
			case link.Result:
				if m.Form == link.PatchForm {
					tellFiles(s, []link.Entry{aFile(link.PatchName, "a patch")}, "a patch")
				} else if broken {
					tell(s, link.Failed{Code: link.FailedNotFound, Error: "no base"})
				} else {
					tellFiles(s, []link.Entry{aFile("new", "one")}, "one")
				}
			case link.Get:
				tellFiles(s, []link.Entry{aFile("out", "1")}, "1")
			}
		}
	}
	const lost = "Run ended: its keeper was lost"
	for name, c := range map[string]struct {
		guest       *guest
		change      func(*Config)
		order, says string
	}{
		"the machine waits": {&guest{hello: link.Hello{Ended: true}, files: files(false)}, nil, "patch changes outputs result.json", lost},
		"a part is missing": {&guest{hello: link.Hello{Ended: true}, files: files(true)}, nil, "patch outputs result.json", lost + ". Not collected: changes"},
		"another machine":   {&guest{files: files(false)}, nil, "result.json", lost + ". Not collected: patch, changes, outputs"},
		"no machine":        {nil, func(c *Config) { c.TakeOver = 100 * time.Millisecond }, "result.json", lost + ". Not collected: patch, changes, outputs"},
		"there is a checkpoint": {nil, func(c *Config) {
			c.TakeOver = 100 * time.Millisecond
			c.Core.(*standCore).files = map[string][]byte{"result/checkpoint/2027-01-02T03:04:05.678Z": {}}
		}, "result.json", lost + ". Not collected: patch, changes, outputs. The changes of 2027-01-02T03:04:05Z are kept"},
		"it was collected":      {nil, func(c *Config) { c.Core.(*standCore).files = map[string][]byte{"result/result.json": {}} }, "", lost},
		"nothing was asked for": {nil, func(c *Config) { c.Request.Results = nil }, "", lost},
		"a part is too large":   {&guest{hello: link.Hello{Ended: true}, files: files(false)}, func(c *Config) { c.Limits.ResultBytes = 7 }, "patch result.json", lost + ". Not collected: changes, outputs"},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			cfg, key, pin := laterConfig(t)
			if c.change != nil {
				c.change(&cfg)
			}
			if c.guest != nil {
				waiting(t, cfg, key, pin, c.guest)
			}
			r, err := Succeed(context.Background(), cfg)
			if err != nil || r.End.Reason != run.EndKeeperLost {
				t.Fatalf("%+v %v", r, err)
			}
			at := cfg.Core.(*standCore)
			if got := strings.Join(at.order, " "); got != c.order {
				t.Errorf("the files %q", got)
			}
			if len(at.items) != 2 || at.items[0].Loss == nil || at.items[0].Loss.What != "batch" || at.items[1].End.Summary != c.says || at.items[1].End.State != "interrupted" {
				t.Errorf("%+v", at.items)
			}
			if b := at.files["result/result.json"]; len(b) > 0 {
				var res run.Result
				if err := json.Unmarshal(b, &res); err != nil || res.Complete || len(res.Parts) != len(at.order)-1 {
					t.Errorf("%s %v", b, err)
				}
			}
			if left, _ := os.ReadDir(cfg.Dir); len(left) > 0 {
				t.Errorf("something is left: %v", left)
			}
			if c.guest != nil && c.guest.start != nil {
				t.Error("a program was started")
			}
		})
	}
}

// The same with a guest that has another key than the operator said: it is not heard.
func TestAStrangerGivesTheNextKeeperNothing(t *testing.T) {
	t.Parallel()
	cfg, _, pin := laterConfig(t)
	cfg.TakeOver = 2 * time.Second
	other, _, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	g := &guest{hello: link.Hello{Ended: true}, files: func(*guest, link.Message, *link.Stream) { t.Error("a stranger was asked for files") }}
	waiting(t, cfg, other, pin, g)
	if _, err := Succeed(context.Background(), cfg); err != nil {
		t.Fatal(err)
	}
	if got := cfg.Core.(*standCore).order; !slices.Equal(got, []string{ResultFile}) {
		t.Error(got)
	}
}

// No program starts a second time.
func TestALaterKeeperDrivesNothing(t *testing.T) {
	t.Parallel()
	req, _, err := run.ParseRequest([]byte(request))
	if err != nil {
		t.Fatal(err)
	}
	if k, err := New(Config{Request: req, Number: 2}); err == nil {
		k.Close()
		t.Error("it began")
	}
	if _, err := Succeed(context.Background(), Config{Number: 1, Core: &standCore{}}); err == nil {
		t.Error("the first keeper ended a run that it did not drive")
	}
}

// The machine and the probe go away when a run is over. That is no fall of a wall, and nothing stands after the end.
func TestNothingStandsAfterTheEnd(t *testing.T) {
	t.Parallel()
	b := newBench(t, request, &guest{onStart: func(g *guest, _ link.Start) { g.run("", "", 0) }}, nil)
	b.over()
	b.k.walls.fail(Fall{Why: "a test"})
	b.k.store.fallen(Fall{Why: "a test"})
	if err := b.k.store.Record(context.Background(), run.Record{Kind: "system"}); err == nil {
		t.Error("a record after the end was taken")
	}
	time.Sleep(100 * time.Millisecond)
	if _, last, _, _ := b.k.store.spool.state(); last != int64(len(b.core.items)) {
		t.Errorf("%d records are in the spool", last)
	}
	if w := b.core.words(); w[len(w)-3:] != "end" {
		t.Error(w)
	}
	select {
	case <-b.k.walls.Broken():
		t.Error("the wall fell after the end")
	default:
	}
}

type endedCore struct {
	*standCore
	how, why string
}

func (c endedCore) Hello(ctx context.Context, h intake.Hello) (intake.Welcome, error) {
	w, err := c.standCore.Hello(ctx, h)
	w.EndState, w.EndReason = c.how, c.why
	return w, err
}

// A run whose keeper wrote the end and died with the message keeps its end.
func TestTheEndThatTheCoreHas(t *testing.T) {
	t.Parallel()
	for why, c := range map[string]struct {
		how string
		no  run.Code
	}{"exited": {"completed", ""}, "time_limit": {"interrupted", ""}, "machine_lost": {"failed", "machine_lost"}, "not_started": {"failed", "start_failed"}} {
		r, err := Succeed(context.Background(), Config{Number: 2, Core: endedCore{&standCore{state: intake.RunEnded}, c.how, why}})
		if err != nil || string(r.State) != c.how || string(r.End.Reason) != why || run.ReportOf(r, true, "").Failure != c.no {
			t.Errorf("%s: %+v %+v %v", why, r, r.End, err)
		}
	}
}
