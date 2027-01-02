package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/signal"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/client"
	"github.com/iRavenIO/aviary/go/record"
)

const (
	// shown is how much output may be on its way here.
	shown = 1 << 20
	// mostBreaks is how often in a row a connection may end before anything came.
	mostBreaks = 6
	// heldFor is how long the start of a key waits for its rest.
	heldFor = 50 * time.Millisecond
)

// keyboard and window are the terminal of the person. A test has its own.
var (
	keyboard io.Reader = os.Stdin
	window             = func() (columns, rows int) { return size(os.Stdout) }
	breath             = time.Second // the pause after a first break; it doubles
)

// attach shows the terminal of a run and types into it. The output goes through the filter, since what the program writes
// could else control the terminal of the person. Ctrl-] leaves, and the run goes on.
func (c *command) attach(ctx context.Context, id string) (int, error) {
	ctx, cancel := context.WithCancelCause(ctx)
	defer cancel(nil)
	a := &attached{command: c, id: id, leave: func() { cancel(errLeft) }, clean: client.NewScreen(c.screen.out)}
	restore, err := func() (func(), error) {
		f, ok := keyboard.(*os.File)
		if !ok {
			return func() {}, nil
		}
		back, terminal, err := bare(f)
		if err != nil || !terminal {
			return func() {}, err
		}
		return back, nil
	}()
	if err != nil {
		return exitFailed, fmt.Errorf("cannot take the keyboard: %w", err)
	}
	status, err := a.follow(ctx)
	if a.begun {
		_, _ = io.WriteString(c.screen.out, calm)
	}
	restore()
	switch {
	case errors.Is(context.Cause(ctx), errLeft):
		c.screen.say("left; the run goes on. aviary-run attach %s comes back to it, and aviary-run stop ends it", id)
		return exitGood, nil
	case err != nil:
		return exitUnavailable, err
	}
	return status, nil
}

// calm gives a terminal back as it was: no mouse, no paste marks, the main screen, a cursor, and no keyboard mode.
const calm = "\x18\x1b[=0u\x1b[<99u\x1b[>4;0m\x1b[?2004l\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l\x1b7\x1b[?1049l\x1b[=0u\x1b[<99u\x1b[?25h\x1b[0m\r\n"

var errLeft = errors.New("the person left")

// attached is what outlives one connection.
type attached struct {
	*command
	id    string
	clean *client.Screen
	leave func()
	at    uint64 // of the output that was shown
	begun bool
	keys  keys

	mu     sync.Mutex
	now    *client.Terminal
	next   uint64 // the position of the next byte that is typed
	taken  uint64 // what the program's side has
	unsure int
}

func (a *attached) follow(ctx context.Context) (int, error) {
	pause, breaks, reads := breath, 0, false
	for {
		before := a.at
		t, err := a.OpenTerminal(ctx, a.id, "main", a.at, 0)
		if err == nil {
			if !t.Attached.Terminal {
				t.Close()
				return 0, errors.New("the program of this run has no terminal; aviary-run follow shows its output")
			}
			a.begin(t)
			if !reads {
				reads = true
				defer a.resized()()
				go a.typing(ctx, keyboard)
			}
			var exit json.RawMessage
			exit, err = a.show(t)
			a.end()
			t.Close()
			if err == nil {
				return ended(exit)
			}
		}
		if ctx.Err() != nil {
			return 0, context.Cause(ctx)
		}
		if a.at != before {
			pause, breaks = breath, 0
		}
		if breaks++; !client.Passing(err) || breaks > mostBreaks {
			return 0, err
		}
		select {
		case <-ctx.Done():
			return 0, context.Cause(ctx)
		case <-time.After(pause):
		}
		pause *= 2
	}
}

// begin takes a new connection. What was typed into the last one and not taken is not typed again: a relay could still hold
// it and deliver it later. The person hears how much it is.
func (a *attached) begin(t *client.Terminal) {
	a.mu.Lock()
	lost := a.unsure
	a.now, a.next, a.taken, a.unsure = t, t.Attached.Stdin, t.Attached.Stdin, 0
	a.mu.Unlock()
	a.begun = true
	if lost > 0 {
		a.screen.say("the connection broke, and %d typed bytes may not have arrived\r", lost)
	}
	_ = t.Allow(1, a.at+shown)
	a.resize()
}

