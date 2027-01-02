package keeper

import (
	"bufio"
	"bytes"
	"context"
	"crypto/x509"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

const theRun = "/runs/run_01ARYZ6S410000000000000000/"

var bob = run.Actor{Kind: "person", ID: "bob", VouchedBy: "cluster"}

// hand is the core as the keeper sees it: it opens sessions and hands calls on.
type hand struct {
	t    *testing.T
	dial func(context.Context) (net.Conn, error)
	http *http.Client
}

// withCalls makes a keeper hear a core, and gives the core and a stranger.
func withCalls(t *testing.T) (change func(*Config), core, stranger *hand) {
	t.Helper()
	real, fingerprint := newProver(t)
	other, _ := newProver(t)
	ln := listen(t)
	var pin string
	of := func(p *session.Prover) *hand {
		h := &hand{t: t}
		h.dial = func(ctx context.Context) (net.Conn, error) {
			under, err := new(net.Dialer).DialContext(ctx, "tcp", ln.Addr().String())
			if err != nil {
				return nil, err
			}
			return p.Open(ctx, under, pin)
		}
		tr := &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) { return h.dial(ctx) }}
		h.http = &http.Client{Transport: tr, Timeout: time.Minute}
		t.Cleanup(tr.CloseIdleConnections)
		return h
	}
	return func(c *Config) {
		leaf, err := x509.ParseCertificate(c.Identity.Certificate[0])
		if err != nil {
			t.Fatal(err)
		}
		pin = session.PinOf(leaf)
		c.Session = session.FromCore(ln, c.Identity, fingerprint)
	}, of(real), of(other)
}

func (h *hand) call(by *run.Actor, method, path, key, body string) (int, map[string]any) {
	h.t.Helper()
	r, err := http.NewRequestWithContext(context.Background(), method, "http://keeper"+path, strings.NewReader(body))
	if err != nil {
		h.t.Fatal(err)
	}
	h.about(r, by, key)
	answer, err := h.http.Do(r)
	if err != nil {
		return 0, map[string]any{"error": map[string]any{"code": err.Error()}}
	}
	defer func() { _ = answer.Body.Close() }()
	var out map[string]any
	if err := json.NewDecoder(answer.Body).Decode(&out); err != nil {
		h.t.Fatalf("%s %s: %v", method, path, err)
	}
	return answer.StatusCode, out
}

func (h *hand) about(r *http.Request, by *run.Actor, key string) {
	if by != nil {
		b, err := json.Marshal(by)
		if err != nil {
			h.t.Fatal(err)
		}
		r.Header.Set(session.ActorHeader, string(b))
	}
	r.Header.Set(session.RequestHeader, "req-1")
	if key != "" {
		r.Header.Set("idempotency-key", key)
	}
}

func codeOf(answer map[string]any) string {
	e, _ := answer["error"].(map[string]any)
	c, _ := e["code"].(string)
	return c
}

// upper is a program that gives its input back in capitals.
func upper(g *guest, s link.Start) {
	var in *link.Stream
	if s.Input {
		in = g.open(link.InputChannel, s.ID)
	}
	out := g.open(link.OutputChannel, s.ID)
	bad := (*link.Stream)(nil)
	if s.Terminal == nil {
		bad = g.open(link.ErrorChannel, s.ID)
	}
	g.send(link.Started{ID: s.ID})
	b := make([]byte, 1000)
	for in != nil {
		n, err := in.Read(b)
		_, _ = out.Write(bytes.ToUpper(b[:n]))
		if err != nil {
			break
		}
	}
	_ = out.CloseWrite()
	if bad != nil {
		_ = bad.CloseWrite()
	}
	g.mu.Lock()
	killed := g.signals > 0 // the guest has told its end then
	g.mu.Unlock()
	if !killed {
		g.send(link.Exited{ID: s.ID, Status: 3})
	}
}

const (
	keyOne = "aaaaaaaaaaaaaaaa"
	keyTwo = "bbbbbbbbbbbbbbbb"
)

