package keeper

import (
	"bytes"
	"context"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/agentdef"
	"github.com/iRavenIO/aviary/go/run"
)

// The controls of an agent: what a person changes in it while it runs. Aviary types for the person what the definition of the
// agent says, and only when the agent waits for a line and no line is half written, as on a Mac.

const (
	controlMode   = "mode"
	controlModel  = "model"
	controlEffort = "effort"
)

// lineWait is how long a turn that a typed line opened waits for the agent's first request (StandbyClock.tentativeLimit).
const lineWait = 5 * time.Minute

// keyWait parts a line from its Enter: an agent takes what comes at once as pasted text, in which Enter is a new line.
const keyWait = 200 * time.Millisecond

var keyBytes = map[string][]byte{"shift+tab": []byte("\x1b[Z")}

// controls knows whether the agent waits for a person.
type controls struct {
	k     *Keeper
	agent *agent // nil: a plain command

	mu     sync.Mutex
	firm   bool      // the agent asked its model, and has not ended its turn
	line   time.Time // when a line was sent in, zero when its turn is over
	ended  int       // turns that are over
	asked  string    // the mode that was asked for and that the agent has not told yet
	before string    // the mode it was in then
	at     int       // ended, when it was asked for
}

// saw follows the turns of the agent in what av-proxy reports (RecordSink.turnSignal). A side request is no turn.
func (c *controls) saw(m pod.Message) {
	e, ok := m.(pod.Event)
	if !ok || e.Attrs.Strings["side"] != "" || e.Attrs.Ints["side"] != 0 {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	switch {
	case e.Kind == "context" && e.Origin == "response" && e.Attrs.Strings["stopReason"] == "end_turn":
		c.firm, c.line = false, time.Time{}
		c.ended++
	case e.Origin == "request":
		c.firm = true
	}
}

// sent is told of a line that went to the agent.
func (c *controls) sent() {
	c.mu.Lock()
	c.line = time.Now()
	c.mu.Unlock()
}

func (c *controls) busy() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.firm || !c.line.IsZero() && time.Since(c.line) < lineWait
}

func later(why string) error { return &run.Error{Code: run.WrongState, Message: why} }

// set uses one control. It answers when the program has the keys: whether the agent did it is for the agent to show.
func (c *controls) set(ctx context.Context, by run.Actor, in run.Control) (run.Control, error) {
	a, has := c.agent, agentdef.DefinitionControls{}
	if a != nil && a.definition.Controls != nil {
		has = *a.definition.Controls
	}
	none := &run.Error{Code: run.NotOffered, Message: "The program of this run has no such control.", Details: map[string]any{"member": "control", "reason": "the definition of the agent does not name it"}}
	main := c.k.calls.main
	if !main.terminal {
		return in, none
	}
	rules := c.k.rules
	if err := rules.hold(ctx); err != nil {
		return in, err
	}
	defer rules.release()
	if err := rules.running(); err != nil {
		return in, err
	}
	rec := run.Record{Kind: "system", Outcome: outcomeOK, Summary: "Control " + in.Control + ": " + in.Value, Actor: &by,
		Attrs: map[string]any{"note": "control", "control": in.Control, "value": in.Value}}
	blocked := func(err error) error {
		if e := (*run.Error)(nil); asRun(err, &e) && e.Code == run.PolicyRefused {
			rec.Outcome, rec.Summary = outcomeBlocked, "A policy refused the control "+in.Control+": "+in.Value
			_ = c.k.store.Record(ctx, rec) // the refusal stands also without it
		}
		return err
	}
	var keys func() ([][]byte, error)
	switch {
	case in.Control == controlMode && has.Mode != nil:
		keys = func() ([][]byte, error) { return c.presses(*has.Mode, in.Value) }
	case in.Control == controlModel && has.Model != nil:
		keys = lineOf(has.Model.Line, in.Value)
	case in.Control == controlEffort && has.Effort != nil:
		keys = lineOf(has.Effort.Line, in.Value)
	default:
		return in, none
	}
	if in.Control != controlMode { // the same way as at the start: what the agent and the policy take then, they take now
		key, trial := keyAgentModel, a.choices
		if in.Control == controlModel {
			trial.Model = in.Value
		} else {
			key, trial.Effort = keyAgentEffort, in.Value
		}
		if _, err := a.definition.Start(trial); err != nil || in.Value == "" {
			return in, &run.Error{Code: run.NotOffered, Message: "The agent does not take this value.", Details: map[string]any{"member": "value"}}
		}
		if _, _, err := rules.with(map[string]any{key: in.Value}); err != nil {
			return in, blocked(err)
		}
	}
	return in, main.typed(ctx, func() ([][]byte, error) {
		if c.busy() {
			return nil, later("The agent is at work. Try again when it waits for you.")
		}
		out, err := keys()
		if err != nil || len(out) == 0 {
			return nil, err
		}
		if err := c.k.store.Record(ctx, rec); err != nil {
			return nil, errNotRecorded
		}
		if in.Control == controlMode {
			c.mu.Lock()
			c.asked, c.at = in.Value, c.ended
			c.mu.Unlock()
		}
		return out, nil
	})
}

func lineOf(line, value string) func() ([][]byte, error) {
	return func() ([][]byte, error) {
		return [][]byte{[]byte(strings.ReplaceAll(line, "{value}", value)), []byte("\r")}, nil
	}
}

// presses are the keys from the mode that the agent told last to another one. Two changes with no word of the agent between
// them would count from the same mode and end in one that nobody asked for.
func (c *controls) presses(m agentdef.DefinitionControlsMode, to string) ([][]byte, error) {
	if !slices.Contains(m.Values, to) {
		return nil, &run.Error{Code: run.NotOffered, Message: "The agent has no such mode.", Details: map[string]any{"member": "value", "values": m.Values}}
	}
	ring := slices.DeleteFunc(slices.Clone(m.Values), func(v string) bool {
		return slices.Contains(m.WithSkip, v) && !c.agent.choices.SkipPermissions
	})
	if !slices.Contains(ring, to) {
		return nil, later("The agent has this mode only when it starts with run.agent.skipPermissions.")
	}
	now := c.k.store.modeNow()
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.asked != "" && now == c.before && c.ended == c.at {
		return nil, later("The agent has not confirmed the last change of its mode. Try again after its next turn.")
	}
	c.asked, c.before = "", now
	from := slices.Index(ring, now)
	if from < 0 {
		return nil, later("The agent has not told its mode yet. Try again after its first turn.")
	}
	n := (slices.Index(ring, to) - from + len(ring)) % len(ring)
	return slices.Repeat([][]byte{keyBytes[string(m.Key)]}, n), nil
}

// changesLine says whether input can change the line that a person writes. What is only escape sequences (reports of the mouse
// and of the focus, arrows, answers of the terminal) does not; a paste does (TerminalGate.changesInputBox).
func changesLine(b []byte) bool {
	for len(b) > 0 {
		if b[0] != 0x1b {
			return true
		}
		if len(b) == 1 {
			return false
		}
		switch b[1] {
		case '[':
			end := bytes.IndexFunc(b[2:], func(r rune) bool { return r >= 0x40 && r <= 0x7e })
			if end < 0 {
				return false
			}
			if string(b[2:2+end+1]) == "200~" {
				return true
			}
			b = b[2+end+1:]
		case 'O':
			b = b[min(3, len(b)):]
		default: // Option with a key writes a letter
			return true
		}
	}
	return false
}