func (a *attached) end() {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.now, a.unsure = nil, int(a.next-a.taken) //nolint:gosec // it is at most what one person typed
}

// show gives the output on until the program is over.
func (a *attached) show(t *client.Terminal) (exit json.RawMessage, err error) {
	allowed := a.at + shown
	for {
		f, err := t.Read()
		if err != nil {
			return nil, err
		}
		switch f.Kind {
		case "output":
			if f.Stream != 1 {
				continue
			}
			if f.At > a.at {
				a.clean.Reset()
			}
			if f.At+uint64(len(f.Data)) <= a.at {
				continue // it was shown
			}
			data := f.Data[max(a.at, f.At)-f.At:]
			if a.raw {
				_, err = a.screen.out.Write(data)
			} else {
				_, err = a.clean.Write(data)
			}
			if err != nil {
				return nil, err
			}
			a.at = f.At + uint64(len(f.Data))
		case "gap":
			a.clean.Reset()
			a.at = max(a.at, f.To)
		case "accept":
			a.mu.Lock()
			a.taken = max(a.taken, f.At)
			a.mu.Unlock()
		case "exit":
			return f.Data, nil
		case "error":
			return nil, f.Error
		}
		if allowed-min(allowed, a.at) < shown*3/4 {
			allowed = a.at + shown
			if err := t.Allow(1, allowed); err != nil {
				return nil, err
			}
		}
	}
}

// typing passes the keyboard on. Without a connection the keys are lost, as on a terminal whose line is down.
func (a *attached) typing(ctx context.Context, keyboard io.Reader) {
	reads := make(chan []byte)
	go func() {
		defer close(reads)
		for {
			b := make([]byte, 4096)
			n, err := keyboard.Read(b)
			if n > 0 {
				select {
				case reads <- b[:n]:
				case <-ctx.Done():
					return
				}
			}
			if err != nil {
				return
			}
		}
	}()
	for {
		var late <-chan time.Time
		if len(a.keys.held) > 0 {
			late = time.After(heldFor)
		}
		var data []byte
		var leave bool
		select {
		case b, ok := <-reads:
			if !ok {
				a.send(a.keys.rest())
				return // the input is over, and the terminal is still shown
			}
			data, leave = a.keys.feed(b)
		case <-late:
			data = a.keys.rest()
		case <-ctx.Done():
			return
		}
		a.send(data)
		if leave {
			a.leave()
			return
		}
	}
}

func (a *attached) send(data []byte) {
	a.mu.Lock()
	t, at := a.now, a.next
	if t == nil || len(data) == 0 || !t.Attached.Input {
		a.mu.Unlock()
		return
	}
	a.next += uint64(len(data))
	a.mu.Unlock()
	if t.Type(at, data) != nil {
		t.Close() // the one who reads sees it
	}
}

func (a *attached) resize() {
	columns, rows := window()
	a.mu.Lock()
	t := a.now
	a.mu.Unlock()
	if t != nil && columns > 0 && rows > 0 && columns < 1<<16 && rows < 1<<16 {
		_ = t.Resize(uint16(columns), uint16(rows)) //nolint:gosec // see above
	}
}

// resized follows the window until the returned function is called.
func (a *attached) resized() (stop func()) {
	if len(resizes) == 0 {
		return func() {}
	}
	news, done := make(chan os.Signal, 1), make(chan struct{})
	signal.Notify(news, resizes...)
	go func() {
		for {
			select {
			case <-news:
				a.resize()
			case <-done:
				return
			}
		}
	}()
	return func() { signal.Stop(news); close(done) }
}

// ended gives the status of the program as a shell would.
func ended(exit json.RawMessage) (int, error) {
	var end struct {
		Status *int   `json:"exit_status"`
		Signal string `json:"signal"`
	}
	if err := json.Unmarshal(exit, &end); err != nil {
		return 0, err
	}
	if n, known := signals[end.Signal]; known {
		return 128 + n, nil
	}
	if end.Status != nil && *end.Status >= 0 && *end.Status <= 255 {
		return *end.Status, nil
	}
	return exitFailed, nil
}

