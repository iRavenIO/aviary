package browser

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// ConsolePerSecond is the most console messages the proxy forwards to the
// host in one second. Past it they are dropped and one warning says how
// many.
const ConsolePerSecond = 100

// consoleState is the forwarding of the watched tab's console to the host
// b.mu guards it.
type consoleState struct {
	// enabled holds, per session, the domains (Runtime, Log) whose enable
	// worked; one that failed is tried again at the next watch.
	enabled map[string]map[string]bool
	// arming is the session whose Runtime and Log are being enabled for
	// the watch that startWatch is setting up. Chromium replays the
	// messages logged before the enable while b.watch is still empty;
	// they are taken from this session only. startWatch
	// clears it when the watch is set or starts again.
	arming  string
	window  time.Time // start of the current second, zero when none
	count   int       // messages sent in the window
	dropped int       // messages dropped in the window
	timer   Timer     // flushes the dropped count when the window ends
	now     func() time.Time
}

func (c *consoleState) clock() time.Time {
	if c.now != nil {
		return c.now()
	}
	return time.Now()
}

// enableConsole turns Runtime and Log on for the watched page's session,
// each once per session (a second enable would replay the old messages).
// A domain whose enable failed is tried again at the next watch. The
// messages Chromium replays while the enable runs are kept (see arming).
// A failure is logged: the console is not worth stopping the picture for.
func (b *Browser) enableConsole(ctx context.Context, sid string) {
	// Log carries what the browser itself reports (failed
	// loads, policy violations, interventions); Runtime carries only the
	// page's console calls and uncaught exceptions.
	b.mu.Lock()
	var todo []string
	for _, d := range []string{"Runtime", "Log"} {
		if !b.console.enabled[sid][d] {
			todo = append(todo, d)
		}
	}
	if len(todo) > 0 {
		b.console.arming = sid
	}
	b.mu.Unlock()
	for _, d := range todo {
		if _, err := b.call(ctx, d+".enable", map[string]any{}, sid); err != nil {
			b.logf("%s of %s: %v", d, sid, err)
			continue
		}
		b.mu.Lock()
		if b.console.enabled == nil {
			b.console.enabled = map[string]map[string]bool{}
		}
		if b.console.enabled[sid] == nil {
			b.console.enabled[sid] = map[string]bool{}
		}
		b.console.enabled[sid][d] = true
		b.mu.Unlock()
	}
}

// consoleLevels maps a console call's type to the level it is shown at;
// a type not here (clear, endGroup, profile) is not a message.
var consoleLevels = map[string]string{
	"log": "log", "info": "info", "warning": "warning", "error": "error", "debug": "debug",
	"assert": "error", "trace": "log", "dir": "log", "dirxml": "log", "table": "log",
	"count": "log", "timeEnd": "log", "startGroup": "log", "startGroupCollapsed": "log",
}

// logLevels maps a Log entry's level to a console level.
var logLevels = map[string]string{
	"verbose": "debug", "info": "info", "warning": "warning", "error": "error",
}

// remoteObject is the part of a CDP RemoteObject the console text needs.
type remoteObject struct {
	Type                string          `json:"type"`
	Value               json.RawMessage `json:"value"`
	UnserializableValue string          `json:"unserializableValue"`
	Description         string          `json:"description"`
}

// consoleArgText is one argument as text: a string as it is, any other value
// by its description.
func consoleArgText(o remoteObject) string {
	if o.Type == "string" {
		var s string
		if json.Unmarshal(o.Value, &s) == nil {
			return s
		}
	}
	switch {
	case o.Description != "":
		return o.Description
	case o.UnserializableValue != "":
		return o.UnserializableValue
	case len(o.Value) > 0:
		return string(o.Value)
	}
	return o.Type
}

type consoleFrame struct {
	URL        string `json:"url"`
	LineNumber int64  `json:"lineNumber"`
}

