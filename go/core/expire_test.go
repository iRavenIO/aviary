package core

import (
	"context"
	"database/sql"
	"errors"
	"io"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
)

const day = 24 * time.Hour

// expiring is a core that keeps results for three days, with a run that has one of each file.
func expiring(t *testing.T) (*place, *Core, *keeper) {
	t.Helper()
	p := newPlace(t)
	p.options.ResultDays = 3
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.hello()
	must(c.Put(t.Context(), runA, intake.FileUpload, "files", strings.NewReader("sent in")))
	k.send(start())
	k.body([]byte("a body"))
	for _, kind := range []string{intake.FileResult, intake.FileState} {
		must(c.PutFile(t.Context(), k.who, kind, "f", strings.NewReader("kept for a while")))
	}
	return p, c, k
}

func (p *place) kinds(c *Core) string {
	out := ""
	for _, file := range must(c.List(context.Background(), runA)) {
		out += file.Kind + " "
	}
	return out
}

func entries(t *testing.T, c *Core) (out []string) {
	must(0, c.log.View(t.Context(), func(r record.Reader) error {
		for entry, err := range r.Entries(record.EntryQuery{Kind: "content-expired"}) {
			must(0, err)
			if entry.RunID != nil {
				t.Error("it is an entry of the run, so each export of the run has all that came before it")
			}
			value := must(record.Parse(entry.Body, record.MaxLine))
			run, _ := value.Get("run").Text()
			what, _ := value.Get("what").Text()
			files, _ := value.Get("files").Whole()
			if size, _ := value.Get("bytes").Whole(); run != runA || files == 0 || size == 0 {
				t.Errorf("%s", entry.Body)
			}
			out = append(out, what)
		}
		return nil
	}))
	return out
}

func TestResultsGoAfterTheirDays(t *testing.T) {
	p, c, k := expiring(t)
	count := func(passed time.Duration, want string) {
		t.Helper()
		must(0, c.Expire(t.Context(), passed))
		if got := p.kinds(c); got != want {
			t.Fatalf("%q and not %q", got, want)
		}
	}
	// It lives, for as long as it likes.
	for range 9 {
		count(day, "upload result state ")
	}
	k.send(end("completed"))
	count(day, "result state ") // the days begin here
	count(day, "result state ")
	count(day, "result state ")
	// Not one moment before, and not while somebody reads.
	count(day-time.Second, "result state ")
	_, content, err := c.Open(t.Context(), runA, intake.FileResult, "f")
	must(0, err)
	count(time.Second, "result state ")
	if text := must(io.ReadAll(content)); string(text) != "kept for a while" {
		t.Errorf("%s", text)
	}
	if known, _, _ := c.Look(t.Context(), runA); known.Expired {
		t.Error("it is told as expired and is there")
	}
	must(0, content.Close())
	count(0, "")
	if known, _, err := c.Look(t.Context(), runA); err != nil || !known.Expired || known.Row.State != "completed" {
		t.Errorf("%+v %v", known, err)
	}
	if got := strings.Join(entries(t, c), " "); got != "uploads results" {
		t.Error("the log says", got)
	}
	// The records and the bodies stay, and the log is good.
	if files := objectFiles(t, p.options.Dir); len(files) != 1 {
		t.Error(files)
	}
	good(t, c, runA)
	if len(c.readers.runs) != 0 {
		t.Error("somebody still reads", c.readers.runs)
	}
	// A later keeper brings a result: it has its own days.
	must(c.PutFile(t.Context(), k.who, intake.FileResult, "f", strings.NewReader("late")))
	for range 3 {
		count(day, "result ")
	}
	count(day, "")
}

// A clock that is wrong for a while, or was set, takes nothing away.
func TestAClockThatJumpsTakesNothingAway(t *testing.T) {
	for name, jump := range map[string]time.Duration{"forward": 4000 * day, "back": -4000 * day} {
		t.Run(name, func(t *testing.T) {
			p, c, k := expiring(t)
			k.send(end("completed"))
			must(0, c.Expire(t.Context(), 0))
			must(0, c.Expire(t.Context(), day))
			p.pass(jump)
			must(0, c.Expire(t.Context(), time.Minute))
			if got := p.kinds(c); got != "result state " {
				t.Fatal(got)
			}
			// The same while the core is away: at most a day is counted for one start.
			must(0, c.Close())
			p.pass(jump)
			c = p.open()
			must(0, c.Expire(t.Context(), 0))
			if got := p.kinds(c); got != "result state " {
				t.Fatal(got)
			}
			// It does not keep them for ever either.
			for range 2 {
				must(0, c.Expire(t.Context(), day))
			}
			if got := p.kinds(c); got != "" {
				t.Error(got)
			}
		})
	}
}

