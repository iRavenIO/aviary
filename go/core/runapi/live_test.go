package runapi

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha512"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/iRavenIO/aviary/go/run"
	"io"
	"log/slog"
	"maps"
	"net"
	"net/http"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/cluster"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/record"
)

// asked is what a keeper saw of a call.
type asked struct {
	method, path, body string
	header             http.Header
}

// standKeeper takes calls as a keeper does: on a session that the core has proved.
type standKeeper struct {
	key, address string
	mu           sync.Mutex
	calls        []asked
	do           http.HandlerFunc
}

func (k *standKeeper) seen() []asked {
	k.mu.Lock()
	defer k.mu.Unlock()
	return k.calls
}

func (s *stand) keeperOf(id string, do http.HandlerFunc) *standKeeper {
	s.t.Helper()
	own := must(session.NewKey())
	under := must(net.Listen("tcp", "127.0.0.1:0"))
	k := &standKeeper{key: session.PinOf(own.Leaf), address: under.Addr().String(), do: do}
	server := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		k.mu.Lock()
		k.calls = append(k.calls, asked{r.Method, r.URL.RequestURI(), string(body), r.Header})
		k.mu.Unlock()
		k.do(w, r)
	})}
	go func() { _ = server.Serve(session.FromCore(under, own, s.core.Identity().Fingerprint())) }()
	s.t.Cleanup(func() { _ = server.Close() })
	s.lists(id, k)
	if s.api.Dial == nil {
		prover := must(session.NewProver(s.core.Identity(), s.core.SignSession, nil))
		s.api.Dial = func(ctx context.Context, address, key string) (net.Conn, error) {
			conn, err := new(net.Dialer).DialContext(ctx, "tcp", address)
			if err != nil {
				return nil, err
			}
			return prover.Open(ctx, conn, key)
		}
	}
	return k
}

func (s *stand) lists(id string, k *standKeeper) {
	s.mu.Lock()
	defer s.mu.Unlock()
	one := s.runs[id]
	one.ID, one.Creator, one.KeeperKey, one.KeeperAddress = id, "alice", k.key, k.address
	runs := map[string]cluster.Run{id: one}
	for other, run := range s.runs {
		if other != id {
			runs[other] = run
		}
	}
	s.runs = runs
}