// The core hands the calls on, and the log names who called. A stranger and a caller without a name get nothing.
func TestTheCallsOfTheCore(t *testing.T) {
	t.Parallel()
	change, core, stranger := withCalls(t)
	b := newBench(t, request, beside(upper), change)
	b.until(run.Running)
	const body = `{"kind":"exec","argv":["tr"],"stdin":true}`
	if status, got := stranger.call(&bob, "POST", theRun+"execs", keyOne, body); status != 0 {
		t.Fatalf("a stranger got %v", got)
	}
	for name, c := range map[string]struct {
		by                *run.Actor
		method, path, key string
		body, want        string
	}{
		"nobody":            {nil, "POST", theRun + "execs", keyOne, body, "invalid_access"},
		"no known actor":    {&run.Actor{Kind: "god", VouchedBy: "cluster"}, "POST", theRun + "stop", "", "", "invalid_access"},
		"another run":       {&bob, "POST", "/runs/run_01ARYZ6S410000000000000001/stop", "", "", "run_not_found"},
		"no key":            {&bob, "POST", theRun + "execs", "", body, "invalid_request"},
		"another user":      {&bob, "POST", theRun + "execs", keyOne, `{"kind":"exec","argv":["a"],"user":"daemon"}`, "not_offered"},
		"root":              {&bob, "POST", theRun + "execs", keyOne, `{"kind":"exec","argv":["a"],"user":"root"}`, "invalid_request"},
		"no WebSocket":      {&bob, "GET", theRun + "terminal", "", "", "invalid_request"},
		"a secret":          {&bob, "PUT", theRun + "secrets/a", "", "", "invalid_request"},
		"no such exec":      {&bob, "GET", theRun + "execs/x9", "", "", "not_found"},
		"no such call":      {&bob, "GET", theRun + "events", "", "", "not_found"},
		"an unknown member": {&bob, "POST", theRun + "extend", "", `{"max_minutes":5,"by":"ann"}`, "invalid_request"},
		"an input too late": {&bob, "PUT", theRun + "inputs/prompt", "", "x", ""},
	} {
		if status, got := core.call(c.by, c.method, c.path, c.key, c.body); status < 400 || c.want != "" && codeOf(got) != c.want {
			t.Errorf("%s: %d %v", name, status, got)
		}
	}
	if strings.Contains(b.core.text(), `"act":"exec","id":"x`) {
		t.Fatal("something was started")
	}

	create := func(by *run.Actor, key, body string) (int, map[string]any) {
		return core.call(by, "POST", theRun+"execs", key, body)
	}
	if status, got := create(&bob, keyOne, body); status != 201 || got["id"] != "x1" || got["state"] != "running" {
		t.Fatalf("%d %v", status, got)
	}
	if status, got := create(&bob, keyOne, body); status != 201 || got["id"] != "x1" {
		t.Errorf("a repeat: %d %v", status, got)
	}
	if _, got := create(&bob, keyOne, `{"kind":"exec","argv":["other"]}`); codeOf(got) != "idempotency_conflict" {
		t.Errorf("%v", got)
	}
	if _, got := create(&asker, keyOne, `{"kind":"shell","terminal":{"columns":80,"rows":24}}`); got["id"] != "x2" {
		t.Errorf("somebody else with the same key: %v", got)
	}
	_, got := core.call(&bob, "GET", theRun+"execs?limit=2", "", "")
	if all := got["execs"].([]any); len(all) != 2 || all[0].(map[string]any)["id"] != "x2" || got["next_cursor"] != "x1" {
		t.Errorf("%v", got)
	}
	if _, got = core.call(&bob, "GET", theRun+"execs?cursor=x1", "", ""); len(got["execs"].([]any)) != 1 || got["next_cursor"] != nil {
		t.Errorf("%v", got)
	}

	if status, got := core.call(&asker, "POST", theRun+"execs/x1/signal", "", `{"signal":"SIGTERM"}`); status != 200 {
		t.Errorf("%d %v", status, got)
	}
	closedOf(t, b, "x1")
	if _, got := core.call(&asker, "POST", theRun+"execs/x1/signal", "", `{"signal":"SIGTERM"}`); codeOf(got) != "wrong_state" {
		t.Errorf("a signal to one that has ended: %v", got)
	}
	who := map[string]string{}
	for _, l := range b.core.records() {
		if l.Attrs["control"] == "signal" {
			who["signal"] = l.Actor
		}
		if l.Attrs["step"] == "opened" {
			who[l.Attrs["id"].(string)] = l.Actor
		}
	}
	if who["signal"] != "person:ann" || who["x1"] != "person:bob" || who["x2"] != "person:ann" {
		t.Errorf("%v", who)
	}

	if status, got := core.call(&asker, "POST", theRun+"stop", "", ""); status != 200 || got["id"] != b.cfg.Run.ID {
		t.Errorf("%d %v", status, got)
	}
	b.ends(run.Interrupted, run.EndStopped)
	// The program is over, and the keeper is still there.
	for _, c := range [][3]string{{"POST", "execs", body}, {"POST", "execs/main/signal", `{"signal":"SIGTERM"}`}, {"GET", "execs/main/stream", ""}, {"POST", "extend", `{"max_minutes":50}`}, {"GET", "execs", ""}} {
		if _, got := core.call(&bob, c[0], theRun+c[1], keyTwo, c[2]); codeOf(got) != "wrong_state" {
			t.Errorf("%v after the end: %v", c, got)
		}
	}
	if status, got := core.call(&bob, "POST", theRun+"stop", "", ""); status != 200 || got["state"] != "interrupted" {
		t.Errorf("a stop of what has ended: %d %v", status, got)
	}
}

