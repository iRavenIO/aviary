package runapi

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/sha512"
	"crypto/tls"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core"
	"github.com/iRavenIO/aviary/go/core/cluster"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/record"
	"github.com/iRavenIO/aviary/go/run"
)

const (
	runA  = "run_01HZ0000000000000000000000"
	runB  = "run_01HZ0000000000000000000001"
	runC  = "run_01HZ0000000000000000000002"
	runD  = "run_01HZ0000000000000000000003"
	spool = "abababababababababababababababab"
)

func must[T any](value T, err error) T {
	if err != nil {
		panic(err)
	}
	return value
}

// stand is a core with its server. Its accesses and runs are changed as a test likes.
type stand struct {
	t       *testing.T
	core    *core.Core
	api     *API
	address string
	server  *http.Server
	// active is how many calls are on their way.
	active atomic.Int64

	mu       sync.Mutex
	accesses map[string][]cluster.Access
	runs     map[string]cluster.Run
	err      error
}

func (s *stand) Accesses(_ context.Context, pin string) ([]cluster.Access, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.accesses[pin], s.err
}

func (s *stand) Runs(context.Context) (cluster.Listing, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return cluster.Listing{Runs: s.runs}, s.err
}

func newStand(t *testing.T) *stand {
	t.Helper()
	s := &stand{t: t, accesses: map[string][]cluster.Access{}, runs: map[string]cluster.Run{}}
	outside := t.TempDir()
	keys := must(core.MakeFileKeys(outside))
	s.core = must(core.Open(t.Context(), core.Options{Dir: filepath.Join(t.TempDir(), "volume"), Keys: keys, StoreKey: keys,
		Marks: core.FileMarks(filepath.Join(outside, "mark")), Reserve: 1 << 16,
		Origin: func(_ context.Context, id string) (core.Origin, error) {
			if id == runD {
				return core.Origin{Created: time.Now()}, nil // nobody knows who made it
			}
			return core.Origin{Creator: "alice", Created: time.Now()}, nil
		}}))
	s.api = &API{Core: s.core, Directory: s}
	server := NewServer(s.api, must(session.NewProver(s.core.Identity(), s.core.SignSession, nil)), nil)
	s.server = server
	inner := server.Handler
	server.Handler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		s.active.Add(1)
		defer s.active.Add(-1)
		inner.ServeHTTP(w, r)
	})
	server.ErrorLog = nil
	l := must(net.Listen("tcp", "127.0.0.1:0"))
	s.address = l.Addr().String()
	go func() { _ = server.ServeTLS(l, "", "") }()
	t.Cleanup(func() { _ = server.Close(); _ = s.core.Close() })
	return s
}

// client is somebody with a key of its own.
type client struct {
	*stand
	own tls.Certificate
	pin string
	ask http.Client
}

func (s *stand) client(accesses ...cluster.Access) *client {
	own := must(session.NewKey())
	c := &client{stand: s, own: own, pin: session.PinOf(own.Leaf)}
	c.give(accesses...)
	transport := session.Client{Own: own, Fingerprint: s.core.Identity().Fingerprint()}.Transport(new(net.Dialer).DialContext, 8)
	c.ask.Transport = transport
	s.t.Cleanup(transport.CloseIdleConnections)
	return c
}

func (c *client) give(accesses ...cluster.Access) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.accesses[c.pin] = accesses
}

func (c *client) open(method, path, body string, header ...string) *http.Response {
	c.t.Helper()
	request := must(http.NewRequestWithContext(c.t.Context(), method, "https://"+c.address+path, strings.NewReader(body)))
	for i := 0; i < len(header); i += 2 {
		request.Header.Set(header[i], header[i+1])
	}
	response, err := c.ask.Do(request)
	if err != nil {
		c.t.Fatal(method, path, err)
	}
	c.t.Cleanup(func() { _ = response.Body.Close() })
	return response
}