func TestALiveCallGoesToTheKeeper(t *testing.T) {
	s := newStand(t)
	var log bytes.Buffer
	s.api.Log = slog.New(slog.NewTextHandler(&log, &slog.HandlerOptions{Level: slog.LevelDebug}))
	k := s.keeperOf(runA, func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("content-type", "application/json")
		w.Header().Set("aviary-request-id", "rqs_of_the_keeper")
		w.Header().Set("set-cookie", "a=b")
		w.WriteHeader(http.StatusCreated)
		_, _ = io.WriteString(w, `{"state":"held"}`)
	})
	c := s.client(use(runA), cluster.Access{Run: runB, By: "alice", Use: true})
	header := []string{session.ActorHeader, `{"kind":"person","id":"mallory","vouched_by":"cluster"}`, session.RequestHeader, "rqs_x", "Cookie", "c=d",
		"Authorization", "Bearer x", "X-Forwarded-For", "10.0.0.1", "Content-Type", "application/json"}
	response := c.open("PUT", "/runs/"+runA+"/secrets/a%2Fb?x=%20y", "sealed-but-private", header...)
	text := must(io.ReadAll(response.Body))
	if response.StatusCode != 201 || string(text) != `{"state":"held"}` || len(response.Header.Values("aviary-request-id")) != 1 ||
		!strings.HasPrefix(response.Header.Get("aviary-request-id"), "rqs_") || response.Header.Get("set-cookie") != "" {
		t.Errorf("%d %s %v", response.StatusCode, text, response.Header)
	}
	calls := k.seen()
	if len(calls) != 1 || calls[0].method != "PUT" || calls[0].path != "/runs/"+runA+"/secrets/a%2Fb?x=%20y" || calls[0].body != "sealed-but-private" {
		t.Fatalf("%+v", calls)
	}
	got := calls[0].header
	if by := must(session.ActorOf(got.Get(session.ActorHeader))); len(got.Values(session.ActorHeader)) != 1 || by != (record.Actor{Kind: "person", ID: "alice", VouchedBy: "cluster"}) {
		t.Error("the keeper hears of", got[http.CanonicalHeaderKey(session.ActorHeader)])
	}
	if got.Get(session.RequestHeader) != response.Header.Get("aviary-request-id") {
		t.Error("another id", got)
	}
	for _, name := range []string{"Cookie", "Authorization", "X-Forwarded-For"} {
		if got.Get(name) != "" {
			t.Error(name, "went on")
		}
	}
	for _, name := range []string{"prompt", "environment"} {
		if status, _, _ := c.call("PUT", "/runs/"+runA+"/inputs/"+name+"?position=0", "private-"+name); status != 201 {
			t.Error(name, status)
		}
	}
	if files, err := s.core.List(t.Context(), runA); err == nil && len(files) != 0 {
		t.Error("the core keeps it", files)
	}
	if strings.Contains(log.String(), "private") {
		t.Error("the log has it", log.String())
	}

	// Who may not, does not reach the keeper.
	before := len(k.seen())
	s.client(use(runB)).wants("run_not_found", "GET", "/runs/"+runA+"/execs", "")
	s.client(remove(runA)).wants("forbidden", "GET", "/runs/"+runA+"/execs", "")
	c.wants("unavailable", "GET", "/runs/"+runB+"/execs", "") // it has no keeper
	// Somebody else sits at the address: he hears nothing, since the core does not know his key.
	s.keeperOf(runB, k.do)
	s.lists(runB, &standKeeper{key: "sha384:" + strings.Repeat("ab", 48), address: k.address})
	c.wants("unavailable", "PUT", "/runs/"+runB+"/secrets/a", "x")
	// A keeper that sends the client elsewhere.
	k.do = func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, "https://example.com", http.StatusFound)
	}
	c.wants("unavailable", "GET", "/runs/"+runA+"/execs", "")
	if n := len(k.seen()); n != before+1 {
		t.Error("the keeper was asked", n-before, "times")
	}
	s.keeper(runA).send(start(), end())
	c.wants("wrong_state", "GET", "/runs/"+runA+"/terminal", "")
}

// echo becomes another protocol and sends back what comes, with a first word of its own.
func echo(w http.ResponseWriter, _ *http.Request) {
	conn, both, err := http.NewResponseController(w).Hijack()
	if err != nil {
		panic(err)
	}
	defer func() { _ = conn.Close() }()
	_, _ = both.WriteString("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Protocol: aviary.stream.v1alpha1\r\nX-Other: x\r\n\r\nhello\n")
	_ = both.Flush()
	for {
		line, err := both.ReadString('\n')
		if err != nil {
			return
		}
		if line == "bye\n" {
			return
		}
		_, _ = both.WriteString("back " + line)
		_ = both.Flush()
	}
}

func (c *client) stream(id string) (io.ReadWriteCloser, *bufio.Reader) {
	c.t.Helper()
	response := c.open("GET", "/runs/"+id+"/terminal?stdout_position=0", "", "Connection", "Upgrade", "Upgrade", "websocket",
		"Sec-WebSocket-Protocol", "aviary.stream.v1alpha1", "Sec-WebSocket-Version", "13")
	conn, ok := response.Body.(io.ReadWriteCloser)
	if !ok || response.StatusCode != 101 || response.Header.Get("Sec-WebSocket-Protocol") != "aviary.stream.v1alpha1" || response.Header.Get("X-Other") != "" {
		c.t.Fatal(response.StatusCode, response.Header)
	}
	lines := bufio.NewReader(conn)
	if line, err := lines.ReadString('\n'); line != "hello\n" {
		c.t.Fatalf("%q %v", line, err)
	}
	return conn, lines
}