// tube is a client of a stream.
type tube struct {
	t    *testing.T
	conn net.Conn
	in   *bufio.Reader
}

func (h *hand) stream(by *run.Actor, path string) (*tube, map[string]any) {
	h.t.Helper()
	return h.streamAs(by, path, subprotocol)
}

func (h *hand) streamAs(by *run.Actor, path, protocol string) (*tube, map[string]any) {
	h.t.Helper()
	conn, err := h.dial(context.Background())
	if err != nil {
		h.t.Fatal(err)
	}
	h.t.Cleanup(func() { _ = conn.Close() })
	_ = conn.SetDeadline(time.Now().Add(time.Minute))
	r, err := http.NewRequestWithContext(context.Background(), http.MethodGet, "http://keeper"+path, nil)
	if err != nil {
		h.t.Fatal(err)
	}
	h.about(r, by, "")
	for name, v := range map[string]string{"Connection": "Upgrade", "Upgrade": "websocket", "Sec-WebSocket-Version": "13", "Sec-WebSocket-Key": "dGhlIHNhbXBsZSBub25jZQ==", "Sec-WebSocket-Protocol": protocol} {
		r.Header.Set(name, v)
	}
	if err := r.Write(conn); err != nil {
		h.t.Fatal(err)
	}
	in := bufio.NewReader(conn)
	answer, err := http.ReadResponse(in, r)
	if err != nil {
		h.t.Fatal(err)
	}
	if answer.StatusCode != http.StatusSwitchingProtocols {
		var out map[string]any
		_ = json.NewDecoder(answer.Body).Decode(&out)
		return nil, out
	}
	// The example of RFC 6455, section 1.3.
	if answer.Header.Get("Sec-WebSocket-Accept") != "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=" || answer.Header.Get("Sec-WebSocket-Protocol") != protocol {
		h.t.Fatalf("%v", answer.Header)
	}
	return &tube{h.t, conn, in}, nil
}

func (u *tube) raw(first byte, b []byte) {
	u.t.Helper()
	head := []byte{first, 0x80 | 126}
	head = binary.BigEndian.AppendUint16(head, uint16(len(b)))
	if len(b) < 126 {
		head = []byte{first, 0x80 | byte(len(b))}
	}
	mask := []byte{1, 2, 3, 4}
	out := append(head, mask...)
	for i, c := range b {
		out = append(out, c^mask[i%4])
	}
	if _, err := u.conn.Write(out); err != nil {
		u.t.Fatal(err)
	}
}

func (u *tube) send(kind byte, numbers string, rest string) {
	b := []byte{kind}
	for _, n := range numbers {
		b = binary.BigEndian.AppendUint64(b, uint64(n))
	}
	u.raw(0x82, append(b, rest...))
}

func (u *tube) allow(stream byte, to uint64) {
	u.raw(0x82, binary.BigEndian.AppendUint64([]byte{inAllow, stream}, to))
}

