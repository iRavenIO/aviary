package runapi

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/sha512"
	"database/sql"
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
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core"
	"github.com/iRavenIO/aviary/go/core/cluster"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/record"
	"github.com/iRavenIO/aviary/go/run"
)

// watched counts the questions about accesses, and does something after one of them has its answer.
type watched struct {
	*stand
	mu    sync.Mutex
	left  int
	after func()
}

func (w *watched) Accesses(ctx context.Context, pin string) ([]cluster.Access, error) {
	out, err := w.stand.Accesses(ctx, pin)
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.left--; w.left == 0 {
		w.after()
	}
	return out, err
}

// afterFirst makes the client's connection, and does something as soon as its next call has been let in.
func (s *stand) afterFirst(c *client, do func()) *watched {
	c.t.Helper()
	c.call("GET", "/runs/"+runA, "")
	w := &watched{stand: s, left: 1, after: do}
	s.api.Directory = w
	return w
}

// An access that is taken away while a body arrives, or while the call waits for its turn, allows nothing any more.
func TestAnAccessIsLookedAtBeforeTheStepThatCounts(t *testing.T) {
	calls := map[string]struct {
		access       cluster.Access
		method, path string
		body         string
	}{
		"remove": {remove(runA), "POST", "/remove", `{"reason":"asked"}`},
		"verify": {use(runA), "GET", "/verify", ""},
		"result": {use(runA), "POST", "/result/remove", "{}"},
		"export": {use(runA), "GET", "/export", ""},
	}
	for name, one := range calls {
		s := newStand(t)
		k := s.keeper(runA)
		k.send(start(), end())
		c := s.client(one.access)
		s.afterFirst(c, func() { c.give() })
		c.wants("invalid_access", one.method, "/runs/"+runA+one.path, one.body)
		if known, there, err := s.core.Look(t.Context(), runA); err != nil || !there || known.Removed != nil {
			t.Error(name, "the run was removed all the same", err)
		}
		// Nobody can tell: that is no yes either.
		c.give(one.access)
		s.afterFirst(c, func() { s.mu.Lock(); s.err = errors.New("away"); s.mu.Unlock() })
		c.wants("unavailable", one.method, "/runs/"+runA+one.path, one.body)
	}
}

// Another access of the same key in place of the first one is only as good when it says the same.
func TestAnotherAccessIsNotTheSame(t *testing.T) {
	reader := cluster.Access{Run: runA, Name: "r", By: "auditor", Use: true, Ended: true, Reader: true}
	plain := reader
	plain.Reader = false
	bob, renewed := use(runA), use(runA)
	bob.By, renewed.Name = "bob", "another"
	for name, one := range map[string]struct {
		before, after cluster.Access
		good          bool
	}{
		"renewed":                {use(runA), renewed, true},
		"of another person":      {use(runA), bob, false},
		"of the ended run":       {use(runA), ended(runA, "alice"), false},
		"no reader any more":     {reader, plain, false},
		"of another run":         {use(runA), use(runB), false},
		"to remove and not read": {use(runA), remove(runA), false},
	} {
		s := newStand(t)
		s.keeper(runA).send(start(), end())
		c := s.client(one.before)
		s.afterFirst(c, func() { c.give(one.after) })
		if status, _, code := c.call("GET", "/runs/"+runA+"/verify", ""); (status == 200) != one.good || !one.good && code != "invalid_access" {
			t.Error(name, status, code)
		}
	}
}

func TestADownloadEndsWithItsAccess(t *testing.T) {
	s := newStand(t)
	s.api.Keep = time.Nanosecond
	k := s.keeper(runA)
	k.send(start())
	content := bytes.Repeat([]byte("0123456789abcdef"), 1<<16)
	short, long := sha256.Sum256(content), sha512.Sum384(content)
	must(0, s.core.PutBody(t.Context(), k.who, hex.EncodeToString(short[:]), bytes.NewReader(content)))
	path := "/runs/" + runA + "/blobs/" + hex.EncodeToString(long[:])
	c := s.client(use(runA))
	if got, err := io.ReadAll(c.open("GET", path, "").Body); err != nil || !bytes.Equal(got, content) {
		t.Fatal(len(got), err)
	}
	s.afterFirst(c, func() { c.give() })
	// It can break off before the first byte is on its way.
	response, err := c.ask.Do(must(http.NewRequestWithContext(t.Context(), "GET", "https://"+s.address+path, nil)))
	if err != nil {
		return
	}
	defer func() { _ = response.Body.Close() }()
	if got, err := io.ReadAll(response.Body); err == nil {
		t.Error("it went on without an access", len(got))
	}
}

