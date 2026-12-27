package core

import (
	"cmp"
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/base64"
	"errors"
	"math"
	"os"

	"github.com/iRavenIO/aviary/go/record"
)

// ErrOldSender: the run is in the log of a sender from before a restore. That log is not written any more.
var ErrOldSender = errors.New("core: the run belongs to an older sender")

// own gives the row of a run of this sender. The caller has c.mu, and the last step is settled after it.
func (c *Core) own(ctx context.Context, run string) (runRow, error) {
	row, there, err := c.state.run(run)
	switch {
	case err != nil:
		return row, err
	case !there || row.going:
		return row, record.ErrNoRun
	case row.sender != c.sender:
		return row, ErrOldSender
	}
	return row, c.settle(ctx, run)
}

// RaiseQuota gives a run another quota. With more than it uses, the run is not cut off any more. The log of the run
// says who did it.
func (c *Core) RaiseQuota(ctx context.Context, run string, quota int64, actor record.Actor) error {
	if err := actor.Check(); err != nil {
		return err
	}
	if quota < 1 || quota > 1<<53-1 {
		return errors.New("core: a quota is a number of bytes from 1")
	}
	leave, err := c.enter()
	if err != nil {
		return err
	}
	defer leave()
	ctx = context.WithoutCancel(ctx)
	c.mu.Lock()
	defer c.mu.Unlock()
	if _, err := c.own(ctx, run); err != nil {
		return err
	}
	// The record comes first: what cannot be recorded does not happen.
	if err := c.note(ctx, run, func(ctx context.Context, w *record.Writer) error {
		_, err := w.Append(ctx, run, quotaEvent("The quota of stored bytes was changed", "ok", quota, &actor))
		return err
	}); err != nil {
		return err
	}
	c.space.mu.Lock()
	r, err := c.room(run)
	if err != nil {
		c.space.mu.Unlock()
		return err
	}
	cut := r.used > quota
	c.space.mu.Unlock()
	if err := c.state.exec("UPDATE runs SET quota = ?, cut = ? WHERE id = ?", quota, cut, run); err != nil {
		return err
	}
	c.space.mu.Lock()
	r.quota, r.cut = quota, cut
	c.space.mu.Unlock()
	return nil
}

// Interrupt closes a run that has no keeper and gets none. The keeper it had is refused from now on, also when it
// comes back.
func (c *Core) Interrupt(ctx context.Context, run, why string) error {
	leave, err := c.enter()
	if err != nil {
		return err
	}
	defer leave()
	ctx = context.WithoutCancel(ctx)
	c.mu.Lock()
	defer c.mu.Unlock()
	row, err := c.own(ctx, run)
	if err != nil {
		return err
	}
	if known, _, err := c.inLog(ctx, run); err != nil {
		return err
	} else if known.State != "" {
		return record.ErrRunEnded
	}
	if err := c.state.exec("UPDATE runs SET keeper = min(keeper + 1, ?), spool = '' WHERE id = ?", noKeeper, run); err != nil {
		return err
	}
	lost := &record.Loss{What: "batch", Count: 1, FromTs: cmp.Or(row.heard, c.Now().UnixMicro()), Reason: why}
	return c.note(ctx, run, func(ctx context.Context, w *record.Writer) error { return w.Interrupt(ctx, run, lost) })
}

// mostReason is enough for 500 characters of any kind.
const mostReason = 2048

// Hear keeps a run of which only the place has spoken, so that it can be closed and read.
func (c *Core) Hear(ctx context.Context, run string) error {
	from, err := c.origin(ctx, run)
	if err != nil {
		return err
	}
	leave, err := c.enter()
	if err != nil {
		return err
	}
	defer leave()
	c.mu.Lock()
	defer c.mu.Unlock()
	_, err = c.ensure(context.WithoutCancel(ctx), run, from)
	return err
}