// The time between two starts counts, and a place that keeps for fewer days than before means the runs that have ended too.
func TestDaysAcrossAStart(t *testing.T) {
	p, c, k := expiring(t)
	k.send(end("completed"))
	must(0, c.Expire(t.Context(), 0))
	must(0, c.Expire(t.Context(), 12*time.Hour))
	must(0, c.Close())
	p.pass(12 * time.Hour)
	p.options.ResultDays = 1
	c = p.open()
	must(0, c.Expire(t.Context(), 0)) // one day is all that is left, and half of it has passed
	if got := p.kinds(c); got != "result state " {
		t.Fatal(got)
	}
	must(0, c.Expire(t.Context(), 12*time.Hour))
	if got := p.kinds(c); got != "" {
		t.Error(got)
	}
}

// Whoever takes a file for too long does not hold the end of the files back, and gets no more of them.
func TestASlowReaderDoesNotKeepTheFiles(t *testing.T) {
	p, c, k := expiring(t)
	k.send(end("completed"))
	c.readers.most = time.Hour
	_, quick, err := c.Open(t.Context(), runA, intake.FileResult, "f")
	must(0, err)
	c.readers.most = time.Millisecond
	_, slow, err := c.Open(t.Context(), runA, intake.FileResult, "f")
	must(0, err)
	readers := func() int {
		c.readers.mu.Lock()
		defer c.readers.mu.Unlock()
		return c.readers.runs[runA]
	}
	for until := time.Now().Add(30 * time.Second); readers() > 1; time.Sleep(time.Millisecond) {
		if time.Now().After(until) {
			t.Fatal("the slow one still counts")
		}
	}
	if _, err := io.ReadAll(slow); !errors.Is(err, errSlow) {
		t.Error("it reads on", err)
	}
	must(0, c.Expire(t.Context(), 0))
	if got := p.kinds(c); got != "upload result state " {
		t.Error("the quick one does not count", got)
	}
	if text, err := io.ReadAll(quick); err != nil || len(text) == 0 {
		t.Error(err)
	}
	must(0, errors.Join(quick.Close(), slow.Close()))
	must(0, c.Expire(t.Context(), 0))
	if got := p.kinds(c); got != "result state " || len(c.readers.runs) != 0 {
		t.Error(got, c.readers.runs)
	}
}

// The count of the days and the time at which it was made go together, or a stop between them counts a day twice.
func TestTheCountIsOneStep(t *testing.T) {
	_, c, k := expiring(t)
	k.send(end("completed"))
	must(0, c.Expire(t.Context(), 0))
	left := func() (n int64) {
		must(c.state.one("SELECT left FROM runs WHERE id = ?", []any{runA}, &n))
		return n
	}
	before := left()
	must(0, c.state.exec("CREATE TRIGGER broken BEFORE UPDATE OF counted ON core BEGIN SELECT RAISE(ABORT, 'broken'); END"))
	if err := c.Expire(t.Context(), day); err == nil || left() != before {
		t.Error(before, left(), err)
	}
}

// What cannot be recorded does not go.
func TestNothingGoesWithoutItsEntry(t *testing.T) {
	p, c, k := expiring(t)
	k.send(end("completed"))
	must(0, c.Expire(t.Context(), 0))
	for range 2 {
		must(0, c.Expire(t.Context(), day))
	}
	db := must(sql.Open("sqlite", "file:"+c.path(dirSenders, c.sender, fileLog)+"?_pragma=busy_timeout(10000)"))
	defer func() { _ = db.Close() }()
	must(db.Exec("CREATE TRIGGER broken BEFORE INSERT ON install BEGIN SELECT RAISE(ABORT, 'broken'); END"))
	if err := c.Expire(t.Context(), day); err == nil || p.kinds(c) != "result state " {
		t.Error(p.kinds(c), err)
	}
	must(db.Exec("DROP TRIGGER broken"))
	must(0, c.Expire(t.Context(), 0))
	if got := p.kinds(c); got != "" {
		t.Error(got)
	}
}
