package remote

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/binary"
	"encoding/json/v2"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/client"
	"github.com/iRavenIO/aviary/go/client/internal/stand"
	"github.com/iRavenIO/aviary/go/core/runkey"
	core "github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/record"
)

const fixtures = "../../../../tests/fixtures"

// daemon is the other end of the socket. It always reads, as the protocol asks, and keeps each request apart.
type daemon struct {
	t      *testing.T
	line   net.Conn
	folder string
	mu     sync.Mutex
	next   uint64
	in     map[uint64]chan envelope
	all    bytes.Buffer
	ended  chan error
}

func start(t *testing.T) *daemon {
	t.Helper()
	near, far := net.Pipe()
	d := &daemon{t: t, line: near, folder: t.TempDir(), in: map[uint64]chan envelope{}, ended: make(chan error, 1)}
	go func() { d.ended <- serve(t.Context(), far, d.folder, time.Millisecond, time.Second/2); _ = far.Close() }()
	go func() {
		for {
			b, err := readFrame(near)
			if err != nil {
				return
			}
			e, err := readEnvelope(b)
			if err != nil {
				t.Errorf("the helper sent %q", b)
				return
			}
			d.mu.Lock()
			d.all.Write(b)
			d.mu.Unlock()
			d.of(e.ID) <- e
		}
	}()
	t.Cleanup(func() { _ = near.Close(); <-d.ended })
	if e := d.get(0); e.Type != "hello" || string(e.Body) != `{"protocol":1}` {
		t.Fatalf("%+v", e)
	}
	return d
}

func (d *daemon) of(id uint64) chan envelope {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.in[id] == nil {
		d.in[id] = make(chan envelope, 10_000)
	}
	return d.in[id]
}

func (d *daemon) get(id uint64) envelope {
	d.t.Helper()
	select {
	case e := <-d.of(id):
		return e
	case <-time.After(30 * time.Second):
		d.t.Fatalf("nothing more about request %d", id)
		return envelope{}
	}
}

func (d *daemon) say(kind string, id uint64, body any) {
	d.t.Helper()
	b, err := frameOf(kind, id, body)
	if err == nil {
		_, err = d.line.Write(b)
	}
	if err != nil {
		d.t.Fatal(kind, err)
	}
}

func (d *daemon) ask(kind string, body any) uint64 {
	d.t.Helper()
	d.next++
	d.say(kind, d.next, body)
	return d.next
}

func (d *daemon) want(id uint64, kind string, into any) {
	d.t.Helper()
	e := d.get(id)
	if e.Type != kind {
		d.t.Fatalf("request %d got %s %.300s, not %s", id, e.Type, e.Body, kind)
	}
	if into != nil {
		if err := json.Unmarshal(e.Body, into); err != nil {
			d.t.Fatal(err)
		}
	}
}

func (d *daemon) answer(kind string, body, into any) {
	d.t.Helper()
	d.want(d.ask(kind, body), "answer", into)
}

func (d *daemon) refused(kind string, body any, code string) failure {
	d.t.Helper()
	var f failure
	if d.want(d.ask(kind, body), "error", &f); f.Code != code {
		d.t.Errorf("%s: %+v, not %s", kind, f, code)
	}
	return f
}