// consoleEventLocked forwards a console message, an uncaught exception or a
// browser log entry of the watched page, and nothing of any other session
// While the watch is being set up it takes the replay of the session
// being enabled only.
func (b *Browser) consoleEventLocked(m pipeMessage, s *session) {
	if b.host == nil || m.SessionID == "" {
		return
	}
	watched := b.watch.session != "" && m.SessionID == b.watch.session && s.target == b.watch.target
	replay := b.watch.session == "" && m.SessionID == b.console.arming
	if !watched && !replay {
		return
	}
	var out proto.BrowserConsole
	switch m.Method {
	case "Runtime.consoleAPICalled":
		var p struct {
			Type       string         `json:"type"`
			Args       []remoteObject `json:"args"`
			Timestamp  float64        `json:"timestamp"`
			StackTrace struct {
				CallFrames []consoleFrame `json:"callFrames"`
			} `json:"stackTrace"`
		}
		if json.Unmarshal(m.Params, &p) != nil {
			return
		}
		level, ok := consoleLevels[p.Type]
		if !ok {
			return
		}
		parts := make([]string, len(p.Args))
		for i, a := range p.Args {
			parts[i] = consoleArgText(a)
		}
		out = proto.BrowserConsole{Level: level, Text: strings.Join(parts, " "), TS: int64(p.Timestamp)}
		if len(p.StackTrace.CallFrames) > 0 {
			f := p.StackTrace.CallFrames[0]
			out.URL, out.Line = f.URL, f.LineNumber+1
		}
	case "Runtime.exceptionThrown":
		var p struct {
			Timestamp        float64 `json:"timestamp"`
			ExceptionDetails struct {
				Text       string `json:"text"`
				URL        string `json:"url"`
				LineNumber int64  `json:"lineNumber"`
				Exception  struct {
					Description string `json:"description"`
				} `json:"exception"`
			} `json:"exceptionDetails"`
		}
		if json.Unmarshal(m.Params, &p) != nil {
			return
		}
		d := p.ExceptionDetails
		text := d.Exception.Description
		if text == "" {
			text = d.Text
		}
		out = proto.BrowserConsole{Level: "error", Text: text, URL: d.URL, Line: d.LineNumber + 1, TS: int64(p.Timestamp)}
	case "Log.entryAdded":
		var p struct {
			Entry struct {
				Level      string  `json:"level"`
				Text       string  `json:"text"`
				URL        string  `json:"url"`
				LineNumber *int64  `json:"lineNumber"`
				Timestamp  float64 `json:"timestamp"`
			} `json:"entry"`
		}
		if json.Unmarshal(m.Params, &p) != nil {
			return
		}
		e := p.Entry
		level, ok := logLevels[e.Level]
		if !ok {
			return
		}
		out = proto.BrowserConsole{Level: level, Text: e.Text, URL: e.URL, TS: int64(e.Timestamp)}
		if e.LineNumber != nil {
			out.Line = *e.LineNumber + 1
		}
	default:
		return
	}
	out.Target = s.target
	out.Text = cleanText(out.Text, proto.BrowserConsoleBytes, true)
	out.URL = cleanText(out.URL, proto.BrowserURLBytes, false)
	if out.Line < 0 || out.Line > 1<<31-1 {
		out.Line = 0
	}
	if out.TS <= 0 || out.TS > 1<<53-1 {
		out.TS = b.console.clock().UnixMilli()
	}
	b.sendConsoleLocked(out)
}

// sendConsoleLocked queues a message within the budget of ConsolePerSecond;
// past it the message is counted, and one warning tells the count.
func (b *Browser) sendConsoleLocked(msg proto.BrowserConsole) {
	c := &b.console
	now := c.clock()
	if c.window.IsZero() || now.Sub(c.window) >= time.Second || now.Before(c.window) {
		b.flushConsoleLocked(msg.Target)
		c.window, c.count = now, 0
	}
	if c.count >= ConsolePerSecond {
		c.dropped++
		if c.timer == nil {
			target := msg.Target
			c.timer = b.clock.AfterFunc(time.Second, func() {
				b.mu.Lock()
				defer b.mu.Unlock()
				b.flushConsoleLocked(target)
				c.window = time.Time{}
			})
		}
		return
	}
	c.count++
	b.host.queue(msg, nil)
}

// flushConsoleLocked sends the warning for the messages dropped so far.
func (b *Browser) flushConsoleLocked(target string) {
	c := &b.console
	if c.timer != nil {
		c.timer.Stop()
		c.timer = nil
	}
	n := c.dropped
	c.dropped = 0
	if n == 0 || b.host == nil {
		return
	}
	b.host.queue(proto.BrowserConsole{Target: target, Level: "warning",
		Text: fmt.Sprintf("%d console messages dropped", n), TS: c.clock().UnixMilli()}, nil)
}