// next gives the type of the next frame and what follows. A close is 0 with its code.
func (u *tube) next() (byte, []byte) {
	u.t.Helper()
	var head [2]byte
	if _, err := io.ReadFull(u.in, head[:]); err != nil {
		u.t.Fatal(err)
	}
	n := int(head[1])
	if n == 126 {
		var more [2]byte
		_, _ = io.ReadFull(u.in, more[:])
		n = int(binary.BigEndian.Uint16(more[:]))
	}
	b := make([]byte, n)
	if _, err := io.ReadFull(u.in, b); err != nil {
		u.t.Fatal(err)
	}
	if head[0] == 0x80|wsClose {
		return 0, b
	}
	return b[0], b[1:]
}

// want reads one frame of a kind and gives what it holds after skip bytes.
func (u *tube) want(kind byte, skip int) string {
	u.t.Helper()
	got, b := u.next()
	if got != kind {
		u.t.Fatalf("a frame %#x and not %#x: %q", got, kind, b)
	}
	return string(b[skip:])
}

func at(n uint64) string { return string(binary.BigEndian.AppendUint64(nil, n)) }

// The example of the contract, and two clients at one program.
func TestAStream(t *testing.T) {
	t.Parallel()
	change, core, _ := withCalls(t)
	b := newBench(t, request, beside(upper), change)
	b.until(run.Running)
	core.call(&bob, "POST", theRun+"execs", keyOne, `{"kind":"exec","argv":["tr"],"stdin":true}`)
	const path = theRun + "execs/x1/stream"
	u, no := core.stream(&bob, path)
	if no != nil {
		t.Fatal(no)
	}
	if got := u.want(outAttached, 0); got != `{"exec_id":"x1","input":true,"stderr_position":0,"stdin_position":0,"stdout_position":0,"terminal":false,"terminal_filter":true}` {
		t.Errorf("%s", got)
	}
	u.send(inInput, "\x00", "hello")
	if got := u.want(outAccept, 0); got != at(5) {
		t.Errorf("%q", got)
	}
	u.allow(1, 3) // the server sends no more than that
	if got := u.want(outOutput, 0); got != at(0)+"HEL" {
		t.Errorf("%q", got)
	}
	u.raw(0x80|wsPing, []byte("you?"))
	var head [6]byte
	if _, err := io.ReadFull(u.in, head[:]); err != nil || string(head[:]) != "\x8a\x04you?" {
		t.Errorf("%q %v", head, err)
	}

	// Somebody else joins, and that is in the log. He begins where he wants to.
	v, no := core.stream(&asker, path+"?stdout_position=4")
	if no != nil {
		t.Fatal(no)
	}
	if got := v.want(outAttached, 0); !strings.Contains(got, `"stdin_position":5,"stdout_position":4`) {
		t.Errorf("%s", got)
	}
	v.allow(1, 1000)
	if got := v.want(outOutput, 0); got != at(4)+"O" {
		t.Errorf("%q", got)
	}
	v.send(inInput, "\x05", "!")
	if got := []string{v.want2(), v.want2()}; strings.Join(got, " ") != "accept output" && strings.Join(got, " ") != "output accept" {
		t.Errorf("%v", got)
	}
	v.send(inEnd, "\x06", "")
	v.allow(2, 10)
	for range 2 {
		v.want(outEnd, 0)
	}
	if got := v.want(outExit, 0); !strings.Contains(got, `"reason":"exited","exit_status":3,"stdout":{"bytes":6,"digest":"`+run.DigestOf([]byte("HELLO!"))) {
		t.Errorf("%s", got)
	}
	if got := v.want(0, 0); got != "\x03\xe8" {
		t.Errorf("closed with %q", got)
	}
	u.allow(1, 1000)
	kind, got := u.next()
	if kind == outEnd { // of the errors, which were none
		kind, got = u.next()
	}
	if kind != outOutput || string(got) != at(3)+"LO!" {
		t.Errorf("%#x %q", kind, got)
	}
	joined := ""
	for _, l := range b.core.records() {
		if l.Attrs["step"] == "joined" {
			joined += l.Actor + " "
		}
	}
	if joined != "person:ann " {
		t.Errorf("joined: %q", joined)
	}

	if _, no := core.stream(&bob, path+"?stdout_position=7"); codeOf(no) != "position_out_of_range" {
		t.Errorf("%v", no)
	}
	// What is not kept any more is named.
	b.k.calls.find([]string{"x1"}).forget()
	w, _ := core.stream(&bob, path+"?stdout_position=1")
	w.want(outAttached, 0)
	if got := w.want(outGap, 0); got != "\x01"+at(1)+at(6) {
		t.Errorf("%q", got)
	}
	b.cancel()
	b.over()
}