// call gives the status and the body, and the code when it is an error.
func (c *client) call(method, path, body string, header ...string) (int, []byte, string) {
	c.t.Helper()
	response := c.open(method, path, body, header...)
	text, err := io.ReadAll(response.Body)
	if err != nil {
		c.t.Error(method, path, err)
	}
	if !strings.HasPrefix(response.Header.Get("aviary-request-id"), "rqs_") || response.Header.Get("x-content-type-options") != "nosniff" {
		c.t.Error(method, path, "headers", response.Header)
	}
	var e struct {
		Error struct {
			Code string `json:"code"`
			Name string `json:"request_id"`
		} `json:"error"`
	}
	if response.StatusCode >= 400 {
		if json.Unmarshal(text, &e) != nil || e.Error.Name != response.Header.Get("aviary-request-id") {
			c.t.Errorf("%s %s: %s", method, path, text)
		}
		text = bytes.ReplaceAll(text, []byte(e.Error.Name), nil)
	}
	return response.StatusCode, text, e.Error.Code
}

func (c *client) wants(code, method, path, body string) {
	c.t.Helper()
	if status, text, got := c.call(method, path, body); got != code {
		c.t.Errorf("%s %s: %d %q and not %q: %.200s", method, path, status, got, code, text)
	}
}

func use(id string) cluster.Access { return cluster.Access{Run: id, Name: "u", By: "alice", Use: true} }
func remove(id string) cluster.Access {
	return cluster.Access{Run: id, Name: "d", By: "alice", Delete: true}
}
func ended(id, by string) cluster.Access {
	return cluster.Access{Run: id, Name: "e", By: by, Use: true, Ended: true}
}

type keeper struct {
	*stand
	who intake.Keeper
	at  int64
}

func (s *stand) keeper(id string) *keeper {
	k := &keeper{stand: s, who: intake.Keeper{Run: id, Number: 1}}
	must(s.core.Hello(s.t.Context(), k.who, intake.Hello{Spool: spool}))
	return k
}

func (k *keeper) send(items ...intake.Item) {
	k.t.Helper()
	taken := must(k.core.Take(context.Background(), k.who, intake.Batch{Spool: spool, First: k.at + 1, Items: items}))
	k.at = taken.Position
}

func (k *keeper) result(name, content string) {
	k.t.Helper()
	must(k.core.PutFile(k.t.Context(), k.who, intake.FileResult, name, strings.NewReader(content)))
}

func start() intake.Item {
	return intake.Item{Kind: intake.ItemStart, Actor: record.Actor{Kind: "person", ID: "alice", VouchedBy: "cluster"}, Start: record.Start{HeartbeatSeconds: 60, NoPolicy: true}}
}
func end() intake.Item {
	return intake.Item{Kind: intake.ItemEnd, End: record.End{State: "completed"}}
}
func event(summary string) intake.Item {
	return intake.Item{Kind: intake.ItemEvent, Event: record.Event{Kind: "net", Origin: "host.gateway", Trust: "host", Outcome: "ok",
		Summary: summary, Ts: time.Now().UnixMicro()}}
}

func shown(id string) []byte {
	return must(json.Marshal(run.Run{ID: id, State: run.Waiting, StateSince: run.Time{Time: time.Now()}, CreatedAt: run.Time{Time: time.Now()},
		CreatedBy: run.Actor{Kind: "person", ID: "alice", VouchedBy: "cluster"}, Program: run.Program{Kind: run.KindCommand}, Interaction: "none", Life: "task", Level: "vm"}))
}

