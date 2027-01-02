package core

import (
	"crypto/hmac"
	"crypto/sha512"
	"database/sql"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
)

// startKept is how long the number of a start is kept, from the start or from the time until which it was allowed.
const startKept = 30 * 24 * time.Hour

var (
	errStartExpired = &intake.Fault{Code: intake.CodeStartExpired, Message: "the time to start this run is over, and it never started"}
	errStartUnknown = &intake.Fault{Code: intake.CodeStartUnknown, Message: "the work of this run may have run already"}
)

// mayBegin lets the first keeper of a run speak, unless the run must not start any more. The program of a run starts only
// after this answer, so what it writes is on the disk before anything runs. A run without StartBefore and StartOnce
// is held only against its own id: see ensure and speaks. The caller has c.mu.
func (c *Core) mayBegin(row runRow, spool string) error {
	text, err := c.originText(row.id)
	if err != nil {
		return err
	}
	origin, err := originOf(text)
	if err != nil {
		return err
	}
	now, asked := c.Now(), !origin.StartBefore.IsZero() || origin.StartOnce != ""
	if asked {
		var lost int64
		if _, err := c.state.one("SELECT lost FROM core", nil, &lost); err != nil {
			return err
		}
		if origin.Created.UnixMicro() < lost {
			return errStartUnknown // what this core lost can be the start of this run
		}
	}
	expired := false
	err = c.state.change(func(tx *sql.Tx) error {
		if origin.StartOnce != "" {
			var used int
			if err := tx.QueryRow("SELECT count(*) FROM starts WHERE number = ?", c.startNumber(origin)).Scan(&used); err != nil {
				return err
			}
			if used > 0 {
				return errStartUnknown
			}
		}
		if expired = !origin.StartBefore.IsZero() && !now.Before(origin.StartBefore); expired {
			_, err := tx.Exec("UPDATE runs SET late = 1 WHERE id = ?", row.id)
			return err
		}
		if origin.StartOnce != "" {
			until := now
			if origin.StartBefore.After(now) {
				until = origin.StartBefore
			}
			if _, err := tx.Exec("INSERT INTO starts (number, run, until) VALUES (?, ?, ?)", c.startNumber(origin), row.id, until.Add(startKept).UnixMicro()); err != nil {
				return err
			}
		}
		_, err := tx.Exec("UPDATE runs SET keeper = 1, spool = ?, heard = ? WHERE id = ?", spool, now.UnixMicro(), row.id)
		return err
	})
	if err == nil && expired {
		return errStartExpired
	}
	return err
}

// late is true for a run that was told that its time is over. That stays so, whatever the clock says later.
func (c *Core) late(run string) (late bool, err error) {
	_, err = c.state.one("SELECT late FROM runs WHERE id = ?", []any{run}, &late)
	return late, err
}

// startNumber hides who asked for what. The creator is in it, so the same number of somebody else is another one.
func (c *Core) startNumber(o Origin) []byte {
	mac := hmac.New(sha512.New384, c.startsKey)
	// The canonical form of two texts. It cannot fail: the strings came out of one.
	text, _ := record.ObjectValue(record.Field("creator", record.TextValue(o.Creator)), record.Field("number", record.TextValue(o.StartOnce))).Canonical()
	_, _ = mac.Write(text)
	return mac.Sum(nil)
}