// want2 names a frame that may come before or after another one.
func (u *tube) want2() string {
	switch kind, _ := u.next(); kind {
	case outAccept:
		return "accept"
	case outOutput:
		return "output"
	}
	return "another"
}

// A client that breaks the rules is told so and loses its stream. The program goes on.
func TestAStreamThatIsBroken(t *testing.T) {
	t.Parallel()
	change, core, _ := withCalls(t)
	b := newBench(t, request, beside(upper), change)
	b.until(run.Running)
	core.call(&bob, "POST", theRun+"execs", keyOne, `{"kind":"exec","argv":["tr"],"stdin":true}`)
	core.call(&bob, "POST", theRun+"execs", keyTwo, `{"kind":"shell","terminal":{"columns":80,"rows":24}}`)
	for name, c := range map[string]struct {
		exec string
		act  func(*tube)
	}{
		"text":                        {"x1", func(u *tube) { u.raw(0x81, []byte("hi")) }},
		"no such frame":               {"x1", func(u *tube) { u.send(0x09, "", "") }},
		"an empty message":            {"x1", func(u *tube) { u.raw(0x82, nil) }},
		"compression":                 {"x1", func(u *tube) { u.raw(0xc2, []byte{1}) }},
		"no mask":                     {"x1", func(u *tube) { _, _ = u.conn.Write([]byte{0x82, 1, 1}) }},
		"too large":                   {"x1", func(u *tube) { _, _ = u.conn.Write([]byte{0x82, 0x80 | 127, 0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0}) }},
		"a hole in the input":         {"x1", func(u *tube) { u.send(inInput, "\x00", "a"); u.send(inInput, "\x05", "a") }},
		"a size without a terminal":   {"x1", func(u *tube) { u.raw(0x82, []byte{inResize, 0, 80, 0, 24}) }},
		"no size":                     {"x2", func(u *tube) { u.raw(0x82, []byte{inResize, 0, 0, 0, 24}) }},
		"an end for a terminal":       {"x2", func(u *tube) { u.send(inEnd, "\x00", "") }},
		"the errors of a terminal":    {"x2", func(u *tube) { u.allow(2, 5) }},
		"a lower allow":               {"x2", func(u *tube) { u.allow(1, 5); u.allow(1, 4) }},
		"a pong that is a long story": {"x2", func(u *tube) { u.raw(0x8a, make([]byte, 126)) }},
	} {
		u, no := core.stream(&bob, theRun+"execs/"+c.exec+"/stream")
		if no != nil {
			t.Fatal(name, no)
		}
		u.want(outAttached, 0)
		c.act(u)
		kind, text := u.next()
		for kind == outAccept || kind == outOutput {
			kind, text = u.next()
		}
		if kind != outErrorFrame || !bytes.Contains(text, []byte("invalid_request")) {
			t.Errorf("%s: %#x %s", name, kind, text)
			continue
		}
		if got := u.want(0, 0); got != "\x03\xf0" {
			t.Errorf("%s: closed with %q", name, got)
		}
	}
	// Input for a program that takes none is no fault.
	u, no := core.stream(&bob, theRun+"execs/main/stream")
	if no != nil {
		t.Fatal(no)
	}
	u.want(outAttached, 0)
	u.send(inInput, "\x00", "a")
	if got := u.want(outErrorFrame, 0); !strings.Contains(got, "wrong_state") {
		t.Error(got)
	}
	// The run ends, and everybody hears how his program did.
	u.allow(1, 10)
	u.allow(2, 10)
	if _, got := core.call(&bob, "GET", theRun+"execs/x1", "", ""); got["state"] != "running" {
		t.Errorf("%v", got)
	}
	b.k.Driver().Stop(context.Background(), bob)
	for kind := byte(1); kind != outExit; {
		kind, _ = u.next()
	}
	b.over()
}

// The output that nobody takes has a limit, and what is left stands at its right place.
func TestATail(t *testing.T) {
	t.Parallel()
	var a tail
	for i := range 3 * keptOutput / 1000 {
		a.add(bytes.Repeat([]byte{byte(i)}, 1000))
	}
	i := (a.to - keptOutput) / 1000
	if len(a.b) > 2*keptOutput || len(a.b) < keptOutput || a.to-a.from != int64(len(a.b)) || a.b[i*1000-a.from] != byte(i) {
		t.Errorf("%d from %d to %d", len(a.b), a.from, a.to)
	}
}

