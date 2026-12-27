package core

import (
	"context"
	"database/sql"
	"errors"
	"net/url"
	"time"
)

// The databases overwrite what is deleted. Until a checkpoint their write-ahead logs still have it, and the file
// itself has the old page. A purge brings both to their end after a deletion. A reader can be in the way, so it is
// tried until it is done.
type purge struct{ wake chan struct{} }

const purgeRetry = 250 * time.Millisecond

func (c *Core) purgeSoon() {
	select {
	case c.purge.wake <- struct{}{}:
	default:
	}
}

func (c *Core) purgeLoop(ctx context.Context) {
	for {
		select {
		case <-ctx.Done():
			return
		case <-c.purge.wake:
		}
		told := false
		for {
			done := true
			for _, path := range []string{c.path(dirSenders, c.sender, fileLog), c.path(fileState)} {
				is, err := truncateLog(ctx, path)
				if err != nil && ctx.Err() == nil && !told {
					told = true
					c.trouble("what was deleted is still in the write-ahead log, and it is tried again", err)
				}
				done = done && is
			}
			if done {
				break
			}
			select {
			case <-ctx.Done():
				return
			case <-time.After(purgeRetry):
			}
		}
	}
}

// truncateLog moves the write-ahead log of a database into its file and makes it empty. False: somebody was in the
// way.
func truncateLog(ctx context.Context, path string) (bool, error) {
	query := url.Values{"_busy_timeout": {"100"}, "_pragma": {"synchronous(FULL)", "fullfsync(1)", "checkpoint_fullfsync(1)", "secure_delete(1)"}}
	db, err := sql.Open("sqlite", (&url.URL{Scheme: "file", Path: path, RawQuery: query.Encode()}).String())
	if err != nil {
		return false, err
	}
	db.SetMaxOpenConns(1)
	var busy, pages, moved int64
	err = db.QueryRowContext(ctx, "PRAGMA wal_checkpoint(TRUNCATE)").Scan(&busy, &pages, &moved)
	return err == nil && busy == 0, errors.Join(err, db.Close())
}