// keys finds Ctrl-] in what is typed, in each form in which a terminal sends it. In a paste it is text.
type keys struct {
	held  []byte
	paste bool
	match int
}

var leaving = [][]byte{{0x1d}, []byte("\x1b[93;5u"), []byte("\x1b[93;5:1u"), []byte("\x1b[27;5;93~")}

// feed gives what goes to the program, and whether the person wants to leave after it. A part of the key at the end of a read
// waits for the rest. A lone escape does not.
func (k *keys) feed(b []byte) (pass []byte, leave bool) {
	data := append(k.held, b...)
	k.held = nil
	for i := range data {
		if !k.paste {
			for _, key := range leaving {
				if bytes.HasPrefix(data[i:], key) {
					return data[:i], true
				}
				if len(data)-i >= 2 && bytes.HasPrefix(key, data[i:]) {
					k.held = bytes.Clone(data[i:])
					return data[:i], false
				}
			}
		}
		k.track(data[i])
	}
	return data, false
}

func (k *keys) rest() []byte {
	held := k.held
	k.held = nil
	for _, b := range held {
		k.track(b)
	}
	return held
}

func (k *keys) track(b byte) {
	mark := "\x1b[200~"
	if k.paste {
		mark = "\x1b[201~"
	}
	switch {
	case b == mark[k.match]:
		if k.match++; k.match == len(mark) {
			k.paste, k.match = !k.paste, 0
		}
	case b == mark[0]:
		k.match = 1
	default:
		k.match = 0
	}
}

// requests shows what the program asks for.
func (c *command) requests(ctx context.Context, id string) (int, error) {
	raw, err := c.AccessRequests(ctx, id)
	if err != nil {
		return exitUnavailable, err
	}
	if c.json {
		c.screen.answer("%s", oneLine(raw))
		return exitGood, nil
	}
	var all struct {
		Requests []struct {
			ID, Kind, Target, Reason string
			Answers                  []string
			ExpiresAt                string `json:"expires_at"`
		} `json:"access_requests"`
	}
	if err := json.Unmarshal(raw, &all); err != nil {
		return exitUnavailable, err
	}
	if len(all.Requests) == 0 {
		c.screen.answer("%s asks for nothing", id)
	}
	for _, q := range all.Requests {
		c.screen.answer("%s %s %s, until %s, answers: %s", record.Show(q.ID), record.Show(q.Kind), record.Quote(q.Target), record.Show(q.ExpiresAt), record.Show(fmt.Sprint(q.Answers)))
		if q.Reason != "" {
			c.screen.answer("%s", c.screen.quoted(q.Reason))
		}
	}
	return exitGood, nil
}

// live makes one of the calls that change a run, and shows the answer of the place.
func (c *command) live(args []string, more int, what string, call func(id string) (json.RawMessage, error)) (int, error) {
	if len(args) != 1+more || !record.IsRunID(args[0]) {
		return exitUsage, wrongf("give %s, after the options", what)
	}
	raw, err := call(args[0])
	if err != nil {
		return exitUnavailable, err
	}
	c.screen.answer("%s", oneLine(raw))
	return exitGood, nil
}

func (c *command) answerRequest(ctx context.Context, args []string) (int, error) {
	return c.live(args, 2, "the id of the run, the id of the question, and deny, once or session", func(id string) (json.RawMessage, error) {
		return c.AnswerAccess(ctx, id, args[1], args[2])
	})
}

func (c *command) control(ctx context.Context, args []string) (int, error) {
	return c.live(args, 2, "the id of the run, mode, model or effort, and the value", func(id string) (json.RawMessage, error) {
		return c.Control(ctx, id, args[1], args[2])
	})
}

func (c *command) change(ctx context.Context, args []string) (int, error) {
	settings, err := settingsOf(c.settings)
	if err != nil {
		return exitUsage, err
	}
	if len(settings) == 0 {
		return exitUsage, wrongf("give what changes with --set, such as --set 'run.network.allow=[\"example.com\"]'")
	}
	return c.live(args, 0, "the id of one run", func(id string) (json.RawMessage, error) { return c.ChangeSettings(ctx, id, settings) })
}