// A limit of time ends an exec, and nobody did it but Aviary.
func TestAnExecHasALimitOfTime(t *testing.T) {
	t.Parallel()
	change, core, _ := withCalls(t)
	env := make(chan []string, 1)
	b := newBench(t, request, beside(func(g *guest, s link.Start) { env <- s.Env; g.send(link.Started{ID: s.ID}) }), change)
	b.until(run.Running)
	core.call(&bob, "POST", theRun+"execs", keyOne, `{"kind":"exec","argv":["sleep"],"time_limit_seconds":1,"environment":{"SECRET":"hush"}}`)
	if l := closedOf(t, b, "x1"); l.Attrs["reason"] != "time-limit" || l.Actor != "system:" {
		t.Errorf("%+v", l)
	}
	if !strings.Contains(strings.Join(<-env, " "), "SECRET=hush") || strings.Contains(b.core.text(), "hush") {
		t.Error("the environment is in the log, or not in the program")
	}
	if _, got := core.call(&bob, "GET", theRun+"execs/x1", "", ""); got["end"].(map[string]any)["reason"] != "time_limit" {
		t.Errorf("%v", got)
	}
	b.cancel()
	b.over()
}

// Of a program that ended long ago the keeper holds nothing that can be large, however many there were.
func TestManyLoudExecsLeaveNoOutput(t *testing.T) {
	t.Parallel()
	change, core, _ := withCalls(t)
	loud := bytes.Repeat([]byte("x"), 10_000)
	b := newBench(t, request, beside(func(g *guest, s link.Start) {
		out, bad := g.open(link.OutputChannel, s.ID), g.open(link.ErrorChannel, s.ID)
		g.send(link.Started{ID: s.ID})
		_, _ = out.Write(loud)
		_, _ = out.CloseWrite(), bad.CloseWrite()
		g.send(link.Exited{ID: s.ID})
	}), func(c *Config) {
		change(c)
		c.Limits.Heartbeat = time.Second // it ends a cut-off
	})
	b.until(run.Running)
	c := b.k.calls
	const more = 5
	start := func(i int) *live {
		eventually(t, fmt.Sprintf("the start of exec %d", i), func() bool {
			code, answer := core.call(&bob, "POST", theRun+"execs", fmt.Sprintf("key-number-%08d", i), `{"kind":"exec","argv":["loud"]}`)
			// A run whose log lags is cut off, and takes no program until the next record is written in time.
			if code == http.StatusConflict && codeOf(answer) == string(run.WrongState) {
				return false
			}
			if code >= 300 {
				t.Fatalf("exec %d: %d %v", i, code, answer)
			}
			return true
		})
		l := c.find([]string{fmt.Sprintf("x%d", i+1)})
		if l == nil {
			t.Fatalf("exec %d is not known", i)
		}
		eventually(t, "its end", l.over)
		return l
	}
	var first []*live
	for i := range lastEnded + more {
		if l := start(i); i < more {
			first = append(first, l)
		}
	}
	for i, l := range first {
		eventually(t, fmt.Sprintf("nothing left of exec %d", i), func() bool {
			_, _ = liveOutput{l, 1}.Write(loud) // what comes late is not kept either
			l.mu.Lock()
			defer l.mu.Unlock()
			return l.dropped && l.about.Argv == nil && l.out[1].b == nil && l.out[2].b == nil
		})
	}
	// One that a cut-off ended has less output, so the next one is asked then.
	next := lastEnded + more
	eventually(t, "a newest one with its output", func() bool {
		l := start(next)
		next++
		l.mu.Lock()
		defer l.mu.Unlock()
		return len(l.out[1].b) == len(loud)
	})
	b.cancel()
	b.over()
}

