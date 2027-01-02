package core

import (
	"context"
	"database/sql"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
)

const runC = "run_01HZ0000000000000000000002"

// asked is a place where the request of each run says something about its start.
func asked(t *testing.T, runs map[string]Origin) *place {
	p := newPlace(t)
	p.options.Origin = func(_ context.Context, run string) (Origin, error) { return runs[run], nil }
	return p
}

func (p *place) clock() time.Time { return time.UnixMicro(p.now.Load()).UTC() }

func wantStart(t *testing.T, c *Core, run, spool, code string) {
	t.Helper()
	_, err := c.Hello(t.Context(), intake.Keeper{Run: run, Number: 1}, intake.Hello{Spool: spool})
	if code == "" && err != nil || code != "" && !intake.IsCode(err, code) {
		t.Fatalf("%v and not %q", err, code)
	}
}

func TestARunThatIsTooLateNeverStarts(t *testing.T) {
	runs := map[string]Origin{}
	p := asked(t, runs)
	made := p.clock()
	for _, run := range []string{runA, runB} {
		runs[run] = Origin{Creator: "a", Created: made, StartBefore: made.Add(time.Hour)}
	}
	c := p.open()
	p.now.Store(made.Add(time.Hour - time.Second).UnixMicro())
	wantStart(t, c, runA, spool1, "")
	p.now.Store(made.Add(time.Hour).UnixMicro())
	wantStart(t, c, runA, spool1, "")                      // the same keeper after a break
	wantStart(t, c, runA, spool2, intake.CodeOtherSpool)   // the Run came back: this one may have run
	wantStart(t, c, runB, spool1, intake.CodeStartExpired) // it never started
	wantStart(t, c, runB, spool1, intake.CodeStartExpired) // the answer was lost
	p.now.Store(made.UnixMicro())                          // and a clock that goes back changes nothing
	wantStart(t, c, runB, spool2, intake.CodeStartExpired)
	must(0, c.Close())
	wantStart(t, p.open(), runB, spool2, intake.CodeStartExpired)
}

func TestANumberStartsOnce(t *testing.T) {
	runs := map[string]Origin{}
	p := asked(t, runs)
	made := p.clock()
	first := Origin{Creator: "a", Created: made, StartOnce: "job-1", StartBefore: made.Add(time.Hour)}
	other := first
	other.Creator = "b"
	runs[runA], runs[runB], runs[runC] = first, first, other
	c := p.open()
	codes := make([]error, 2)
	var both sync.WaitGroup
	for i, run := range []string{runA, runB} {
		both.Go(func() {
			_, codes[i] = c.Hello(t.Context(), intake.Keeper{Run: run, Number: 1}, intake.Hello{Spool: spool1})
		})
	}
	both.Wait()
	if (codes[0] == nil) == (codes[1] == nil) || !intake.IsCode(codes[0], intake.CodeStartUnknown) && !intake.IsCode(codes[1], intake.CodeStartUnknown) {
		t.Fatalf("one of two starts: %v, %v", codes[0], codes[1])
	}
	wantStart(t, c, runC, spool1, "") // the same number of somebody else
	loser := runA
	if codes[0] == nil {
		loser = runB
	}
	p.now.Store(made.Add(2 * time.Hour).UnixMicro())
	wantStart(t, c, loser, spool1, intake.CodeStartUnknown) // too late, but the number did start
	p.now.Store(made.Add(time.Hour + startKept - time.Second).UnixMicro())
	must(0, c.Expire(t.Context(), 0))
	var left int
	must(c.state.one("SELECT count(*) FROM starts", nil, &left))
	if left != 2 {
		t.Errorf("%d numbers are left after their 30 days less a second", left)
	}
	p.pass(2 * time.Second)
	must(0, c.Expire(t.Context(), 0))
	must(c.state.one("SELECT count(*) FROM starts", nil, &left))
	if left != 0 {
		t.Errorf("%d numbers are left after their 30 days", left)
	}
}

func TestACoreThatLostItsVolumePromisesNothing(t *testing.T) {
	runs := map[string]Origin{}
	p := asked(t, runs)
	made := p.clock()
	runs[runA] = Origin{Creator: "a", Created: made, StartBefore: made.Add(time.Hour)}
	runs[runB] = Origin{Creator: "a", Created: made}
	runs[runC] = Origin{Creator: "a", Created: made.Add(3 * time.Hour), StartBefore: made.Add(4 * time.Hour)}
	c := p.open()
	wantStart(t, c, runA, spool1, "")
	must(0, c.Close())
	p.options.Dir = filepath.Join(t.TempDir(), "another")
	p.now.Store(made.Add(2 * time.Hour).UnixMicro())
	c = p.open()
	wantStart(t, c, runA, spool2, intake.CodeStartUnknown)
	wantStart(t, c, runB, spool1, "") // it asked for nothing
	wantStart(t, c, runC, spool1, "")
}

func TestADatabaseOfTheVersionBefore(t *testing.T) {
	path := filepath.Join(t.TempDir(), "state")
	db := must(sql.Open("sqlite", path))
	must(db.Exec(stateSchema + "PRAGMA application_id = 1098269554; PRAGMA user_version = 2;"))
	must(0, db.Close())
	for range 2 {
		s := must(openState(path))
		var version int
		must(s.one("PRAGMA user_version", nil, &version))
		must(s.one("SELECT count(*) FROM starts", nil, new(int)))
		if version != stateVersion {
			t.Errorf("version %d", version)
		}
		must(0, s.db.Close())
	}
}
