package keeper

import (
	"bytes"
	"context"
	"errors"
	"io"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// beside is a guest whose main program stays and that does act for every other one.
func beside(act func(g *guest, s link.Start)) *guest {
	return &guest{onStart: func(g *guest, s link.Start) {
		if s.ID == link.MainExec {
			stays(g, s)
			return
		}
		go act(g, s)
	}}
}

// closedOf gives the closing of an exec.
func closedOf(t *testing.T, b *bench, id string) logged {
	t.Helper()
	var found logged
	eventually(t, "the closing of "+id, func() bool {
		for _, l := range b.core.records() {
			if l.Attrs["id"] == id && l.Attrs["step"] == "closed" {
				found = l
				return true
			}
		}
		return false
	})
	return found
}

func TestAnExecIsRecordedWithItsActor(t *testing.T) {
	t.Parallel()
	bob := run.Actor{Kind: "person", ID: "bob", VouchedBy: "cluster"}
	b := newBench(t, request, beside(func(g *guest, s link.Start) {
		in, out, bad := g.open(link.InputChannel, s.ID), g.open(link.OutputChannel, s.ID), g.open(link.ErrorChannel, s.ID)
		g.send(link.Started{ID: s.ID})
		text, _ := io.ReadAll(in)
		_, _ = out.Write(bytes.ToUpper(text))
		_, _ = io.WriteString(bad, "oh")
		_, _ = out.CloseWrite(), bad.CloseWrite()
		g.send(link.Exited{ID: s.ID, Status: 4})
	}), nil)
	b.until(run.Running)
	var out, bad bytes.Buffer
	exit, err := b.k.Exec(context.Background(), bob, Exec{Argv: []string{"tr", "a", "b"}, Dir: "/tmp", Input: strings.NewReader("hello"), Output: &out, Error: &bad})
	if err != nil || exit.Status != 4 || out.String() != "HELLO" || bad.String() != "oh" {
		t.Fatalf("%+v %q %q %v", exit, &out, &bad, err)
	}
	c := closedOf(t, b, "x1")
	if c.Actor != "" || c.Attrs["reason"] != "exited" || c.Attrs["exit"] != 4.0 || !slices.Equal(c.Attrs["fromGuest"].([]any), []any{"exit", "reason"}) ||
		c.Attrs["stdinBytes"] != 5.0 || c.Attrs["stdinDigest"] != run.DigestOf([]byte("hello")) || c.Attrs["stdoutBytes"] != 5.0 || c.Attrs["stderrBytes"] != 2.0 {
		t.Errorf("%+v", c)
	}
	for _, l := range b.core.records() {
		if l.Attrs["id"] == "x1" && l.Attrs["step"] == "opened" && (l.Actor != "person:bob" || len(l.Attrs["argv"].([]any)) != 3 || l.Attrs["cwd"] != "/tmp") {
			t.Errorf("%+v", l)
		}
	}
	b.cancel()
	b.over()
}

// The run ends, is cut off, or the caller goes: the program is killed and the record says who did it.
func TestAnExecThatIsEnded(t *testing.T) {
	t.Parallel()
	bob := run.Actor{Kind: "person", ID: "bob", VouchedBy: "cluster"}
	ann := run.Actor{Kind: "person", ID: "ann", VouchedBy: "cluster"}
	for name, c := range map[string]struct {
		act         func(*bench, context.CancelFunc)
		reason, who string
	}{
		"the caller goes":    {func(_ *bench, leave context.CancelFunc) { leave() }, "stopped", "person:bob"},
		"the run is stopped": {func(b *bench, _ context.CancelFunc) { b.k.Driver().Stop(context.Background(), ann) }, "run-ended", "person:ann"},
		"the run is cut off": {func(b *bench, _ context.CancelFunc) {
			b.core.set(func() { b.core.cut = intake.CutFull })
			_ = b.k.store.Record(context.Background(), run.Record{Kind: "system"})
		}, "stopped", "system:"},
		"the keeper is to end": {func(b *bench, _ context.CancelFunc) { b.cancel() }, "run-ended", "system:"},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			b := newBench(t, request, beside(func(g *guest, s link.Start) { g.send(link.Started{ID: s.ID}) }), nil)
			b.until(run.Running)
			ctx, leave := context.WithCancel(context.Background())
			defer leave()
			done := make(chan error, 1)
			go func() {
				_, err := b.k.Exec(ctx, bob, Exec{Argv: []string{"sleep"}})
				done <- err
			}()
			eventually(t, "the opening", func() bool { return strings.Contains(b.core.text(), `"id":"x1"`) })
			c.act(b, leave)
			if err := <-done; err == nil {
				t.Error("nobody told the caller")
			}
			if l := closedOf(t, b, "x1"); l.Attrs["reason"] != c.reason || l.Actor != c.who || l.Attrs["fromGuest"] != nil {
				t.Errorf("%+v", l)
			}
			if name == "the run is cut off" {
				if _, err := b.k.Exec(ctx, bob, Exec{Argv: []string{"x"}}); err == nil {
					t.Error("a run that is cut off took a program")
				}
			}
			b.cancel()
			b.over()
			words := b.core.words()
			if strings.LastIndex(words, "closed") > strings.Index(words, "end") {
				t.Errorf("a closing after the end: %s", words)
			}
		})
	}
}

// What cannot be recorded does not run.
func TestAnExecWithoutItsRecordDoesNotStart(t *testing.T) {
	t.Parallel()
	started := make(chan struct{}, 1)
	b := newBench(t, request, beside(func(*guest, link.Start) { started <- struct{}{} }), nil)
	b.until(run.Running)
	(&disk{sync: func() error { return errors.New("no") }}).under(b.k.store.spool)
	if _, err := b.k.Exec(context.Background(), asker, Exec{Argv: []string{"x"}}); err == nil {
		t.Error("the caller hears nothing")
	}
	select {
	case <-started:
		t.Error("the program started without a record")
	case <-time.After(200 * time.Millisecond):
	}
}

// A guest that says something about an exec that is not so loses its link.
func TestAGuestThatLiesAboutAnExec(t *testing.T) {
	t.Parallel()
	for name, act := range map[string]func(*guest, link.Start){
		"ends before it began": func(g *guest, s link.Start) { g.send(link.Exited{ID: s.ID}) },
		"starts twice":         func(g *guest, s link.Start) { g.send(link.Started{ID: s.ID}); g.send(link.Started{ID: s.ID}) },
		"ends twice": func(g *guest, s link.Start) {
			g.send(link.Started{ID: s.ID})
			g.send(link.Exited{ID: s.ID})
			g.send(link.Exited{ID: s.ID})
		},
		"another one":   func(g *guest, _ link.Start) { g.send(link.Started{ID: "x9"}) },
		"two outputs":   func(g *guest, s link.Start) { g.open(link.OutputChannel, s.ID); g.open(link.OutputChannel, s.ID) },
		"no such input": func(g *guest, s link.Start) { g.open(link.InputChannel, s.ID); g.open(link.InputChannel, s.ID) },
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			b := newBench(t, request, beside(act), nil)
			b.until(run.Running)
			go func() { _, _ = b.k.Exec(context.Background(), asker, Exec{Argv: []string{"x"}}) }()
			b.over()
			if b.run.State != run.Failed || !errors.Is(b.err, ErrGuest) {
				t.Errorf("the run is %s: %v", b.run.State, b.err)
			}
			if name == "starts twice" {
				if l := closedOf(t, b, "x1"); l.Attrs["reason"] != "lost" || l.Outcome != outcomeError {
					t.Errorf("%+v", l)
				}
			}
		})
	}
}