func text(t *testing.T, path string) string {
	t.Helper()
	b, err := os.ReadFile(path) //nolint:gosec // of this test
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func opening(t *testing.T, p *stand.Place) open {
	t.Helper()
	dir := filepath.Dir(p.File(p.Core))
	_, fingerprint := p.Core.Identity(t)
	return open{Place: place{Server: p.URL, CA: text(t, dir+"/ca.pem"), Identity: text(t, dir+"/identity.json"), Fingerprint: fingerprint, CreatedBy: stand.Caller}, Token: stand.Token}
}

func opened(t *testing.T, p *stand.Place) *daemon {
	t.Helper()
	d := start(t)
	d.answer("open", opening(t, p), nil)
	return d
}

type m = map[string]any

func asked(part, content, file string) m {
	return m{"run": stand.Run, "part": part, "file": file, "bytes": len(content), "digest": client.Digest([]byte(content))}
}

func TestARun(t *testing.T) {
	p := stand.New(t, fixtures)
	p.Lost = true // the first answer to each change gets lost
	p.Parts, p.Export = map[string]string{"patch": "a patch"}, []byte("not a log")
	p.Live.Records = stand.Chain("begun", "ü <&>")
	d := opened(t, p)
	value, prompt := "a value that nobody sees", "do it"
	archive := strings.Repeat("archive", 100)
	if err := os.WriteFile(d.folder+"/in.tar", []byte(archive), 0o600); err != nil {
		t.Fatal(err)
	}
	use := m{"hosts": []string{"npm.example.com"}, "header": "authorization", "format": "Bearer {secret}", "variable": "TOKEN"}
	var made created
	d.answer("create", m{"key": "a-key-of-the-daemon", "request": m{
		"program": m{"kind": "command", "argv": []string{"true"}}, "interaction": "none", "life": "task", "settings": m{"run.network.mode": "blocked"},
		"inputs":  m{"files": m{"kind": "archive", "bytes": len(archive), "digest": client.Digest([]byte(archive))}, "prompt": m{"bytes": len(prompt), "digest": client.Digest([]byte(prompt))}},
		"secrets": []any{m{"name": "npm", "use": use}},
	}}, &made)
	if made.RequestDigest == "" || !strings.Contains(string(made.Run), stand.Run) || p.Runs() != 1 {
		t.Fatalf("%+v", made)
	}
	follow := d.ask("follow", m{"run": stand.Run, "after": 0})
	d.answer("input", m{"run": stand.Run, "name": "files", "file": "in.tar"}, nil)
	d.answer("input", m{"run": stand.Run, "name": "prompt", "data": []byte(prompt)}, nil)
	d.refused("secrets", m{"run": stand.Run, "request_digest": client.Digest(nil), "secrets": []any{m{"name": "npm", "use": use, "value": []byte(value)}}}, "failed")
	if len(p.Secrets()) != 0 {
		t.Fatal("a secret went to a run of another request")
	}
	d.answer("secrets", m{"run": stand.Run, "request_digest": made.RequestDigest, "secrets": []any{m{"name": "npm", "use": use, "value": []byte(value)}}}, nil)
	if string(p.Input("files")) != archive || string(p.Input("prompt")) != prompt || p.Secrets()["npm"] != value {
		t.Error("the place has something else")
	}
	d.want(follow, "event", nil) // the state
	for i, line := range p.Live.Records {
		var e event
		if d.want(follow, "event", &e); e.Kind != "record" || e.Record != int64(i+1) || string(e.Data) != line {
			t.Errorf("%+v", e)
		}
	}
	var seal event
	if d.want(follow, "event", &seal); seal.Kind != "seal" || seal.Verified != 2 || len(seal.Data) == 0 {
		t.Errorf("%+v", seal)
	}
	var last followed
	if d.want(follow, "answer", &last); last.Record != 2 || last.Verified != 2 {
		t.Errorf("%+v", last)
	}

	d.answer("get", m{"run": stand.Run}, nil)
	d.answer("list", m{"limit": 10, "states": []string{"running", "waiting"}}, nil)
	// The answer gets lost. A signal and a removal are not repeated by themselves, and the daemon hears it.
	if f := d.refused("signal", m{"run": stand.Run, "exec": "main", "signal": "SIGINT"}, "no_connection"); !f.Passing {
		t.Errorf("%+v", f)
	}
	d.refused("signal", m{"run": stand.Run, "exec": "../..", "signal": "SIGINT"}, "failed")
	d.refused("change-settings", m{"run": stand.Run, "settings": m{"run.network.allow": []string{"example.com"}}}, "no_connection")
	d.refused("control", m{"run": stand.Run, "control": "mode", "value": "plan"}, "no_connection")
	d.refused("answer-access", m{"run": stand.Run, "request": "req_1", "answer": "once"}, "no_connection")
	d.refused("answer-access", m{"run": stand.Run, "request": "../x", "answer": "once"}, "failed")
	d.answer("stop", m{"run": stand.Run}, nil)
	d.answer("result", m{"run": stand.Run}, nil)
	var got stored
	if d.answer("fetch", asked("patch", "a patch", "a.patch"), &got); got.Bytes != 7 || text(t, d.folder+"/a.patch") != "a patch" {
		t.Errorf("%+v", got)
	}
	d.refused("fetch", asked("outputs", "x", "b"), "not_found")
	if d.answer("export", m{"run": stand.Run, "file": "log"}, &got); text(t, d.folder+"/log") != "not a log" {
		t.Errorf("%+v", got)
	}
	d.refused("verify", m{"run": stand.Run, "file": "log"}, "failed")
	d.refused("remove", m{"run": stand.Run, "reason": "of the test"}, "no_connection")
	d.answer("remove", m{"run": stand.Run, "reason": "of the test"}, nil)
	heard := strings.Join(p.Live.Heard(), "\n")
	for _, want := range []string{`/execs/main/signal {"signal":"SIGINT"}`, `/remove {"reason":"of the test"}`} {
		if !strings.Contains(heard, want) {
			t.Errorf("the place did not hear %s in %s", want, heard)
		}
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	for _, secret := range []string{value, stand.Token} {
		if strings.Contains(d.all.String(), secret) || strings.Contains(d.all.String(), base64.StdEncoding.EncodeToString([]byte(secret))) {
			t.Error("the helper gave a secret back")
		}
	}
}

func TestAFollowGoesOnByTheNumber(t *testing.T) {
	p := stand.New(t, fixtures)
	p.Live.Records = stand.Chain(slices.Repeat([]string{"x"}, 10)...)
	p.Live.CutRecords = 3
	d := opened(t, p)
	id := d.ask("follow", m{"run": stand.Run, "after": 1})
	var seen []int64
	breaks := 0
	for {
		e := d.get(id)
		if e.Type == "answer" {
			break
		}
		var one event
		switch e.Type {
		case "waiting":
			breaks++
		case "event":
			_ = json.Unmarshal(e.Body, &one)
			if one.Kind == "record" {
				seen = append(seen, one.Record)
			}
		default:
			t.Fatal(e.Type)
		}
	}
	// After a break it asks from the last seal on, and where that brings nothing new, from the last record on.
	if !reflect.DeepEqual(seen, []int64{2, 3, 4, 5, 6, 7, 8, 9, 10}) || !reflect.DeepEqual(p.Live.Asked(), []int{1, 1, 4, 1, 7}) || breaks != 4 {
		t.Error(seen, p.Live.Asked(), breaks)
	}
}

// Nobody takes the records of one stream. It stops at its limit, and everything else goes on.
func TestASlowReaderHoldsNobodyUp(t *testing.T) {
	p := stand.New(t, fixtures)
	p.Live.Records = stand.Chain(slices.Repeat([]string{strings.Repeat("x", 30_000)}, 100)...)
	d := opened(t, p)
	number := int64(0)
	records := func(id uint64, until func(n int64) bool, take bool) (n int64) {
		for !until(n) {
			e := d.get(id)
			if e.Type == "answer" {
				return n
			}
			var one event
			if _ = json.Unmarshal(e.Body, &one); one.Kind == "record" {
				n = one.Record
			}
			if number = one.Number; take {
				d.say("taken", id, m{"event": number})
			}
		}
		return n
	}
	var slow []uint64
	for range 6 { // more than one client has connections
		slow = append(slow, d.ask("follow", m{"run": stand.Run, "after": 0}))
	}
	most := int64(window/(len(p.Live.Records[1])+messageCost) + 1)
	for _, id := range slow {
		records(id, func(n int64) bool { return n == most }, false)
	}
	d.answer("get", m{"run": stand.Run}, nil)
	if n := records(d.ask("follow", m{"run": stand.Run, "after": 0}), func(int64) bool { return false }, true); n != 100 {
		t.Errorf("the quick one got %d", n)
	}
	select {
	case e := <-d.of(slow[0]):
		t.Errorf("more than the limit: %s", e.Type)
	default:
	}
	d.say("taken", slow[0], m{"event": number})
	if n := records(slow[0], func(int64) bool { return false }, true); n != 100 {
		t.Errorf("the slow one got %d", n)
	}
	d.say("cancel", slow[1], m{})
	var f failure
	if d.want(slow[1], "error", &f); f.Code != "cancelled" {
		t.Errorf("%+v", f)
	}
}

// What a place sends is held against the pinned keys while it comes.
func TestALogThatIsNotGood(t *testing.T) {
	good := stand.Chain("a", "b", "c")
	other := stand.Chain("a", "B", "c")
	head := record.HashOf([]byte(good[0])).String()
	for name, c := range map[string]struct {
		lines []string
		seal  func(*record.Seal)
		after int64
		head  string
		bad   bool
	}{
		"good":                                  {lines: good},
		"good from the second on":               {lines: good, after: 1, head: head},
		"good, and nobody knows the one before": {lines: good, after: 1},
		"another one before":                    {lines: good, after: 1, head: record.HashOf([]byte("x")).String(), bad: true},
		"a record that was changed":             {lines: []string{good[0], other[1], good[2]}, bad: true},
		"the last one was changed":              {lines: []string{good[0], good[1], other[2]}, bad: true},
		"a record twice":                        {lines: []string{good[0], good[0], good[1]}, bad: true},
		"another run":                           {lines: []string{strings.Replace(good[0], stand.Run, "run_01HZ0000000000000000000001", 1)}, bad: true},
		"another sender":                        {lines: []string{good[0], strings.Replace(good[1], stand.Device, "x", 1)}, bad: true},
		"no record":                             {lines: []string{"x"}, bad: true},
		"a seal over another head":              {lines: good, seal: func(s *record.Seal) { s.Head = record.HashOf(nil) }, bad: true},
		"a seal of another run":                 {lines: good, seal: func(s *record.Seal) { s.RunID = "run_01HZ0000000000000000000001" }, bad: true},
		"a seal of another sender":              {lines: good, seal: func(s *record.Seal) { s.DeviceID = "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a11" }, bad: true},
		"a seal over what did not come":         {lines: good, seal: func(s *record.Seal) { s.Seq = 9 }, bad: true},
		"an old seal":                           {lines: good, seal: func(s *record.Seal) { s.Seq, s.Head = 1, record.HashOf([]byte(good[0])) }},
	} {
		p := stand.New(t, fixtures)
		p.Live.Records, p.Live.Seal = c.lines, c.seal
		d := opened(t, p)
		id := d.ask("follow", m{"run": stand.Run, "after": c.after, "head": c.head})
		var verified int64
		for over := false; !over; {
			e := d.get(id)
			switch e.Type {
			case "event":
				var one event
				_ = json.Unmarshal(e.Body, &one)
				verified = max(verified, one.Verified)
			case "answer":
				var last followed
				if _ = json.Unmarshal(e.Body, &last); c.bad || last.Verified != verified || verified == 0 {
					t.Errorf("%s: %+v, %d", name, last, verified)
				}
				over = true
			default:
				if !c.bad || e.Type != "error" || !strings.Contains(string(e.Body), `"log_not_good"`) || strings.Contains(string(e.Body), `"passing":true`) {
					t.Errorf("%s: %s %s", name, e.Type, e.Body)
				}
				over = true
			}
		}
	}
	// Good signatures of somebody else.
	p := stand.New(t, fixtures)
	p.Live.Records = good
	d := opened(t, p)
	p.Core = stand.TestKeys(t, fixtures, 1)
	id := d.ask("follow", m{"run": stand.Run, "after": 0})
	e := d.get(id)
	for e.Type == "event" {
		e = d.get(id)
	}
	if !strings.Contains(string(e.Body), `"log_not_good"`) {
		t.Errorf("%s %s", e.Type, e.Body)
	}
}

// A core takes 16 connections with one key. The daemon hears it at once when no more can be followed.
func TestTooManyStreams(t *testing.T) {
	p := stand.New(t, fixtures)
	p.Live.Records = stand.Chain(slices.Repeat([]string{strings.Repeat("x", 30_000)}, 60)...) // nobody takes them, so all stay open
	d := opened(t, p)
	var ids []uint64
	for range mostStreams {
		ids = append(ids, d.ask("follow", m{"run": stand.Run, "after": 0}))
	}
	for _, kind := range []string{"follow", "attach"} {
		body := m{"run": stand.Run, "after": 0}
		if kind == "attach" {
			body = m{"run": stand.Run, "exec": "main", "stdout_position": 0, "stderr_position": 0}
		}
		if f := d.refused(kind, body, "too_many_streams"); !strings.Contains(f.Message, "10 runs") {
			t.Error(f.Message)
		}
	}
	d.answer("get", m{"run": stand.Run}, nil)
	d.answer("result", m{"run": stand.Run}, nil)
	d.answer("export", m{"run": stand.Run, "file": "log"}, nil)
	d.say("cancel", ids[0], m{})
	for d.get(ids[0]).Type != "error" {
	}
	id := d.ask("follow", m{"run": stand.Run, "after": 0})
	d.want(id, "event", nil)
}

// session types into the program of the stand and gives what came until the end, by kind.
func session(t *testing.T, set func(*stand.Live), typed ...string) (p *stand.Place, out string, kinds map[string]int, last envelope) {
	t.Helper()
	p = stand.New(t, fixtures)
	p.Live.Echo = true
	set(&p.Live)
	d := opened(t, p)
	id := d.ask("attach", m{"run": stand.Run, "exec": "main", "stdout_position": 0, "stderr_position": 0})
	d.want(id, "attached", nil)
	d.say("resize", id, m{"columns": 80, "rows": 24})
	kinds = map[string]int{}
	send := func() {
		if len(typed) > 0 {
			d.say("type", id, m{"data": []byte(typed[0])})
			typed = typed[1:]
		}
	}
	for send(); ; {
		e := d.get(id)
		kinds[e.Type]++
		switch e.Type {
		case "output":
			var o output
			if err := json.Unmarshal(e.Body, &o); err != nil || o.Position != uint64(len(out)) {
				t.Fatalf("%+v %v", o, err)
			}
			out += string(o.Data)
			d.say("taken", id, m{"stream": 1, "position": len(out)})
		case "accepted", "unsure":
			send()
		case "answer", "error":
			return p, out, kinds, e
		}
	}
}

func TestTyping(t *testing.T) {
	long := strings.Repeat("0123456789", 20_000)
	p, out, kinds, last := session(t, func(*stand.Live) {}, "hello ", long, "\x04")
	if last.Type != "answer" || !strings.Contains(string(last.Body), `"exit_status":0`) || out != "hello "+long+"\x04" || kinds["unsure"] != 0 {
		t.Errorf("%d bytes, %v, %.200s", len(out), kinds, last.Body)
	}
	if heard := p.Live.Heard(); len(heard) != 1 || heard[0] != "size 80x24" {
		t.Error(heard)
	}
}

// The line breaks while something is typed. Nothing is typed again, whatever the place shows: a relay can hold the first bytes
// and deliver them later. The daemon hears how much nobody can tell about.
func TestTypingOverABreak(t *testing.T) {
	for name, c := range map[string]struct {
		cut, lose int
		held      bool
		typed     string
	}{
		"nothing arrived": {4, 4, false, "\x04"}, "all arrived": {4, 0, false, "rm x\x04"}, "a part arrived": {4, 2, false, "rm\x04"},
		"all arrived later": {4, 4, true, "rm x\x04"}, "a part arrived later": {4, 2, true, "rm x\x04"},
	} {
		p, _, kinds, last := session(t, func(l *stand.Live) { l.CutTyped, l.LoseTyped, l.Held = c.cut, c.lose, c.held }, "rm x", "\x04")
		if got := p.Live.Typed(); got != c.typed || kinds["unsure"] != 1 || kinds["attached"] != 1 || kinds["waiting"] != 1 || last.Type != "answer" {
			t.Errorf("%s: the program got %q, %v, %s", name, got, kinds, last.Type)
		}
		if heard := p.Live.Heard(); len(heard) != 1 { // a size is not sent again by itself
			t.Errorf("%s: %v", name, heard)
		}
	}
}

// A place that reads nothing holds up what is typed there and nothing else, and not for ever.
func TestAPlaceThatReadsNothing(t *testing.T) {
	p := stand.New(t, fixtures)
	p.Live.Echo, p.Live.Deaf = true, make(chan struct{})
	defer close(p.Live.Deaf)
	d := opened(t, p)
	id := d.ask("attach", m{"run": stand.Run, "exec": "main", "stdout_position": 0, "stderr_position": 0})
	d.want(id, "attached", nil)
	for range 4 {
		d.say("type", id, m{"data": make([]byte, mostTyped/4)})
		d.answer("get", m{"run": stand.Run}, nil) // nothing else waits
	}
	breaks := 0
	for lost := 0; lost < mostTyped; {
		switch e := d.get(id); e.Type {
		case "waiting":
			breaks++
		case "unsure":
			var one unsure
			_ = json.Unmarshal(e.Body, &one)
			lost += one.Bytes
		case "attached":
		default:
			t.Fatalf("%s %s", e.Type, e.Body)
		}
	}
	if breaks == 0 {
		t.Error("the connection was not given up")
	}
}

// What is typed while the place is away counts too.
func TestTooMuchTypedWhileThePlaceIsAway(t *testing.T) {
	p := stand.New(t, fixtures)
	d := start(t)
	away := opening(t, p)
	away.Place.Server = "https://127.0.0.1:1"
	d.answer("open", away, nil)
	id := d.ask("attach", m{"run": stand.Run, "exec": "main", "stdout_position": 0, "stderr_position": 0})
	d.want(id, "waiting", nil)
	d.say("type", id, m{"data": make([]byte, mostTyped)})
	d.say("type", id, m{"data": []byte("x")})
	for {
		switch e := d.get(id); {
		case e.Type == "waiting":
		case e.Type != "error" || !strings.Contains(string(e.Body), "typed_too_much"):
			t.Fatalf("%s %s", e.Type, e.Body)
		default:
			return
		}
	}
}

func TestTooMuchTyped(t *testing.T) {
	_, _, _, last := session(t, func(*stand.Live) {}, strings.Repeat("x", mostTyped+1))
	if last.Type != "error" || !strings.Contains(string(last.Body), "typed_too_much") {
		t.Errorf("%s %s", last.Type, last.Body)
	}
}

// A place that sends more than it may cannot fill the memory of the daemon.
func TestAPlaceThatFloods(t *testing.T) {
	p := stand.New(t, fixtures)
	p.Live.Echo, p.Live.Flood = true, 2*window
	d := opened(t, p)
	id, got := d.ask("attach", m{"run": stand.Run, "exec": "main", "stdout_position": 0, "stderr_position": 0}), 0
	for {
		e := d.get(id)
		if e.Type == "error" {
			break
		}
		var o output
		if _ = json.Unmarshal(e.Body, &o); e.Type == "answer" {
			t.Fatal("it was taken")
		}
		got += len(o.Data)
	}
	if got > window {
		t.Errorf("%d bytes went to the daemon", got)
	}
}

// Nor can one that sends many messages with little in them. What was not taken counts, of whatever kind it is.
func TestAPlaceThatFloodsWithSmallThings(t *testing.T) {
	for name, set := range map[string]func(*stand.Live){
		"gaps":   func(l *stand.Live) { l.Echo, l.Gaps, l.Gap = true, 20_000, 1 },
		"states": func(l *stand.Live) { l.States = 9_000 },
		"seals":  func(l *stand.Live) { l.Seals = 600 },
	} {
		p := stand.New(t, fixtures)
		p.Live.Records = stand.Chain("a")
		set(&p.Live)
		d := opened(t, p)
		kind, body, most := "follow", m{"run": stand.Run, "after": 0}, window
		if p.Live.Echo {
			kind, body, most = "attach", m{"run": stand.Run, "exec": "main", "stdout_position": 0, "stderr_position": 0}, window+window/2
		}
		id, cost := d.ask(kind, body), 0
		for cost < most {
			switch e := d.get(id); e.Type {
			case "event":
				var one event
				_ = json.Unmarshal(e.Body, &one)
				cost += len(one.Data) + messageCost
			case "gap":
				cost += messageCost
			case "attached":
			default:
				t.Fatalf("%s: %s %s", name, e.Type, e.Body)
			}
		}
		for range 20 {
			d.answer("get", m{"run": stand.Run}, nil)
		}
		if n := len(d.of(id)); n > 0 {
			t.Errorf("%s: %d messages above the limit", name, n)
		}
		d.say("cancel", id, m{})
		d.want(id, "error", nil)
	}
}

// Bytes that are gone allow no others until the daemon has seen that they are gone.
func TestAGapAllowsNothing(t *testing.T) {
	p := stand.New(t, fixtures)
	p.Live.Echo, p.Live.Gaps, p.Live.Gap = true, 1, 3*window
	d := opened(t, p)
	id := d.ask("attach", m{"run": stand.Run, "exec": "main", "stdout_position": 0, "stderr_position": 0})
	d.want(id, "attached", nil)
	d.want(id, "gap", nil)
	d.say("type", id, m{"data": []byte("x")}) // what writes to the place looks at everything again
	d.want(id, "accepted", nil)
	if n := p.Live.Allowed(); n != window {
		t.Errorf("the place may send up to %d", n)
	}
	d.say("taken", id, m{"stream": 1, "position": 3 * window})
	d.want(id, "output", nil) // it was typed, and comes back behind the gap
	if n := p.Live.Allowed(); n != 4*window {
		t.Errorf("the place may send up to %d after that", n)
	}
}

// A seal that got lost with the connection comes again, and no record twice.
func TestALostSeal(t *testing.T) {
	p := stand.New(t, fixtures)
	p.Live.Records, p.Live.LoseSeal = stand.Chain("a", "b", "c"), true
	d := opened(t, p)
	id, records := d.ask("follow", m{"run": stand.Run, "after": 0}), 0
	for {
		e := d.get(id)
		var one event
		if _ = json.Unmarshal(e.Body, &one); e.Type == "event" && one.Kind == "record" {
			records++
		}
		if e.Type == "answer" || e.Type == "error" {
			var last followed
			if _ = json.Unmarshal(e.Body, &last); last.Verified != 3 || records != 3 {
				t.Errorf("%s %s, %d records", e.Type, e.Body, records)
			}
			return
		}
	}
}

// The place cannot give something else than what the daemon knows of the result.
func TestAPartThatIsNotTheOneOfTheResult(t *testing.T) {
	p := stand.New(t, fixtures)
	p.Parts = map[string]string{"patch": "a patch"}
	d := opened(t, p)
	for name, content := range map[string]string{"other bytes": "A patch", "fewer": "a patch and more", "more": "a"} {
		if d.refused("fetch", asked("patch", content, "x"), "failed"); len(files(t, d)) > 0 {
			t.Error(name, "a file was left")
		}
	}
	huge := asked("patch", "a patch", "x")
	huge["bytes"] = int64(1) << 40
	if f := d.refused("fetch", huge, "failed"); !strings.Contains(f.Message, "larger") {
		t.Error(f.Message)
	}
	d.refused("fetch", m{"run": stand.Run, "part": "patch", "file": "x"}, "bad_request")
	d.answer("fetch", asked("patch", "a patch", "x"), nil)
}

func files(t *testing.T, d *daemon) []os.DirEntry {
	t.Helper()
	all, err := os.ReadDir(d.folder)
	if err != nil {
		t.Fatal(err)
	}
	return all
}

// One log is taken or checked at a time, and one that is only checked leaves no file.
func TestOneLogAtATime(t *testing.T) {
	p := stand.New(t, fixtures)
	p.Export, p.Slowly = []byte("no log"), make(chan struct{})
	d := opened(t, p)
	first := d.ask("verify", m{"run": stand.Run})
	d.refused("export", m{"run": stand.Run, "file": "a"}, "too_many_requests")
	d.refused("verify", m{"run": stand.Run}, "too_many_requests")
	close(p.Slowly)
	d.want(first, "error", nil)
	if left := files(t, d); len(left) > 0 {
		t.Error(left)
	}
	d.answer("export", m{"run": stand.Run, "file": "a"}, nil)
}

// With a key the session itself ends at the pinned core, whatever stands between.
func TestThePlaceIsPinnedInASession(t *testing.T) {
	keys, other := stand.TestKeys(t, fixtures, 0), stand.TestKeys(t, fixtures, 1)
	file, fingerprint := keys.Identity(t)
	otherFile, otherPrint := other.Identity(t)
	identity, err := runkey.ReadIdentity(file, fingerprint)
	if err != nil {
		t.Fatal(err)
	}
	prover, err := core.NewProver(identity, func(s runkey.CoreStatement) ([]byte, error) { return runkey.SignCore(s, keys.Signers...) }, nil)
	if err != nil {
		t.Fatal(err)
	}
	var calls atomic.Int32
	var pin atomic.Value
	pin.Store("")
	server := prover.Server(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		calls.Add(1)
		_, _ = io.WriteString(w, `{"id":"`+stand.Run+`","state":"running"}`)
	}), func(_ context.Context, asks string) bool { return asks == pin.Load() }, log.New(io.Discard, "", 0))
	line, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go func() { _ = server.ServeTLS(line, "", "") }()
	defer func() { _ = server.Close() }()
	try := func(identity []byte, fingerprint string, known bool) envelope {
		d := start(t)
		var key newKey
		d.answer("new-key", m{}, &key)
		public, err := base64.StdEncoding.DecodeString(key.PublicKey)
		if err != nil {
			t.Fatal(err)
		}
		if known {
			pin.Store(core.PinOfKey(public))
		}
		d.answer("open", open{Place: place{Server: "https://" + line.Addr().String(), Identity: string(identity), Fingerprint: fingerprint}, Key: key.Key}, nil)
		return d.get(d.ask("get", m{"run": stand.Run}))
	}
	if e := try(otherFile, otherPrint, true); e.Type != "error" || calls.Load() != 0 {
		t.Errorf("another core got %d calls: %s %s", calls.Load(), e.Type, e.Body)
	}
	if e := try(file, fingerprint, false); e.Type != "error" || calls.Load() != 0 {
		t.Errorf("a key that the core does not know: %s %s", e.Type, e.Body)
	}
	if e := try(file, fingerprint, true); e.Type != "answer" || calls.Load() != 1 {
		t.Errorf("%s %s", e.Type, e.Body)
	}
}