func TestARunIsRead(t *testing.T) {
	s := newStand(t)
	c := s.client(use(runA))
	s.runs[runA] = cluster.Run{ID: runA, Shown: shown(runA)}
	is := func(want run.State) run.Run {
		t.Helper()
		var got run.Run
		if status, text, _ := c.call("GET", "/runs/"+runA, ""); status != 200 || json.Unmarshal(text, &got) != nil || got.State != want {
			t.Errorf("%d %s and not %s", status, text, want)
		}
		return got
	}
	// The object is there, and the keeper has not come yet.
	is(run.Waiting)
	if _, text, _ := c.call("GET", "/runs/"+runA+"/events", ""); string(text) != `{"events":[],"seals":[],"next_after":null,"head_seq":0}`+"\n" {
		t.Errorf("%s", text)
	}
	c.wants("wrong_state", "GET", "/runs/"+runA+"/result", "")
	c.wants("wrong_state", "GET", "/runs/"+runA+"/export?force=true", "")

	k := s.keeper(runA)
	content := bytes.Repeat([]byte("output of an exec\n"), 10_000)
	short, long := sha256.Sum256(content), sha512.Sum384(content)
	must(0, s.core.PutBody(t.Context(), k.who, hex.EncodeToString(short[:]), bytes.NewReader(content)))
	with := event("with a body")
	with.Event.Blobs = []record.Blob{{Part: "responseBody", Name: hex.EncodeToString(short[:])}}
	k.send(start(), with, event("two"))
	is(run.Running)
	k.result("patch", "a first patch")
	c.wants("wrong_state", "GET", "/runs/"+runA+"/result", "")
	k.result("result.json", `{"run_id":"run_X","complete":true,"collected_at":"2026-12-24T10:00:00.000Z","from_machine":false,"exit_status":3,"parts":[{"part":"patch","bytes":1,"digest":"sha384:0","changed":4}]}`)

	var got page
	_, text, _ := c.call("GET", "/runs/"+runA+"/events?after=1&limit=1", "")
	must(0, json.Unmarshal(text, &got))
	if len(got.Events) != 1 || got.Events[0].Seq != 2 || got.Next == nil || *got.Next != 2 || got.Head != 5 {
		t.Errorf("%s", text)
	}
	if got.Events[0].Hash != record.HashOf([]byte(got.Events[0].Record)).String() {
		t.Error("the text of the record is not what its hash says")
	}
	if !strings.Contains(got.Events[0].Record, hex.EncodeToString(long[:])) {
		t.Errorf("the record does not name the body by the digest of the call: %s", got.Events[0].Record)
	}
	blob := "/runs/" + runA + "/blobs/" + hex.EncodeToString(long[:])
	response := c.open("GET", blob+"?position=70000", "")
	if part := must(io.ReadAll(response.Body)); !bytes.Equal(part, content[70000:]) || response.Header.Get("content-disposition") != "attachment" ||
		response.Header.Get("content-type") != "application/octet-stream" {
		t.Error(len(part), response.Header)
	}
	if status, part, _ := c.call("GET", fmt.Sprint(blob, "?position=", len(content)), ""); status != 200 || len(part) != 0 {
		t.Error(status, len(part))
	}
	c.wants("position_out_of_range", "GET", fmt.Sprint(blob, "?position=", len(content)+1), "")
	c.wants("wrong_state", "GET", "/runs/"+runA+"/export", "")

	var result run.Result
	_, text, _ = c.call("GET", "/runs/"+runA+"/result", "")
	must(0, json.Unmarshal(text, &result))
	sum := sha512.Sum384([]byte("a first patch"))
	if result.Complete || !result.FromMachine || result.RunID != runA || *result.ExitStatus != 3 || len(result.Parts) != 1 || result.Parts[0].Bytes != 13 ||
		result.Parts[0].Digest != "sha384:"+hex.EncodeToString(sum[:]) || *result.Parts[0].Changed != 4 {
		t.Errorf("the keeper's word stands where the core knows better: %s", text)
	}
	if _, text, _ := c.call("GET", "/runs/"+runA+"/result/patch", ""); string(text) != "a first patch" {
		t.Errorf("%s", text)
	}
	c.wants("not_found", "GET", "/runs/"+runA+"/result/outputs", "")

	k.send(end())
	if done := is(run.Completed); done.End == nil || done.End.Reason != run.EndExited || done.EndedAt.IsZero() || done.Log == nil || done.Log.Head.Seq != 6 {
		t.Errorf("%+v", done)
	}
	_, text, _ = c.call("GET", "/runs/"+runA+"/result", "")
	if !bytes.Contains(text, []byte(`"complete":true`)) {
		t.Errorf("%s", text)
	}
	_, text, _ = c.call("GET", "/runs/"+runA+"/verify", "")
	var v verdict
	must(0, json.Unmarshal(text, &v))
	if !v.Valid || !v.Ended || v.Events != 6 || len(v.KeyIDs) != 2 || len(v.Faults) != 0 {
		t.Errorf("%s", text)
	}
	response = c.open("GET", "/runs/"+runA+"/export", "")
	file := must(io.ReadAll(response.Body))
	if checked := must(record.ReadExport(file)).Verify(record.PolicyHybrid); len(checked.Faults) != 0 || checked.Records != 6 || response.Header.Get("content-type") != "application/x-ndjson" {
		t.Errorf("%+v %s", checked, response.Header)
	}
	// Its object goes, and then only who made it and the readers have it.
	must(s.core.Show(runA, shown(runA)))
	delete(s.runs, runA)
	c.give(ended(runA, "alice"))
	is(run.Completed)
	reader := ended(runA, "rita")
	reader.Reader = true
	c.give(reader)
	is(run.Completed)
}