// noKeeper is the number above that of every keeper.
const noKeeper = math.MaxInt32

// NeverBegan closes a run that the place ended before any program ran: the log gets the end that the place names, marked as
// the core's word for it, and no keeper of the run is heard again. It is for the one who reads the place, and no call of a
// person leads here. A run whose log has the start is [record.ErrRunLives].
func (c *Core) NeverBegan(ctx context.Context, run string, end record.End) error {
	leave, err := c.enter()
	if err != nil {
		return err
	}
	defer leave()
	ctx = context.WithoutCancel(ctx)
	if err := c.shutOut(ctx, run); err != nil {
		return err
	}
	if err := c.betweenShutAndEnd(); err != nil {
		return err
	}
	// Nobody can take the files of such a run, and no keeper brings more of them.
	if err := c.removeFiles(ctx, run); err != nil {
		return err
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.note(ctx, run, func(ctx context.Context, w *record.Writer) error {
		_, err := w.PlaceEnd(ctx, run, end)
		return err
	})
}

// shutOut refuses every keeper of a run whose log has no start and no end, for good. Then nothing of the run can begin.
func (c *Core) shutOut(ctx context.Context, run string) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if _, err := c.own(ctx, run); err != nil {
		return err
	}
	if known, _, err := c.inLog(ctx, run); err != nil {
		return err
	} else if known.State != "" {
		return record.ErrRunEnded
	} else if known.Started {
		return record.ErrRunLives
	}
	return c.state.exec("UPDATE runs SET keeper = ?, spool = '' WHERE id = ?", noKeeper, run)
}

func (c *Core) betweenShutAndEnd() error {
	if c.between == nil {
		return nil
	}
	return c.between()
}

func (c *Core) removeFiles(ctx context.Context, run string) error {
	files, err := c.List(ctx, run)
	for _, file := range files {
		err = errors.Join(err, c.Remove(ctx, run, file.Kind, file.Name))
	}
	return err
}

// Deletion says by which right a run is deleted, by whom and why. The caller has checked the right.
type Deletion struct {
	Right, Reason string
	Actor         record.Actor
}

// Delete takes the records of an ended run, its bodies and its files away, and leaves a tombstone. Who did it and why stand
// encrypted beside the log, and the tombstone has their digest. The key of the run goes too, so a copy of an encrypted file that stayed somewhere opens only with
// a backup from before. What the run stored in the clear in the log's file is written over with zeros.
func (c *Core) Delete(ctx context.Context, run string, d Deletion) error {
	if d.Right == "" || d.Reason == "" || len(d.Reason) > mostReason {
		return errors.New("core: a deletion has its right and a reason of at most 2048 bytes")
	}
	if err := d.Actor.Check(); err != nil {
		return err
	}
	leave, err := c.enter()
	if err != nil {
		return err
	}
	defer leave()
	ctx = context.WithoutCancel(ctx)
	c.mu.Lock()
	defer c.mu.Unlock()
	if _, err := c.own(ctx, run); err != nil {
		return err
	}
	if known, _, err := c.inLog(ctx, run); err != nil {
		return err
	} else if known.State == "" {
		return record.ErrRunLives
	}
	actor := []record.Member{record.Field("kind", record.TextValue(d.Actor.Kind)), record.Field("vouched_by", record.TextValue(d.Actor.VouchedBy))}
	if d.Actor.ID != "" {
		actor = append(actor, record.Field("id", record.TextValue(d.Actor.ID)))
	}
	if d.Actor.VoucherID != "" {
		actor = append(actor, record.Field("voucher_id", record.TextValue(d.Actor.VoucherID)))
	}
	salt := make([]byte, 32)
	_, _ = rand.Read(salt) // it never fails
	said, err := record.ObjectValue(record.Field("actor", record.ObjectValue(actor...)), record.Field("reason", record.TextValue(d.Reason)),
		record.Field("salt", record.TextValue(base64.StdEncoding.EncodeToString(salt)))).Canonical()
	if err != nil {
		return err
	}
	if err := c.state.exec("UPDATE runs SET going = 1, said = ? WHERE id = ?", c.wrap.Wrap(said, saidText(run)), run); err != nil {
		return err
	}
	ctx = with(ctx, about{run: run, tombstone: []record.Member{record.Field("said", record.TextValue(digestOfSaid(said)))}})
	if err := c.signed(func(w *record.Writer) error { return w.Delete(ctx, run, d.Right) }); err != nil {
		c.failed(err)
		// The log says whether the run is gone. When it is not, everything stays.
		return errors.Join(err, c.finishDeletion(ctx, run))
	}
	return c.finishDeletion(ctx, run)
}

