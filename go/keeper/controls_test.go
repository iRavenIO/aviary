package keeper

import (
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// typist is an agent at a terminal that keeps what was typed and says what the test wants about its mode.
type typist struct {
	mu      sync.Mutex
	got     string
	reports *link.Stream
}

func (p *typist) start(g *guest, s link.Start) {
	g.open(link.OutputChannel, s.ID)
	in := g.open(link.InputChannel, s.ID)
	p.mu.Lock()
	p.reports = g.open(link.ReportsChannel, "")
	p.mu.Unlock()
	go func() {
		b := make([]byte, 1024)
		for {
			n, err := in.Read(b)
			p.mu.Lock()
			p.got += string(b[:n])
			p.mu.Unlock()
			if err != nil {
				return
			}
		}
	}()
	g.send(link.Started{ID: s.ID})
}

func (p *typist) typed() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.got
}

func (p *typist) tell(t *testing.T, mode string) {
	t.Helper()
	p.mu.Lock()
	defer p.mu.Unlock()
	if err := link.WriteMessage(p.reports, link.Mode{Mode: mode}); err != nil {
		t.Fatal(err)
	}
}

func TestAPersonUsesTheControlsOfAnAgent(t *testing.T) {
	t.Parallel()
	change, core, _ := withCalls(t)
	who := &typist{}
	body := strings.Replace(agentBody("claude-code", "terminal", `{"run.agent.model":"opus"}`, ""), `"life":"task"`, `"life":"session"`, 1)
	b := newBench(t, body, &guest{onStart: who.start}, func(c *Config) {
		withAgents(c)
		change(c)
		c.ClusterPolicy = document("house", "allow: {run.agent.model: [opus, haiku]}\n")
	})
	b.until(run.Running)
	use := func(control, value string) string {
		t.Helper()
		_, got := core.call(&bob, "POST", theRun+"controls", "", `{"control":"`+control+`","value":"`+value+`"}`)
		if e, ok := got["error"].(map[string]any); ok {
			return e["code"].(string) + " " + e["message"].(string)
		}
		return ""
	}
	refused := func(what, control, value, want string) {
		t.Helper()
		if got := use(control, value); !strings.Contains(got, want) {
			t.Errorf("%s: %q, want %q", what, got, want)
		}
	}
	refused("no such control", "colour", "red", "not_offered")
	refused("no such mode", "mode", "wild", "not_offered")
	refused("a mode of another start", "mode", "bypassPermissions", "skipPermissions")
	refused("no mode yet", "mode", "plan", "has not told its mode")
	refused("a model outside the policy", "model", "sonnet", "policy_refused")
	refused("a line in a value", "model", `opus\r!rm`, "not_offered")
	refused("no such effort", "effort", "endless", "not_offered")
	if who.typed() != "" {
		t.Fatalf("a refused control typed %q", who.typed())
	}

	who.tell(t, "default")
	eventually(t, "the mode", func() bool { return b.k.store.modeNow() == "default" })
	if got := use("mode", "plan"); got != "" {
		t.Fatal(got)
	}
	eventually(t, "two presses", func() bool { return who.typed() == "\x1b[Z\x1b[Z" })
	refused("a second change before the agent's word", "mode", "acceptEdits", "not confirmed")
	who.tell(t, "plan")
	eventually(t, "the new mode", func() bool { return b.k.store.modeNow() == "plan" })
	if got := use("mode", "default") + use("model", "haiku") + use("effort", "high"); got != "" {
		t.Fatal(got)
	}
	const all = "\x1b[Z\x1b[Z\x1b[Z/model haiku\r/effort high\r"
	eventually(t, "the lines", func() bool { return who.typed() == all })

	event := func(kind, origin string, attrs map[string]string) {
		t.Helper()
		e := pod.Event{Ts: 1, Kind: kind, Origin: origin, Status: "ok", Summary: "x"}
		e.Attrs.Strings = attrs
		if err := pod.Send(b.h.ends["proxy"].records, e); err != nil {
			t.Fatal(err)
		}
	}
	event("user", "request", nil)
	eventually(t, "the turn", b.k.controls.busy)
	refused("a turn", "effort", "low", "at work")
	event("context", "response", map[string]string{"stopReason": "end_turn", "side": "title"})
	event("context", "response", map[string]string{"stopReason": "tool_use"})
	time.Sleep(50 * time.Millisecond)
	refused("a turn that only its side request ended", "effort", "low", "at work")
	event("context", "response", map[string]string{"stopReason": "end_turn"})
	eventually(t, "the end of the turn", func() bool { return !b.k.controls.busy() })
	main := b.k.calls.main
	if err := main.give(t.Context(), []byte("half"), false); err != nil {
		t.Fatal(err)
	}
	refused("half a line", "effort", "low", "half written")
	if err := main.give(t.Context(), []byte(" a line\r"), false); err != nil {
		t.Fatal(err)
	}
	refused("a line that was sent", "effort", "low", "at work")
	eventually(t, "the typed line", func() bool { return who.typed() == all+"half a line\r" })
	text := b.core.text()
	for _, want := range []string{`"control":"mode"`, `"control":"model"`, `"control":"effort"`, `"value":"sonnet"`} {
		if !strings.Contains(text, want) {
			t.Errorf("no record with %s", want)
		}
	}
	if strings.Contains(text, `"value":"low"`) {
		t.Error("a control that was not used has a record")
	}
	core.call(&bob, "POST", theRun+"stop", "", "")
	b.over()
}

func TestACommandHasNoControls(t *testing.T) {
	t.Parallel()
	change, core, _ := withCalls(t)
	b := newBench(t, watched, &guest{onStart: sits}, change)
	b.until(run.Running)
	if _, got := core.call(&bob, "POST", theRun+"controls", "", `{"control":"mode","value":"plan"}`); got["error"].(map[string]any)["code"] != "not_offered" {
		t.Error(got)
	}
	core.call(&bob, "POST", theRun+"stop", "", "")
	b.over()
}

func TestWhatChangesALine(t *testing.T) {
	t.Parallel()
	for in, want := range map[string]bool{"a": true, "\x1b[I": false, "\x1b[<0;3;4M\x1b[A": false, "\x1bOA": false, "\x1b[Ax": true, "\x1b[200~x\x1b[201~": true, "\x1bb": true, "\x1b": false, "\x1b[1": false} {
		if changesLine([]byte(in)) != want {
			t.Errorf("%q", in)
		}
	}
}