// Its keeper died, and nobody wrote an end marker.
func TestARunThatWasInterrupted(t *testing.T) {
	s := newStand(t)
	c := s.client(use(runA))
	s.runs[runA] = cluster.Run{ID: runA, Shown: shown(runA)}
	s.keeper(runA).send(start())
	must(0, s.core.Abandon(t.Context(), runA, "gone"))
	var got run.Run
	var v verdict
	_, text, _ := c.call("GET", "/runs/"+runA, "")
	must(0, json.Unmarshal(text, &got))
	if got.State != run.Interrupted || got.End == nil || got.End.Reason != run.EndKeeperLost {
		t.Errorf("%s", text)
	}
	_, text, _ = c.call("GET", "/runs/"+runA+"/verify", "")
	if must(0, json.Unmarshal(text, &v)); v.Valid || v.Ended || len(v.Faults) != 1 {
		t.Errorf("%s", text)
	}
	c.wants("log_faulty", "GET", "/runs/"+runA+"/export", "")
	c.wants("", "GET", "/runs/"+runA+"/export?force=true", "")
}

// The place ended it before any program ran, and no keeper ever spoke. Once closed, its log verifies and says why.
func TestAFailedStartCanBeVerified(t *testing.T) {
	s := newStand(t)
	c := s.client(use(runA))
	said := must(json.Marshal(run.Run{ID: runA, State: run.Failed, End: &run.End{Reason: run.EndNotStarted},
		Failure: &run.Failure{Code: "start_failed", Message: "It did not start."}, CreatedAt: run.Time{Time: time.Now()}, StateSince: run.Time{Time: time.Now()}}))
	s.runs[runA] = cluster.Run{ID: runA, Shown: said}
	c.wants("wrong_state", "GET", "/runs/"+runA+"/export", "")
	must(0, s.core.Hear(t.Context(), runA))
	must(s.core.Show(runA, said))
	must(0, s.core.NeverBegan(t.Context(), runA, record.End{State: "failed", Reason: "not_started", Summary: "It did not start."}))
	var v verdict
	_, text, _ := c.call("GET", "/runs/"+runA+"/verify", "")
	if must(0, json.Unmarshal(text, &v)); !v.Valid || !v.Ended || len(v.Faults) != 0 || !strings.Contains(string(text), `"closed_by_core":true`) {
		t.Errorf("%s", text)
	}
	c.wants("", "GET", "/runs/"+runA+"/export", "")
	var got run.Run
	_, text, _ = c.call("GET", "/runs/"+runA, "")
	if must(0, json.Unmarshal(text, &got)); got.State != run.Failed || got.End == nil || got.End.Reason != run.EndNotStarted || got.Failure == nil {
		t.Errorf("%s", text)
	}
}