func TestAStreamOfTheKeeper(t *testing.T) {
	s := newStand(t)
	s.api.Keep = 20 * time.Millisecond
	k := s.keeperOf(runA, echo)
	c := s.client(use(runA))
	talk := func(conn io.Writer, lines *bufio.Reader) {
		t.Helper()
		_, _ = io.WriteString(conn, "a word\n")
		if line, err := lines.ReadString('\n'); line != "back a word\n" {
			t.Fatalf("%q %v", line, err)
		}
	}
	ends := func(why string, lines *bufio.Reader) {
		t.Helper()
		over := make(chan struct{})
		go func() { _, _ = io.Copy(io.Discard, lines); close(over) }()
		select {
		case <-over:
		case <-time.After(30 * time.Second):
			t.Fatal("the stream goes on after", why)
		}
	}
	conn, lines := c.stream(runA)
	for range 3 { // it lives longer than one look at the access
		talk(conn, lines)
		time.Sleep(30 * time.Millisecond)
	}
	_, _ = io.WriteString(conn, "bye\n")
	ends("the keeper closed it", lines)
	_ = conn.Close()

	conn, lines = c.stream(runA)
	talk(conn, lines)
	c.give()
	ends("the access was taken away", lines)

	c.give(use(runA))
	conn, lines = c.stream(runA)
	talk(conn, lines)
	k.key, k.address = "sha384:"+strings.Repeat("cd", 48), "127.0.0.1:1"
	s.lists(runA, k)
	ends("another keeper took over", lines)
	waitFor(t, func() bool { return s.active.Load() == 0 })
	s.api.mu.Lock()
	defer s.api.mu.Unlock()
	if s.api.all != 0 || len(s.api.streams) != 0 || len(s.api.people) != 0 {
		t.Error("places are still taken", s.api.all, s.api.streams, s.api.people)
	}
}

// Whoever takes nothing cannot hold a stream open after his access is over.
func TestAStreamThatNobodyTakes(t *testing.T) {
	s := newStand(t)
	s.api.Keep = 20 * time.Millisecond
	s.keeperOf(runA, func(w http.ResponseWriter, _ *http.Request) {
		conn, both, err := http.NewResponseController(w).Hijack()
		if err != nil {
			panic(err)
		}
		defer func() { _ = conn.Close() }()
		_, _ = both.WriteString("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Protocol: aviary.stream.v1alpha1\r\n\r\nhello\n")
		for err == nil {
			if _, err = both.Write(make([]byte, 64<<10)); err == nil {
				err = both.Flush()
			}
		}
	})
	c := s.client(use(runA))
	c.stream(runA)
	time.Sleep(200 * time.Millisecond) // the buffers fill
	c.give()
	waitFor(t, func() bool { return s.active.Load() == 0 })
}

func waitFor(t *testing.T, ok func() bool) {
	t.Helper()
	for until := time.Now().Add(30 * time.Second); !ok(); time.Sleep(time.Millisecond) {
		if time.Now().After(until) {
			t.Fatal("it did not come")
		}
	}
}