// A run without a terminal gives its program's output at the call of the terminal, takes no input there, and says how
// the program ended. Each who attaches is in the log.
func TestTheTerminalOfARunWithoutOne(t *testing.T) {
	t.Parallel()
	change, core, _ := withCalls(t)
	release := make(chan struct{})
	g := &guest{onStart: func(g *guest, _ link.Start) {
		o, e := g.open(link.OutputChannel, link.MainExec), g.open(link.ErrorChannel, link.MainExec)
		g.send(link.Started{ID: link.MainExec})
		_, _ = io.WriteString(o, "HELLO")
		go func() {
			<-release
			_, _ = o.CloseWrite(), e.CloseWrite()
			g.mu.Lock()
			g.over = true
			g.mu.Unlock()
			g.send(link.Exited{ID: link.MainExec, Status: 3})
		}()
	}}
	b := newBench(t, request, g, change)
	b.until(run.Running)
	u, no := core.stream(&bob, theRun+"terminal")
	if no != nil {
		t.Fatal(no)
	}
	if got := u.want(outAttached, 0); got != `{"exec_id":"main","input":false,"stderr_position":0,"stdin_position":0,"stdout_position":0,"terminal":false,"terminal_filter":true}` {
		t.Errorf("%s", got)
	}
	u.send(inInput, "\x00", "typed")
	if kind, got := u.next(); kind == outAccept || kind == outOutput {
		t.Errorf("input was taken: %#x %q", kind, got)
	}
	u.allow(1, 100)
	u.allow(2, 100)
	close(release)
	var shown string
	for {
		kind, got := u.next()
		if kind == outOutput {
			shown += string(got[8:])
		}
		if kind == outExit {
			if !strings.Contains(string(got), `"exit_status":3`) {
				t.Errorf("%s", got)
			}
			break
		}
	}
	if shown != "HELLO" {
		t.Errorf("shown: %q", shown)
	}
	b.over()
	if !strings.Contains(b.core.text(), `"act":"exec","id":"main","step":"joined"`) {
		t.Error("nobody joined in the log", b.core.text())
	}
}

// The program of a run with a terminal takes what is typed and has one output. A size that comes before the program is the
// size of its start, and a later one goes to it.
func TestTheTerminalOfARun(t *testing.T) {
	t.Parallel()
	change, core, _ := withCalls(t)
	held, sizes := make(chan struct{}), make(chan link.Size, 4)
	g := &guest{resized: sizes, onConfig: func(*guest, link.Configure) { <-held }, onStart: func(g *guest, s link.Start) {
		if s.Terminal == nil || !s.Input {
			t.Errorf("no terminal: %+v", s)
			return
		}
		sizes <- *s.Terminal
		o, in := g.open(link.OutputChannel, link.MainExec), g.open(link.InputChannel, link.MainExec)
		g.send(link.Started{ID: link.MainExec})
		go func() {
			line, _ := bufio.NewReader(in).ReadString('\r')
			_, _ = io.WriteString(o, "got "+line)
			_ = o.CloseWrite()
			g.mu.Lock()
			g.over = true
			g.mu.Unlock()
			g.send(link.Exited{ID: link.MainExec})
		}()
	}}
	b := newBench(t, strings.Replace(request, `"interaction":"none"`, `"interaction":"terminal"`, 1), g, change)
	u, no := core.stream(&bob, theRun+"terminal")
	if no != nil {
		t.Fatal(no)
	}
	if got := u.want(outAttached, 0); got != `{"exec_id":"main","input":true,"stdin_position":0,"stdout_position":0,"terminal":true,"terminal_filter":true}` {
		t.Errorf("%s", got)
	}
	u.send(inResize, "", "\x00\x64\x00\x1e")
	u.allow(1, 1000)
	for b.k.machine.wanted() != (link.Size{Columns: 100, Rows: 30}) {
		time.Sleep(time.Millisecond)
	}
	close(held)
	if got := <-sizes; got != (link.Size{Columns: 100, Rows: 30}) {
		t.Errorf("it started with %v", got)
	}
	b.until(run.Running)
	u.send(inResize, "", "\x00\x78\x00\x28")
	if got := <-sizes; got != (link.Size{Columns: 120, Rows: 40}) {
		t.Errorf("it got %v", got)
	}
	u.send(inInput, "\x00", "hello\r")
	var shown string
	for {
		kind, got := u.next()
		if kind == outOutput {
			shown += string(got[8:])
		}
		if kind == outExit {
			break
		}
	}
	if shown != "got hello\r" {
		t.Errorf("shown: %q", shown)
	}
	b.over()
}