func TestNobodySeesTheRunOfAnother(t *testing.T) {
	s := newStand(t)
	k := s.keeper(runA)
	k.send(start(), event("a secret"), end())
	s.keeper(runC).send(start(), event("c"))
	paths := []string{"", "/events", "/events/follow", "/blobs/" + strings.Repeat("0", 96), "/result", "/result/patch", "/verify", "/export", "/terminal", "/nothing"}
	for name, accesses := range map[string][]cluster.Access{
		"an access to another run":              {use(runB)},
		"the end of a run that another created": {ended(runA, "mallory")},
	} {
		c := s.client(accesses...)
		_, never, _ := c.call("GET", "/runs/"+strings.Replace(runA, "0000", "1111", 1), "")
		for _, path := range paths {
			status, text, code := c.call("GET", "/runs/"+runA+path, "")
			if code != "run_not_found" || status != 404 || !bytes.Equal(text, never) {
				t.Errorf("%s, %s: %d %s", name, path, status, text)
			}
		}
		c.wants("run_not_found", "POST", "/runs/"+runA+"/remove", `{"reason":"mine"}`)
	}
	s.keeper(runD).send(start(), end())
	s.client(ended(runD, "")).wants("run_not_found", "GET", "/runs/"+runD+"/events", "")
	// Two accesses of one key do not add up.
	both := s.client(use(runC), remove(runA), ended(runA, "mallory"))
	both.wants("forbidden", "GET", "/runs/"+runA+"/events", "")
	both.wants("forbidden", "POST", "/runs/"+runC+"/remove", `{"reason":"mine"}`)
	// A body that another run has.
	content := []byte("only of C")
	short, long := sha256.Sum256(content), sha512.Sum384(content)
	must(0, s.core.PutBody(t.Context(), intake.Keeper{Run: runC, Number: 1}, hex.EncodeToString(short[:]), bytes.NewReader(content)))
	s.client(use(runA)).wants("not_found", "GET", "/runs/"+runA+"/blobs/"+hex.EncodeToString(long[:]), "")

	c := s.client(use(runA))
	c.wants("", "GET", "/runs/"+runA+"/events", "")
	c.give() // over, while its connection is open
	c.wants("invalid_access", "GET", "/runs/"+runA+"/events", "")
	c.give(use(runA))
	c.wants("", "GET", "/runs/"+runA+"/events", "")
	s.mu.Lock()
	s.err = errors.New("nobody knows")
	s.mu.Unlock()
	c.wants("unavailable", "GET", "/runs/"+runA+"/events", "")
	s.mu.Lock()
	s.err = nil
	s.mu.Unlock()
	// A key without any access has no connection at all, whatever it says of itself.
	stranger := s.client()
	request := must(http.NewRequestWithContext(t.Context(), "GET", "https://"+s.address+"/runs/"+runA+"/events", nil))
	request.Header.Set("x-remote-user", "alice")
	if response, err := stranger.ask.Do(request); err == nil {
		_ = response.Body.Close()
		t.Error("a stranger was let in", response.Status)
	}
}

func TestHostileRequests(t *testing.T) {
	s := newStand(t)
	k := s.keeper(runA)
	k.send(start(), event("one"), end())
	c := s.client(use(runA), remove(runA))
	at := "/runs/" + runA
	for _, one := range [][4]string{
		{"invalid_request", "GET", at + "/events?after=-1"}, {"invalid_request", "GET", at + "/events?after=1&after=2"},
		{"invalid_request", "GET", at + "/events?after=01"}, {"invalid_request", "GET", at + "/events?after=+1"}, {"invalid_request", "GET", at + "/events?after="},
		{"invalid_request", "GET", at + "/events?after=99999999999999999999"}, {"invalid_request", "GET", at + "/events?limit=0"},
		{"invalid_request", "GET", at + "/events?limit=1001"}, {"invalid_request", "GET", at + "/events?user=alice"},
		{"invalid_request", "GET", at + "/events?%zz"}, {"invalid_request", "GET", at + "/result?position=1"},
		{"invalid_request", "GET", at + "/export?force=yes"}, {"invalid_request", "GET", at + "/blobs/" + strings.Repeat("A", 96)},
		{"invalid_request", "GET", at + "/blobs/..%2f..%2fcore.db"}, {"not_found", "GET", at + "/result/result.json"},
		{"not_found", "GET", at + "/result/%2e%2e"}, {"not_found", "GET", at + "/"}, {"not_found", "GET", "/runs/.."}, {"not_found", "GET", "/"},
		{"not_found", "GET", at + "/events/follow/more"}, {"not_found", "DELETE", at}, {"not_found", "GET", at + "/remove"},
		{"wrong_state", "POST", at + "/execs", "{}"}, {"wrong_state", "GET", at + "/execs/exec_1/stream"}, {"not_offered", "POST", at + "/stop"},
		{"not_offered", "GET", "/runs"}, {"not_offered", "GET", "/place"},
		{"invalid_request", "POST", at + "/remove"}, {"invalid_request", "POST", at + "/remove", `{"reason":""}`},
		{"invalid_request", "POST", at + "/remove", `{"reason":"a","reason":"b"}`}, {"invalid_request", "POST", at + "/remove", `{"reason":"a","by":"root"}`},
		{"invalid_request", "POST", at + "/remove", `{"reason":"` + strings.Repeat("é", 501) + `"}`}, {"invalid_request", "POST", at + "/remove", `[]`},
		{"invalid_request", "POST", at + "/remove?force=true", `{"reason":"a"}`},
		{"too_large", "POST", at + "/remove", `{"reason":"` + strings.Repeat("x", maxBody) + `"}`},
	} {
		c.wants(one[0], one[1], one[2], one[3])
	}
	if status, _, _ := c.call("GET", at+"/events", ""); status != 200 {
		t.Error("the run is not there any more", status)
	}
}