func TestTheFilesOfARun(t *testing.T) {
	s := newStand(t)
	k := s.keeperOf(runA, func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusTeapot) })
	content := strings.Repeat("a private archive ", 1000)
	sum := sha512.Sum384([]byte(content))
	declare := func(id, state string, upload *cluster.Upload) {
		s.mu.Lock()
		defer s.mu.Unlock()
		one := s.runs[id]
		one.ID, one.Upload, one.Shown = id, upload, fmt.Appendf(nil, `{"id":%q,"state":%q}`, id, state)
		s.runs = map[string]cluster.Run{id: one}
	}
	files := &cluster.Upload{Bytes: int64(len(content)), SHA384: hex.EncodeToString(sum[:])}
	declare(runA, "waiting", files)
	c, at := s.client(use(runA)), "/runs/"+runA+"/inputs/files"
	is := func(method, query, body, want string) {
		t.Helper()
		if status, text, _ := c.call(method, at+query, body); status != 200 || strings.TrimSpace(string(text)) != fmt.Sprintf(`{"input":"files",%s,"bytes":%d}`, want, len(content)) {
			t.Fatalf("%d %s", status, text)
		}
	}
	is("GET", "", "", `"state":"missing","received_bytes":0`)
	s.client(use(runB)).wants("run_not_found", "PUT", at, content)
	s.client(remove(runA)).wants("forbidden", "PUT", at, content)
	is("PUT", "", content[:100], `"state":"partial","received_bytes":100`)
	is("GET", "", "", `"state":"partial","received_bytes":100`)
	if status, text, code := c.call("PUT", at+"?position=7", "x"); status != 409 || code != "wrong_position" || !strings.Contains(string(text), `"received_bytes":100`) {
		t.Errorf("%d %s", status, text)
	}
	c.wants("digest_mismatch", "PUT", at+"?position=100", strings.Repeat("y", len(content)-100))
	c.wants("too_large", "PUT", at+"?position=0", content+"x")
	c.wants("too_large", "PUT", at, strings.Repeat("z", partBytes+1))
	c.wants("invalid_request", "PUT", at+"?position=0&size=1", content)
	// The access is over between the first byte and the last.
	s.api.Directory = &watched{stand: s, left: 1, after: func() { c.give() }}
	c.wants("invalid_access", "PUT", at, content)
	s.api.Directory = s
	c.give(use(runA))
	is("GET", "", "", `"state":"missing","received_bytes":0`)
	// A keeper writes records while it prepares, and the files are still taken.
	started := s.keeper(runA)
	started.send(event("a packet was stopped"))
	is("PUT", "", content[:100], `"state":"partial","received_bytes":100`)
	// The run begins between the two.
	s.api.Directory = &watched{stand: s, left: 2, after: func() { started.send(start()) }}
	c.wants("wrong_state", "PUT", at+"?position=100", content[100:])
	s.api.Directory = s
	c.wants("wrong_state", "GET", at, "")

	declare(runC, "waiting", files)
	c, at = s.client(use(runC)), "/runs/"+runC+"/inputs/files"
	is("PUT", "", content[:100], `"state":"partial","received_bytes":100`)
	is("PUT", "?position=100", content[100:], fmt.Sprintf(`"state":"complete","received_bytes":%d`, len(content)))
	is("GET", "", "", fmt.Sprintf(`"state":"complete","received_bytes":%d`, len(content)))
	c.wants("wrong_position", "PUT", at, content)
	file, text, err := s.core.Open(t.Context(), runC, intake.FileUpload, "files")
	if err != nil || file.By.ID != "alice" || file.Size != int64(len(content)) {
		t.Fatal(file, err)
	}
	_ = text.Close()
	for _, state := range []string{"running", "completed", "failed"} {
		declare(runC, state, files)
		c.wants("wrong_state", "PUT", at, content)
	}
	declare(runB, "waiting", &cluster.Upload{Bytes: 2 * partBytes, SHA384: files.SHA384})
	s.client(use(runB)).wants("too_large", "PUT", "/runs/"+runB+"/inputs/files", strings.Repeat("z", partBytes+1))
	declare(runC, "waiting", nil)
	c.wants("not_found", "PUT", at, content)
	if len(k.seen()) != 0 {
		t.Error("the files went on to the keeper", len(k.seen()))
	}
	s.mu.Lock()
	s.err = errors.New("nobody knows")
	s.mu.Unlock()
	c.wants("unavailable", "PUT", at, content)
}