func TestABodyThatDoesNotCome(t *testing.T) {
	s := newStand(t)
	s.api.Slow = 200 * time.Millisecond
	s.keeper(runA).send(start(), end())
	c := s.client(remove(runA))
	under := must(new(net.Dialer).DialContext(t.Context(), "tcp", s.address))
	conn := must(session.Client{Own: c.own, Fingerprint: s.core.Identity().Fingerprint()}.Open(t.Context(), under))
	defer func() { _ = conn.Close() }()
	must(fmt.Fprintf(conn, "POST /runs/%s/remove HTTP/1.1\r\nHost: core\r\nContent-Length: 20\r\n\r\n{\"reason\":", runA))
	must(0, conn.SetReadDeadline(time.Now().Add(20*time.Second)))
	response, err := http.ReadResponse(bufio.NewReader(conn), nil)
	if err != nil {
		t.Fatal("the core waits for a body for ever, or says nothing: ", err)
	}
	if _ = response.Body.Close(); response.StatusCode != run.InvalidRequest.Status() {
		t.Error(response.Status)
	}
}

// The run is removed after the access of a follower was looked at, and before the stream reads on.
func TestARunIsRemovedUnderAFollower(t *testing.T) {
	s := newStand(t)
	k := s.keeper(runA)
	k.send(start())
	c := s.client(use(runA))
	w := &watched{stand: s, left: -1}
	s.api.Directory = w
	f := c.follow("/runs/" + runA + "/events/follow")
	f.wants("state", "", `"running"`)
	f.wants("record", "1", "")
	removed := make(chan error, 1)
	w.mu.Lock()
	w.after = func() {
		must(s.core.Take(context.Background(), k.who, intake.Batch{Spool: spool, First: 3, Items: []intake.Item{end()}}))
		removed <- s.core.Delete(context.Background(), runA, core.Deletion{Right: "deleterecords", Reason: "asked", Actor: use(runA).Actor()})
	}
	w.left = 1
	w.mu.Unlock()
	k.send(event("two"))
	must(0, <-removed)
	for {
		kind, _, data, err := f.next()
		if err == io.EOF || kind == "end" {
			t.Fatal("the end of a removed log looks like a good one", kind, err)
		} else if err != nil {
			break
		} else if kind != "record" && kind != "state" && kind != "seal" {
			t.Error(kind, data)
		}
	}
	// What the call itself says of it, for a call that has sent nothing yet.
	one := &call{API: s.api, run: runA, there: true}
	if _, err := one.state(t.Context()); one.told(err).Code != run.RunRemoved {
		t.Error(err)
	}
	if e := one.told(fmt.Errorf("x: %w", record.ErrNoRun)); e.Code != run.RunRemoved {
		t.Error(e)
	}
}

func TestPlacesOfFollowersAndOfWork(t *testing.T) {
	a := &API{}
	var leave []func()
	enter := func(id, person string, good bool) {
		t.Helper()
		out, err := a.enter(id, person)
		if (err == nil) != good {
			t.Fatal(id, person, err, len(leave))
		}
		if good {
			leave = append(leave, out)
		} else if one := (&call{}).told(err); one.Code != run.LimitReached {
			t.Error(one)
		}
	}
	for p := range 4 {
		for i := range personStreams {
			enter(fmt.Sprint("run", p, i), fmt.Sprint("person", p), true)
		}
		if p < 3 { // the places are not all taken: it is this person who has too many
			enter("another", fmt.Sprint("person", p), false)
		}
	}
	enter("another", "somebody new", false)
	leave[0]()
	enter("another", "somebody new", true)
	for _, one := range leave[1:] {
		one()
	}
	if a.all != 0 || len(a.streams)+len(a.people) != 0 {
		t.Error("places were not given back", a.all, a.streams, a.people)
	}
	first := must(a.begin("alice"))
	second := must(a.begin("alice"))
	if _, err := a.begin("alice"); (&call{}).told(err).Code != run.LimitReached {
		t.Error("a third one", err)
	}
	must(a.begin("bob"))()
	first()
	second()
	if len(a.work) != 0 {
		t.Error(a.work)
	}
}

// One person has the places of one person, also with several keys, and the others go on.
func TestOnePersonDoesNotTakeAllExports(t *testing.T) {
	s := newStand(t)
	s.keeper(runA).send(start(), end())
	first, second := must(s.api.begin("alice")), must(s.api.begin("alice"))
	defer first()
	defer second()
	for _, path := range []string{"/export", "/verify"} {
		s.client(use(runA)).wants("limit_reached", "GET", "/runs/"+runA+path, "")
		auditor := cluster.Access{Run: runA, Name: "r", By: "auditor", Use: true, Ended: true, Reader: true}
		if status, _, code := s.client(auditor).call("GET", "/runs/"+runA+path, ""); status != 200 {
			t.Error(path, status, code)
		}
	}
}

func TestAnOrderlyEndDoesNotWaitForAFollower(t *testing.T) {
	s := newStand(t)
	s.keeper(runA).send(start())
	f := s.client(use(runA)).follow("/runs/" + runA + "/events/follow")
	f.wants("state", "", `"running"`)
	f.wants("record", "1", "")
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	if err := s.server.Shutdown(ctx); err != nil {
		t.Error("it waits for one that follows:", err)
	}
	if kind, _, _, err := f.next(); err == nil || err == io.EOF {
		t.Error("it looks like the end of the run", kind, err)
	}
}