func TestARunIsRemovedOnce(t *testing.T) {
	s := newStand(t)
	k := s.keeper(runA)
	k.send(start(), event("one"))
	c, reader := s.client(remove(runA)), s.client(use(runA))
	c.wants("wrong_state", "POST", "/runs/"+runA+"/remove", `{"reason":"asked"}`)
	reader.wants("forbidden", "POST", "/runs/"+runA+"/remove", `{"reason":"asked"}`)
	k.send(end())
	c.wants("forbidden", "GET", "/runs/"+runA+"/events", "")
	status, text, _ := c.call("POST", "/runs/"+runA+"/remove", `{"reason":"`+strings.Repeat("é", 500)+`"}`)
	var gone struct {
		ID     string      `json:"id"`
		At     run.Time    `json:"removed_at"`
		Events int64       `json:"events"`
		Head   run.LogHead `json:"head"`
	}
	if status != 200 || json.Unmarshal(text, &gone) != nil || gone.ID != runA || gone.Events != 3 || gone.Head.Seq != 3 || len(gone.Head.Hash) != 103 || time.Since(gone.At.Time) > time.Minute {
		t.Errorf("%d %s", status, text)
	}
	// Only who could read it hears that it was there.
	for _, path := range []string{"", "/events", "/verify"} {
		reader.wants("run_removed", "GET", "/runs/"+runA+path, "")
		s.client(ended(runA, "alice")).wants("run_removed", "GET", "/runs/"+runA+path, "")
		s.client(ended(runA, "mallory")).wants("run_not_found", "GET", "/runs/"+runA+path, "")
	}
}

// follow reads the events of a stream as they come.
type follow struct {
	t  *testing.T
	in *bufio.Reader
}

func (c *client) follow(path string, header ...string) *follow {
	c.t.Helper()
	response := c.open("GET", path, "", header...)
	if response.StatusCode != 200 || response.Header.Get("content-type") != "text/event-stream" {
		c.t.Fatal(response.Status, response.Header)
	}
	return &follow{c.t, bufio.NewReader(response.Body)}
}

// next gives the next event as "event id data". An error is the end of the connection.
func (f *follow) next() (kind, id, data string, err error) {
	for {
		line, err := f.in.ReadString('\n')
		switch line = strings.TrimSuffix(line, "\n"); {
		case err != nil:
			return "", "", "", err
		case line == "" && kind != "":
			return kind, id, data, nil
		case strings.HasPrefix(line, "event: "):
			kind = line[7:]
		case strings.HasPrefix(line, "id: "):
			id = line[4:]
		case strings.HasPrefix(line, "data: "):
			data = line[6:]
		}
	}
}

func (f *follow) wants(kind, id, part string) {
	f.t.Helper()
	k, i, d, err := f.next()
	if k != kind || i != id || !strings.Contains(d, part) {
		f.t.Fatalf("%q %q %.200q %v, and not %q %q %q", k, i, d, err, kind, id, part)
	}
}

func TestFollowing(t *testing.T) {
	s := newStand(t)
	c := s.client(use(runA))
	s.runs[runA] = cluster.Run{ID: runA, Shown: shown(runA)}
	f := c.follow("/runs/" + runA + "/events/follow")
	f.wants("state", "", `"waiting"`)
	k := s.keeper(runA)
	k.send(start())
	f.wants("state", "", `"running"`)
	f.wants("record", "1", `"lifecycle"`)
	k.send(event("two\nevent: end\ndata: {}\n\n"))
	f.wants("record", "2", `two\nevent: end`)
	k.send(event("three"), end())
	f.wants("state", "", `"completed"`)
	f.wants("record", "3", "three")
	f.wants("record", "4", `"lifecycle"`)
	kind, _, seal, _ := f.next()
	if kind != "seal" || !strings.Contains(string(must(base64.StdEncoding.DecodeString(seal))), `"seq":4`) {
		t.Error(kind, seal)
	}
	f.wants("end", "", "{}")
	if _, _, _, err := f.next(); err != io.EOF {
		t.Error("it goes on after the end", err)
	}
	// The connection was lost before the last seal came. The header wins over the query.
	f = c.follow("/runs/"+runA+"/events/follow?after=1", "last-event-id", "4")
	f.wants("state", "", `"completed"`)
	f.wants("seal", "", seal)
	f.wants("end", "", "{}")
}

