package core

import (
	"context"
	"database/sql"
	"errors"
	"slices"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
)

// The results and the saved states of a run stay for [Options.ResultDays] after its end, and what was sent into it goes at
// its end. Records and bodies stay until somebody removes the run.
//
// The time is counted down and never compared with a date. A clock that jumps moves no end, forward or back, and a volume
// that comes from a backup keeps its files longer and never shorter.

// mostPassed is the longest time that one count takes off. A core that was away for longer cannot tell a long rest from a
// clock that is wrong, so the files stay for longer.
const mostPassed = 24 * time.Hour

// mostReading is how long somebody may read one file. Then the read ends, so that a slow one holds no expiry back for ever.
const mostReading = 6 * time.Hour

var errSlow = errors.New("core: the file was read for too long")

// readers counts who reads files of a run now.
type readers struct {
	mu   sync.Mutex
	runs map[string]int
	most time.Duration // in place of mostReading, for a test
}

func (r *readers) add(run string, n int) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.runs == nil {
		r.runs = map[string]int{}
	}
	if r.runs[run] += n; r.runs[run] == 0 {
		delete(r.runs, run)
	}
}

// counting is one count at a time. begun: this start of the core has counted already.
type counting struct {
	mu    sync.Mutex
	begun bool
}

// Expire counts the time that has passed since the last call and takes away what is over. The caller measures passed with a
// clock that does not jump; for the time between two starts the core looks at its own clock. A run that lives loses nothing,
// and one whose files somebody reads is left for the next call.
func (c *Core) Expire(ctx context.Context, passed time.Duration) error {
	leave, err := c.enter()
	if err != nil {
		return err
	}
	defer leave()
	c.counting.mu.Lock()
	defer c.counting.mu.Unlock()
	now := c.Now()
	if !c.counting.begun {
		var counted int64
		if _, err := c.state.one("SELECT counted FROM core", nil, &counted); err != nil {
			return err
		}
		if counted != 0 {
			passed = now.Sub(time.UnixMicro(counted))
		}
	}
	passed = min(max(passed, 0), mostPassed)
	whole := (time.Duration(c.ResultDays) * 24 * time.Hour).Microseconds()
	// With fewer days than before, what is left becomes less; with more it does not grow.
	if err := c.state.change(func(tx *sql.Tx) error {
		if _, err := tx.Exec("UPDATE runs SET left = max(0, min(left, ?) - ?) WHERE left >= 0", whole, passed.Microseconds()); err != nil {
			return err
		}
		if _, err := tx.Exec("DELETE FROM starts WHERE until < ?", now.UnixMicro()); err != nil {
			return err
		}
		_, err := tx.Exec("UPDATE core SET counted = ?", now.UnixMicro())
		return err
	}); err != nil {
		return err
	}
	c.counting.begun = true
	runs, err := c.state.texts("SELECT id FROM runs WHERE going = 0 AND EXISTS (SELECT 1 FROM objects WHERE run = runs.id AND sha256 = '')")
	for _, run := range runs {
		if ctx.Err() != nil {
			return errors.Join(err, ctx.Err())
		}
		err = errors.Join(err, c.expire(context.WithoutCancel(ctx), run, whole))
	}
	return err
}

func (c *Core) expire(ctx context.Context, run string, whole int64) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	row, there, err := c.state.run(run)
	if err != nil || !there || row.going {
		return err
	}
	if row.sender == c.sender {
		// A run of an older sender cannot go on, whatever its log says.
		if known, _, err := c.inLog(ctx, run); err != nil || known.State == "" {
			return err
		}
	}
	c.readers.mu.Lock()
	defer c.readers.mu.Unlock()
	if c.readers.runs[run] > 0 {
		return nil
	}
	if err := c.expired(ctx, run, "uploads", "", intake.FileUpload); err != nil {
		return err
	}
	var left int64
	if _, err := c.state.one("SELECT left FROM runs WHERE id = ?", []any{run}, &left); err != nil {
		return err
	}
	switch {
	case left < 0:
		return c.state.exec("UPDATE runs SET left = ? WHERE id = ?", whole, run)
	case left > 0:
		return nil
	}
	// A keeper that comes later may still bring a file. Then the count begins anew.
	// Once somebody had the results removed, a late file goes with the next count.
	return c.expired(ctx, run, "results", `left = CASE WHEN expired = 1 AND said != x'' THEN 0 ELSE -1 END,
		said = CASE WHEN expired = 1 THEN said ELSE x'' END, expired = 1`, intake.FileResult, intake.FileState)
}

// expired records what goes and then takes it away. After a stop between the two the entry comes a second time, and what
// went without an entry does not exist. The caller has c.mu and c.readers.mu.
func (c *Core) expired(ctx context.Context, run, what, also string, kinds ...string) error {
	counted, bytes, err := c.count(run, kinds...)
	if err != nil || len(counted) == 0 {
		return err
	}
	if err := c.signed(func(w *record.Writer) error { return w.NoteExpired(ctx, run, what, int64(len(counted)), bytes) }); err != nil {
		c.failed(err)
		return err
	}
	_, _, err = c.takeAway(run, func(o object) bool { return counted[o.id] }, also)
	return err
}

// count gives the files of the kinds. Only what an entry counts goes: a file can come between the two.
func (c *Core) count(run string, kinds ...string) (counted map[string]bool, bytes int64, err error) {
	key, _, err := c.runKey(run)
	if err != nil {
		return nil, 0, err
	}
	files, err := objects(c.state.db, key, run, "run = ? AND sha256 = ''", run)
	if err != nil {
		return nil, 0, err
	}
	counted = map[string]bool{}
	for _, file := range files {
		if slices.Contains(kinds, file.Kind) {
			counted[file.id] = true
			bytes += file.Size
		}
	}
	return counted, bytes, nil
}