func TestThePlaceIsPinned(t *testing.T) {
	p := stand.New(t, fixtures)
	d := start(t)
	good := opening(t, p)
	d.refused("get", m{"run": stand.Run}, "bad_request") // nothing before open
	for name, change := range map[string]func(*open){
		"another core":     func(o *open) { o.Place.Fingerprint = client.Digest([]byte("x")) },
		"no fingerprint":   func(o *open) { o.Place.Fingerprint = "" },
		"no identity":      func(o *open) { o.Place.Identity = "" },
		"neither":          func(o *open) { o.Place.Identity, o.Place.Fingerprint = "", "" },
		"no https":         func(o *open) { o.Place.Server = "http://127.0.0.1:1" },
		"a key that is no": func(o *open) { o.Key = "a key that is no key" },
	} {
		b := good
		change(&b)
		if f := d.refused("open", b, "failed"); strings.Contains(f.Message, "a key that is no key") {
			t.Error(name, "the key is in the message")
		}
	}
	d.answer("open", good, nil)
	d.refused("open", good, "bad_request")
	d.answer("token", m{"token": "another"}, nil)
	if f := d.refused("get", m{"run": stand.Run}, "invalid_access"); f.Status != 401 || strings.Contains(f.Message, "another") {
		t.Errorf("%+v", f)
	}
	var key newKey
	if d.answer("new-key", m{}, &key); !strings.Contains(key.Key, "PRIVATE KEY") || key.PublicKey == "" {
		t.Error("no key")
	}
}