func TestAFollowerIsCutOff(t *testing.T) {
	for name, end := range map[string]func(*stand, *client){
		"its access is over":  func(_ *stand, c *client) { c.give() },
		"it has another role": func(_ *stand, c *client) { c.give(remove(runA)) },
		"nobody can tell":     func(s *stand, _ *client) { s.mu.Lock(); s.err = errors.New("away"); s.mu.Unlock() },
	} {
		s := newStand(t)
		s.api.Keep = 50 * time.Millisecond
		c := s.client(use(runA))
		k := s.keeper(runA)
		k.send(start())
		f := c.follow("/runs/" + runA + "/events/follow")
		f.wants("state", "", `"running"`)
		f.wants("record", "1", "")
		end(s, c)
		time.Sleep(100 * time.Millisecond)
		k.send(event("a secret"))
		if kind, _, data, err := f.next(); err == nil || err == io.EOF {
			t.Errorf("%s: %s %s %v", name, kind, data, err)
		}
	}
	// A run whose records are removed under the eyes of a follower that has not come to its end.
	s := newStand(t)
	for range runStreams {
		c := s.client(use(runB))
		c.follow("/runs/"+runB+"/events/follow").wants("state", "", `"waiting"`)
	}
	c := s.client(use(runB), use(runA))
	c.wants("limit_reached", "GET", "/runs/"+runB+"/events/follow", "")
	c.follow("/runs/"+runA+"/events/follow").wants("state", "", `"waiting"`)
}

// A run that was refused, or whose keeper ended before the log began, has no log. The word of the place is the last one.
func TestARunThatNeverBegan(t *testing.T) {
	s := newStand(t)
	place := func(state run.State, reason run.EndReason) {
		now := run.Time{Time: time.Now()}
		s.runs[runA] = cluster.Run{ID: runA, Shown: must(json.Marshal(run.Run{ID: runA, State: state, StateSince: now, CreatedAt: now, EndedAt: now,
			End: &run.End{Reason: reason}, Failure: &run.Failure{Code: "start_failed", Message: "It could not start."}}))}
	}
	place(run.Failed, run.EndNotStarted)
	c := s.client(use(runA))
	var got run.Run
	if status, text, _ := c.call("GET", "/runs/"+runA, ""); status != 200 || json.Unmarshal(text, &got) != nil || got.State != run.Failed || got.End == nil ||
		got.End.Reason != run.EndNotStarted || got.Failure == nil {
		t.Errorf("%d %s", status, text)
	}
	f := c.follow("/runs/" + runA + "/events/follow")
	f.wants("state", "", `"failed"`)
	f.wants("end", "", "{}")
	// A keeper that wrote something while it prepared does not change that.
	s.keeper(runA).send(event("a packet was stopped"))
	f = c.follow("/runs/" + runA + "/events/follow")
	f.wants("state", "", `"failed"`)
	f.wants("record", "1", "")
	f.wants("end", "", "{}")
	// A program that ran has a log, so its end is waited for.
	place(run.Completed, run.EndExited)
	if status, text, _ := c.call("GET", "/runs/"+runA, ""); status != 200 || json.Unmarshal(text, &got) != nil || got.State != run.Waiting {
		t.Errorf("%d %s", status, text)
	}
}

// The log says why a run failed, also when the place has no word or only a general one.
func TestWhyARunFailed(t *testing.T) {
	s := newStand(t)
	k := s.keeper(runA)
	k.send(intake.Item{Kind: intake.ItemEnd, End: record.End{State: "failed", Reason: "not_started", Failure: "not_offered", FailureText: "There is no saved state."}})
	now := run.Time{Time: time.Now()}
	c := s.client(use(runA))
	for _, place := range []*run.Failure{nil, {Code: "not_offered", Message: "Something is not here."}} {
		s.runs[runA] = cluster.Run{ID: runA, Shown: must(json.Marshal(run.Run{ID: runA, State: run.Running, StateSince: now, CreatedAt: now, Failure: place}))}
		var got run.Run
		if status, text, _ := c.call("GET", "/runs/"+runA, ""); status != 200 || json.Unmarshal(text, &got) != nil || got.State != run.Failed ||
			got.Failure == nil || got.Failure.Code != "not_offered" || got.Failure.Message != "There is no saved state." {
			t.Errorf("%d %s", status, text)
		}
	}
}

