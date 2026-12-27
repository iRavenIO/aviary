// Package recordsqlite keeps the log of a [record.Writer] in one SQLite file.
//
// A transaction is durable when [Store.Update] returns: SQLite works with a write-ahead log and
// synchronous=FULL, so each commit waits until the disk has it, on macOS with F_FULLFSYNC. [Open] asks
// SQLite for these settings again and refuses a file that did not take them.
//
// Several goroutines and several processes on one machine may write one file. They wait for each other.
// The file must lie on a disk of the machine: the write-ahead log does not work over a network.
package recordsqlite

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"time"

	"modernc.org/sqlite"

	"github.com/iRavenIO/aviary/go/record"
)

// lockWait is how long a transaction waits for the one of another process.
const lockWait = 30 * time.Second

// Store is a log in a file. It is a [record.Store].
type Store struct {
	write, read *sql.DB

	mu sync.Mutex
	// writer is the one connection that writes, or nil when there is none yet or the last one broke.
	writer *session
}

var _ record.Store = (*Store)(nil)

// readers is how many can read at one time. In a WAL each has its own view, and none holds the writer.
const readers = 8

// Open opens the file, and makes it when it is not there. Its folder must be there. Only the user of the
// program may read a new file.
func Open(path string) (*Store, error) {
	path, err := filepath.Abs(path)
	if err != nil {
		return nil, err
	}
	// SQLite would make the file with the rights of the umask. The two files beside it take its rights.
	file, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE, 0o600)
	if err != nil {
		return nil, err
	}
	if err := file.Close(); err != nil {
		return nil, err
	}
	write, err := sql.Open("sqlite", address(path, false))
	if err != nil {
		return nil, err
	}
	read, err := sql.Open("sqlite", address(path, true))
	if err != nil {
		return nil, errors.Join(err, write.Close())
	}
	write.SetMaxOpenConns(1)
	read.SetMaxOpenConns(readers)
	s := &Store{write: write, read: read}
	if err := s.prepare(path); err != nil {
		return nil, errors.Join(fmt.Errorf("recordsqlite: %s: %w", path, err), s.Close())
	}
	return s, nil
}

// The settings of every connection that writes, with the answer that SQLite gives when they hold.
var settings = []struct{ name, set, holds string }{
	{"journal_mode", "WAL", "wal"},
	// Each commit waits for the disk.
	{"synchronous", "FULL", "2"},
	// On macOS fsync leaves the data in the cache of the disk. Other systems pass over these two.
	{"fullfsync", "1", "1"},
	{"checkpoint_fullfsync", "1", "1"},
	{"foreign_keys", "1", "1"},
	// A deleted record is written over with zeros in the file.
	{"secure_delete", "1", "1"},
	{"trusted_schema", "0", "0"},
	{"cell_size_check", "1", "1"},
}

func address(path string, reads bool) string {
	query := url.Values{"_dqs": {"0"}}
	query.Add("_busy_timeout", strconv.FormatInt(lockWait.Milliseconds(), 10))
	for _, s := range settings {
		query.Add("_pragma", s.name+"("+s.set+")")
	}
	if reads {
		query.Add("_query_only", "1")
	}
	return (&url.URL{Scheme: "file", Path: path, RawQuery: query.Encode()}).String()
}

// prepare looks at the settings and makes the tables of a new file.
func (s *Store) prepare(path string) error {
	ctx := context.Background()
	err := s.transaction(ctx, func(w *session) error {
		for _, want := range settings {
			var got string
			if err := w.conn.QueryRowContext(ctx, "PRAGMA "+want.name).Scan(&got); err != nil {
				return err
			}
			if got != want.holds {
				return fmt.Errorf("the setting %s is %s and not %s", want.name, got, want.holds)
			}
		}
		var app, form, tables int64
		if err := w.conn.QueryRowContext(ctx, `SELECT a.application_id, v.user_version, (SELECT count(*) FROM sqlite_schema)
			FROM pragma_application_id a, pragma_user_version v`).Scan(&app, &form, &tables); err != nil {
			return err
		}
		switch {
		case app == application && form == version:
			return nil
		case app == application:
			return fmt.Errorf("the log has the form %d, and this program knows %d", form, version)
		case app != 0 || form != 0 || tables != 0:
			return errors.New("the file is a database of something else")
		}
		_, err := w.conn.ExecContext(ctx, fmt.Sprintf("%s\nPRAGMA application_id = %d; PRAGMA user_version = %d;", schema, application, version))
		return err
	})
	if err != nil {
		return err
	}
	// The file has a name after a loss of power only when its folder is on the disk too.
	folder, err := os.Open(filepath.Dir(path))
	if err != nil {
		return err
	}
	return errors.Join(folder.Sync(), folder.Close())
}

// Close waits for the transaction on its way and closes the file.
func (s *Store) Close() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	err := s.read.Close()
	if s.writer != nil {
		err = errors.Join(err, s.writer.close())
		s.writer = nil
	}
	return errors.Join(err, s.write.Close())
}

// Update is part of [record.Store]. The context can end the wait for a turn. Once f has run, the
// transaction is brought to its end, so the answer says what happened.
func (s *Store) Update(ctx context.Context, f func(record.Tx) error) error {
	return s.transaction(ctx, func(w *session) error { return f(w) })
}

func (s *Store) transaction(ctx context.Context, f func(*session) error) (err error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := ctx.Err(); err != nil {
		return err
	}
	if s.writer == nil {
		if s.writer, err = open(ctx, s.write); err != nil {
			return err
		}
	}
	w := s.writer
	// IMMEDIATE takes the lock of the writers now. Without it two processes could read the same newest
	// record, and the one that comes second would fail in the middle.
	if _, err := w.conn.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
		return err
	}
	done := false
	defer func() {
		if done {
			return
		}
		// SQLite takes some transactions back itself, for example on a full disk.
		if _, back := w.conn.ExecContext(context.Background(), "ROLLBACK"); back != nil && !w.idle() {
			// Nobody knows the state of this connection. Closing it takes everything back.
			s.writer = nil
			err = errors.Join(err, w.close())
		}
	}()
	if err := f(w); err != nil {
		return err
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	_, err = w.conn.ExecContext(context.Background(), "COMMIT")
	done = err == nil
	return err
}

// View is part of [record.Store].
func (s *Store) View(ctx context.Context, f func(record.Reader) error) error {
	r, err := open(ctx, s.read)
	if err != nil {
		return err
	}
	if _, err = r.conn.ExecContext(ctx, "BEGIN"); err == nil {
		// The state is the one at the first read.
		if err = r.conn.QueryRowContext(ctx, "SELECT 1 FROM sqlite_schema LIMIT 1").Scan(new(int)); err == nil {
			err = f(r)
		}
		_, back := r.conn.ExecContext(context.Background(), "ROLLBACK")
		err = errors.Join(err, back)
	}
	return errors.Join(err, r.close())
}

// IsFull is true for an error of a disk, or of a quota, that has no room.
func IsFull(err error) bool {
	const full = 13 // SQLITE_FULL
	var failed *sqlite.Error
	return errors.As(err, &failed) && failed.Code()&0xFF == full
}