func TestFilesStayInTheFolder(t *testing.T) {
	p := stand.New(t, fixtures)
	p.Export = []byte("the log")
	d := opened(t, p)
	outside := filepath.Join(t.TempDir(), "outside")
	if err := errors.Join(os.WriteFile(outside, []byte("private"), 0o600), os.Symlink(outside, d.folder+"/link"), os.Mkdir(d.folder+"/folder", 0o700),
		os.WriteFile(d.folder+"/there", []byte("before"), 0o600)); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"../outside", outside, "", ".hidden", "folder/x", "link", "folder", "a\x00b", "none"} {
		if name != "" { // without a file and data it has another form
			d.refused("input", m{"run": stand.Run, "name": "files", "file": name}, "failed")
		}
		if name != "none" {
			d.refused("export", m{"run": stand.Run, "file": name}, "failed")
		}
	}
	d.refused("export", m{"run": stand.Run, "file": "there"}, "failed")
	if text(t, outside) != "private" || text(t, d.folder+"/there") != "before" {
		t.Error("a file was written over")
	}
}

// A message with a fault in its form ends the connection or gets an error, and nothing of it is repeated.
func TestFaults(t *testing.T) {
	frame := func(s string) string {
		return string(binary.BigEndian.AppendUint32(nil, uint32(len(s)))) + s //nolint:gosec // small
	}
	const secret = "s3cret"
	for name, bad := range map[string]string{
		"no length":       "\x00\x00\x00\x00",
		"too long":        "\x00\x10\x00\x01",
		"no JSON":         frame(secret),
		"two objects":     frame(`{"version":1,"type":"new-key","id":1,"body":{}}{}`),
		"another version": frame(`{"version":2,"type":"new-key","id":1,"body":{}}`),
		"a name twice":    frame(`{"version":1,"type":"new-key","id":1,"id":2,"body":{}}`),
		"another case":    frame(`{"version":1,"type":"new-key","ID":1,"body":{}}`),
		"more":            frame(`{"version":1,"type":"new-key","id":1,"body":{},"` + secret + `":1}`),
		"no body":         frame(`{"version":1,"type":"new-key","id":1}`),
		"no number":       frame(`{"version":1,"type":"new-key","body":{}}`),
		"a later request": frame(`{"version":1,"type":"cancel","id":5,"body":{}}`),
		"a number again":  frame(`{"version":1,"type":"new-key","id":1,"body":{}}`) + frame(`{"version":1,"type":"new-key","id":1,"body":{}}`),
	} {
		near, far := net.Pipe()
		ended := make(chan error, 1)
		go func() { ended <- serve(t.Context(), far, t.TempDir(), time.Millisecond, time.Second); _ = far.Close() }()
		go func() { _, _ = io.WriteString(near, bad) }()
		heard, _ := io.ReadAll(near)
		_ = near.Close()
		if err := <-ended; err == nil || strings.Contains(err.Error(), secret) || bytes.Contains(heard, []byte(secret)) {
			t.Errorf("%s: %v", name, err)
		}
	}
	d := start(t)
	d.refused("none-such", m{}, "bad_request")
	d.refused("new-key", m{secret: 1}, "bad_request")
}

// A place can not name a position at whose sum the count of what is taken begins again.
func TestAPositionWithoutMeasure(t *testing.T) {
	for _, f := range []client.Frame{
		{Kind: "gap", At: 0, To: 1<<64 - 1},
		{Kind: "gap", At: 0, To: mostPosition + 1},
		{Kind: "output", At: 1<<64 - 2, Data: []byte("abc")},
	} {
		l := &link{call: &call{}}
		l.at[f.Stream], l.allow[f.Stream] = f.At, 1<<64-1
		if _, err := l.frame(context.Background(), f); !errors.Is(err, errPlace) {
			t.Errorf("%s to %d: %v", f.Kind, f.To, err)
		}
	}
}