// rewrite changes a database of the core from outside.
func (s *stand) rewrite(file string, texts ...string) {
	s.t.Helper()
	if file == "log.db" {
		file = filepath.Join("senders", s.core.Identity().Sender, file)
	}
	must(os.Stat(filepath.Join(s.core.Dir, file)))
	db := must(sql.Open("sqlite", "file:"+filepath.Join(s.core.Dir, file)+"?_pragma=busy_timeout(10000)"))
	defer func() { _ = db.Close() }()
	for _, text := range texts {
		must(db.Exec(text))
	}
}

// Bytes that were changed on the disk do not become events of ours.
func TestARecordWithALineBreakIsNotSent(t *testing.T) {
	s := newStand(t)
	k := s.keeper(runA)
	k.send(start(), event("two"))
	s.rewrite("log.db", "DROP TRIGGER records_stay", "UPDATE records SET bytes = CAST('{}' || char(10,10) || 'event: end' || char(10) || 'data: {}' || char(10,10) AS BLOB) WHERE seq = 2")
	f := s.client(use(runA)).follow("/runs/" + runA + "/events/follow?after=1")
	f.wants("state", "", `"running"`)
	if kind, _, data, err := f.next(); err == nil || err == io.EOF {
		t.Error(kind, data, err)
	}
}

// The error of a removal says what is true of the records, and never that they are there when nobody knows.
func TestARemovalThatFails(t *testing.T) {
	s := newStand(t)
	s.keeper(runA).send(start(), end())
	s.keeper(runB).send(start(), end())
	s.rewrite("core.db", "CREATE TRIGGER broken BEFORE INSERT ON removed BEGIN SELECT RAISE(ABORT, 'broken'); END")
	c := s.client(remove(runA), remove(runB))
	// The tombstone is written, and what comes after it is not.
	status, text, code := c.call("POST", "/runs/"+runA+"/remove", `{"reason":"asked"}`)
	if code != "unavailable" || strings.Contains(string(text), "nothing was removed") {
		t.Errorf("%d %s", status, text)
	}
	s.rewrite("core.db", "DROP TRIGGER broken")
	s.rewrite("log.db", "CREATE TRIGGER broken BEFORE INSERT ON install WHEN NEW.kind = 'tombstone' BEGIN SELECT RAISE(ABORT, 'broken'); END")
	if status, text, code = c.call("POST", "/runs/"+runB+"/remove", `{"reason":"asked"}`); code != "log_unavailable" || !strings.Contains(string(text), "nothing was removed") {
		t.Errorf("%d %s", status, text)
	}
	if known, there, err := s.core.Look(t.Context(), runB); err != nil || !there || known.Removed != nil {
		t.Error("it said that the records are there", err)
	}
}

// Who removed another run, and why, is in no export.
func TestAnExportSaysNothingOfOtherPeople(t *testing.T) {
	s := newStand(t)
	a, b := s.keeper(runA), s.keeper(runB)
	a.send(start(), end())
	b.send(start(), end())
	// Each export is an entry too, so what was removed between two of them is in the second one.
	s.client(use(runA)).call("GET", "/runs/"+runA+"/export", "")
	must(0, s.core.Delete(t.Context(), runB, core.Deletion{Right: "deleterecords", Reason: "it had the plan of the merger",
		Actor: record.Actor{Kind: "person", ID: "carol", VouchedBy: "cluster"}}))
	status, text, _ := s.client(use(runA)).call("GET", "/runs/"+runA+"/export", "")
	if status != 200 {
		t.Fatalf("%d %s", status, text)
	}
	seen := false
	for line := range strings.Lines(string(text)) {
		var entry struct {
			Kind string `json:"kind"`
			Body []byte `json:"body"`
		}
		_ = json.Unmarshal([]byte(line), &entry)
		if all := line + string(entry.Body); strings.Contains(all, "carol") || strings.Contains(all, "merger") {
			t.Error(all)
		}
		seen = seen || entry.Kind == "tombstone"
	}
	if !seen {
		t.Error("the export has no tombstone, so this test shows nothing")
	}
}

// After its days a result is told as expired, and not as one that never was. The log stays.
func TestAResultWhoseDaysAreOver(t *testing.T) {
	s := newStand(t)
	k := s.keeper(runA)
	k.send(start())
	k.result("patch", "a patch")
	k.result("result.json", string(must(json.Marshal(run.Result{CollectedAt: run.Time{Time: time.Now()}, Parts: []run.ResultPart{}}))))
	k.send(end())
	s.keeper(runB).send(start(), end())
	c := s.client(use(runA), use(runB))
	for range 31 {
		must(0, s.core.Expire(t.Context(), 24*time.Hour))
	}
	c.wants("content_expired", "GET", "/runs/"+runA+"/result", "")
	c.wants("content_expired", "GET", "/runs/"+runA+"/result/patch", "")
	c.wants("wrong_state", "GET", "/runs/"+runB+"/result", "")
	if status, _, code := c.call("GET", "/runs/"+runA+"/export", ""); status != 200 {
		t.Error(status, code)
	}
}