func TestStopAndExtendGoToTheKeeper(t *testing.T) {
	s := newStand(t)
	k := s.keeperOf(runA, func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("content-type", "application/json")
		_, _ = io.WriteString(w, `{"state":"ending"}`)
	})
	c := s.client(use(runA), use(runB))
	for _, call := range []string{"stop", "extend"} {
		status, _, _ := c.call("POST", "/runs/"+runA+"/"+call, `{"max_minutes":5}`)
		if status != 200 {
			t.Error(call, status)
		}
	}
	// Every place of the calls that last is taken. The orders take none of them.
	for range runStreams {
		defer must(s.api.enter(runA, "somebody"))()
	}
	for _, call := range []string{"stop", "extend"} {
		if status, _, _ := c.call("POST", "/runs/"+runA+"/"+call, `{"max_minutes":5}`); status != 200 {
			t.Error(call, "while the places are taken:", status)
		}
	}
	calls := k.seen()
	if len(calls) != 4 || calls[0].path != "/runs/"+runA+"/stop" || calls[1].path != "/runs/"+runA+"/extend" || calls[1].body != `{"max_minutes":5}` {
		t.Fatalf("%+v", calls)
	}
	c.wants("unavailable", "POST", "/runs/"+runB+"/stop", "") // it has no keeper
	c.wants("unavailable", "POST", "/runs/"+runB+"/extend", `{"max_minutes":5}`)
	s.client(use(runB)).wants("run_not_found", "POST", "/runs/"+runA+"/stop", "")

	s.keeper(runA).send(start(), end())
	// What is over is stopped already: the answer is the one of the run itself.
	got, _, _ := c.call("POST", "/runs/"+runA+"/stop", "")
	if asked, _, _ := c.call("GET", "/runs/"+runA, ""); got != asked || got == 409 {
		t.Errorf("stopping what is over: %d, the run: %d", got, asked)
	}
	c.wants("wrong_state", "POST", "/runs/"+runA+"/extend", `{"max_minutes":5}`)
	if len(k.seen()) != 4 {
		t.Error("the keeper of an ended run was asked")
	}
}

// How a run ended is in the last records of its keeper, before the place has written it. While the place knows of an
// end and the log has none, the run is ending.
func TestTheEndAsTheKeeperRecordedIt(t *testing.T) {
	for name, c := range map[string]struct {
		closed        map[string]any
		state, marker string
		want          run.End
	}{
		"the program ended":  {map[string]any{"exit": 3, "reason": "exited"}, "completed", "exited", run.End{Reason: run.EndExited, ExitStatus: new(3)}},
		"somebody stopped":   {map[string]any{"signal": "SIGTERM", "reason": "signal"}, "interrupted", "stopped", run.End{Reason: run.EndStopped, Signal: "SIGTERM"}},
		"the keeper is gone": {want: run.End{Reason: run.EndKeeperLost}},
	} {
		s := newStand(t)
		k := s.keeper(runA)
		k.send(start())
		if c.closed != nil {
			maps.Copy(c.closed, map[string]any{"act": "exec", "step": "closed", "id": "main"})
			k.send(intake.Item{Kind: intake.ItemEvent, Event: record.Event{Kind: "process", Origin: "host.vm", Trust: "host", Outcome: "ok",
				Summary: "Exec closed", Ts: time.Now().UnixMicro(), Attrs: must(record.ParsePlain(must(json.Marshal(c.closed)), 1<<16))}})
		}
		if c.marker == "" { // the keeper is gone and the core closes its log
			if err := s.api.Core.Abandon(t.Context(), runA, "keeper_lost"); err != nil {
				t.Fatal(name, err)
			}
		} else {
			k.send(intake.Item{Kind: intake.ItemEnd, End: record.End{State: c.state, Reason: c.marker}})
		}
		must(s.core.Show(runA, shown(runA))) // as the place described it before the end
		known, there, err := s.api.Core.Look(t.Context(), runA)
		if err != nil || !there || known.End == nil {
			t.Fatal(name, err, known.End)
		}
		status, body, _ := s.client(use(runA)).call("GET", "/runs/"+runA, "")
		var got run.Run
		if err := json.Unmarshal(body, &got); err != nil || status != 200 || got.End == nil || !reflect.DeepEqual(*got.End, c.want) {
			t.Errorf("%s: %d %s", name, status, body)
		}
	}
}