// A client that takes nothing, and one that goes away, hold nothing for long.
func TestASlowClientAndABrokenOne(t *testing.T) {
	s := newStand(t)
	s.api.Slow = 300 * time.Millisecond
	k := s.keeper(runA)
	k.send(start())
	content := bytes.Repeat([]byte("0123456789abcdef"), 4<<20) // more than the buffers between the two
	short, long := sha256.Sum256(content), sha512.Sum384(content)
	must(0, s.core.PutBody(t.Context(), k.who, hex.EncodeToString(short[:]), bytes.NewReader(content)))
	c := s.client(use(runA))
	response := c.open("GET", "/runs/"+runA+"/blobs/"+hex.EncodeToString(long[:]), "")
	idle := func(why string) {
		t.Helper()
		for deadline := time.Now().Add(20 * time.Second); s.active.Load() > 0; time.Sleep(10 * time.Millisecond) {
			if time.Now().After(deadline) {
				t.Fatal(why)
			}
		}
	}
	if s.active.Load() != 1 {
		t.Fatal("the call is over already")
	}
	idle("a client that takes nothing holds the core")
	if _, err := io.Copy(io.Discard, response.Body); err == nil {
		t.Error("a part of the bytes looks like the whole")
	}
	gone := c.open("GET", "/runs/"+runA+"/events/follow", "")
	_ = gone.Body.Close()
	k.send(event("one"))
	idle("a client that went away holds the core")
	s.api.mu.Lock()
	defer s.api.mu.Unlock()
	if s.api.all != 0 || len(s.api.streams) != 0 {
		t.Error("a place of a follower was not given back", s.api.all)
	}
}

// Slow and steady is not the same as nothing.
func TestAClientMayTakeItsTime(t *testing.T) {
	s := newStand(t)
	s.api.Slow = time.Second
	k := s.keeper(runA)
	k.send(start())
	content := bytes.Repeat([]byte("0123456789abcdef"), 2<<20)
	short, long := sha256.Sum256(content), sha512.Sum384(content)
	must(0, s.core.PutBody(t.Context(), k.who, hex.EncodeToString(short[:]), bytes.NewReader(content)))
	response := s.client(use(runA)).open("GET", "/runs/"+runA+"/blobs/"+hex.EncodeToString(long[:]), "")
	total := int64(0)
	for {
		n, err := io.CopyN(io.Discard, response.Body, 1<<20)
		if total += n; err == io.EOF {
			break
		} else if err != nil {
			t.Fatal("cut off after", total, err)
		}
		time.Sleep(100 * time.Millisecond)
	}
	if total != int64(len(content)) {
		t.Error(total)
	}
}

// What the disk has is not what was written.
func TestDamagedBytesAreNotTheWhole(t *testing.T) {
	s := newStand(t)
	k := s.keeper(runA)
	k.send(start())
	content := bytes.Repeat([]byte("0123456789abcdef"), 1<<16)
	short, long := sha256.Sum256(content), sha512.Sum384(content)
	must(0, s.core.PutBody(t.Context(), k.who, hex.EncodeToString(short[:]), bytes.NewReader(content)))
	touched := 0
	must(0, filepath.WalkDir(s.core.Dir, func(path string, _ os.DirEntry, err error) error {
		if info, _ := os.Stat(path); err == nil && info.Size() > 1<<20 && strings.Contains(path, "objects") {
			f := must(os.OpenFile(path, os.O_WRONLY, 0))
			must(f.WriteAt([]byte("damaged"), 900_000))
			touched++
			return f.Close()
		}
		return err
	}))
	if touched != 1 {
		t.Fatal("no file was found to damage", touched)
	}
	response := s.client(use(runA)).open("GET", "/runs/"+runA+"/blobs/"+hex.EncodeToString(long[:]), "")
	if got, err := io.ReadAll(response.Body); err == nil {
		t.Error("damaged bytes came as the whole", len(got))
	}
}