// saidLabel begins what the digest of a tombstone is counted over, so that it stands for nothing else.
const saidLabel = "aviary-tombstone-said/v1\n"

// digestOfSaid stands for who removed a run and why. The text has 32 random bytes in it: without them somebody who has the
// log of another run could try names and reasons until one fits.
func digestOfSaid(said []byte) string {
	return "sha384:" + record.DigestOf(append([]byte(saidLabel), said...)).SHA384
}

func saidText(run string) string { return "aviary-store/v1 said " + run }

func readSaid(said []byte) (by record.Actor, reason string, err error) {
	value, err := record.Parse(said, record.MaxLine)
	if err != nil {
		return by, "", err
	}
	actor := value.Get("actor")
	for name, to := range map[string]*string{"kind": &by.Kind, "id": &by.ID, "vouched_by": &by.VouchedBy, "voucher_id": &by.VoucherID} {
		*to, _ = actor.Get(name).Text()
	}
	reason, _ = value.Get("reason").Text()
	return by, reason, by.Check()
}

// finishDeletions brings what a stop interrupted to its end.
func (c *Core) finishDeletions(ctx context.Context) error {
	runs, err := c.state.texts("SELECT id FROM runs WHERE going = 1")
	for _, run := range runs {
		err = errors.Join(err, c.finishDeletion(ctx, run))
	}
	return err
}

func (c *Core) finishDeletion(ctx context.Context, run string) error {
	known, _, err := c.inLog(ctx, run)
	if err != nil {
		return err
	}
	if known.ID != "" {
		return c.state.exec("UPDATE runs SET going = 0, said = x'' WHERE id = ?", run)
	}
	// The one who created the run may hear later that it was removed. Everybody else hears that it never was.
	origin, err := c.originText(run)
	if err != nil {
		return err
	}
	var ids []string
	err = c.state.change(func(tx *sql.Tx) error {
		ids = nil
		rows, err := tx.Query("SELECT id FROM objects WHERE run = ?", run)
		if err != nil {
			return err
		}
		defer func() { _ = rows.Close() }()
		for rows.Next() {
			var id string
			if err := rows.Scan(&id); err != nil {
				return err
			}
			ids = append(ids, id)
		}
		if err := errors.Join(rows.Err(), rows.Close()); err != nil {
			return err
		}
		if _, err := tx.Exec("INSERT OR REPLACE INTO removed (run, origin, said) SELECT id, ?, said FROM runs WHERE id = ?", c.wrap.Wrap(origin, removedText(run)), run); err != nil {
			return err
		}
		_, err = tx.Exec("DELETE FROM runs WHERE id = ?", run)
		return err
	})
	if err != nil {
		return err
	}
	c.forgetRoom(run)
	for _, id := range ids {
		c.drop(id)
	}
	c.purgeSoon()
	return nil
}

// roomForCopy refuses a copy that would fill the disk that the runs need.
func (c *Core) roomForCopy(path string) error {
	size := int64(0)
	for _, name := range []string{path, path + "-wal"} {
		if info, err := os.Stat(name); err == nil {
			size += info.Size()
		}
	}
	return c.roomBeside(size)
}
