package recordsqlite

import (
	"context"
	"database/sql"
	"encoding/hex"
	"errors"
	"iter"

	"github.com/iRavenIO/aviary/go/record"
)

// session is one connection inside one transaction. It is the [record.Tx] of a writer and the
// [record.Reader] of a check, whose connection cannot write.
type session struct {
	conn *sql.Conn
	// statements by their text. SQLite reads each text once.
	statements map[string]*sql.Stmt
}

var _ record.Tx = (*session)(nil)

func open(ctx context.Context, db *sql.DB) (*session, error) {
	conn, err := db.Conn(ctx)
	if err != nil {
		return nil, err
	}
	return &session{conn: conn, statements: map[string]*sql.Stmt{}}, nil
}

func (s *session) close() error {
	var err error
	for _, statement := range s.statements {
		err = errors.Join(err, statement.Close())
	}
	return errors.Join(err, s.conn.Close())
}

// idle is true when no transaction is open: a second BEGIN inside one fails.
func (s *session) idle() bool {
	if _, err := s.conn.ExecContext(context.Background(), "BEGIN"); err != nil {
		return false
	}
	_, err := s.conn.ExecContext(context.Background(), "ROLLBACK")
	return err == nil
}

// A transaction runs to its end whatever becomes of the caller, so no statement has his context.

func (s *session) statement(text string) (*sql.Stmt, error) {
	if known := s.statements[text]; known != nil {
		return known, nil
	}
	made, err := s.conn.PrepareContext(context.Background(), text)
	if err == nil {
		s.statements[text] = made
	}
	return made, err
}

func (s *session) exec(text string, values ...any) error {
	statement, err := s.statement(text)
	if err == nil {
		_, err = statement.ExecContext(context.Background(), values...)
	}
	return err
}

// one reads a row, or says that there is none.
func (s *session) one(text string, values []any, into ...any) (bool, error) {
	statement, err := s.statement(text)
	if err != nil {
		return false, err
	}
	err = statement.QueryRowContext(context.Background(), values...).Scan(into...)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	return err == nil, err
}

type scan func(into ...any) error

func many[T any](s *session, read func(scan) (T, error), text string, values ...any) iter.Seq2[T, error] {
	return func(yield func(T, error) bool) {
		var none T
		statement, err := s.statement(text)
		if err != nil {
			yield(none, err)
			return
		}
		rows, err := statement.QueryContext(context.Background(), values...)
		if err != nil {
			yield(none, err)
			return
		}
		defer func() { _ = rows.Close() }()
		for rows.Next() {
			value, err := read(rows.Scan)
			if !yield(value, err) || err != nil {
				return
			}
		}
		if err := rows.Err(); err != nil {
			yield(none, err)
		}
	}
}

func hashText(raw []byte) string { return "sha384:" + hex.EncodeToString(raw) }

func (s *session) Sender() (device string, err error) {
	_, err = s.one("SELECT id FROM sender", nil, &device)
	return device, err
}

func (s *session) SetSender(device string) error {
	return s.exec("INSERT INTO sender (one, id) VALUES (1, ?)", device)
}

const runColumns = "SELECT id, started, started_at, state, ended_at, beats, noted FROM runs"

func runOf(read scan) (record.RunRow, error) {
	var row record.RunRow
	err := read(&row.ID, &row.Started, &row.StartedAt, &row.State, &row.EndedAt, &row.Beats, &row.Noted)
	return row, err
}

func (s *session) Run(id string) (record.RunRow, bool, error) {
	for row, err := range many(s, runOf, runColumns+" WHERE id = ?", id) {
		return row, err == nil, err
	}
	return record.RunRow{}, false, nil
}

func (s *session) Runs() iter.Seq2[record.RunRow, error] {
	return many(s, runOf, runColumns+" ORDER BY key")
}

func (s *session) PutRun(r record.RunRow) error {
	return s.exec(`INSERT INTO runs (id, started, started_at, state, ended_at, beats, noted) VALUES (?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT (id) DO UPDATE SET started = excluded.started, started_at = excluded.started_at, state = excluded.state,
		ended_at = excluded.ended_at, beats = excluded.beats, noted = excluded.noted`,
		r.ID, r.Started, r.StartedAt, r.State, r.EndedAt, r.Beats, r.Noted)
}

const ofRun = " FROM records WHERE run = (SELECT key FROM runs WHERE id = ?)"

func (s *session) Head(run string) (seq int64, hash record.Hash, err error) {
	var raw []byte
	there, err := s.one("SELECT seq, hash"+ofRun+" ORDER BY seq DESC LIMIT 1", []any{run}, &seq, &raw)
	if err != nil || !there {
		return 0, hash, err
	}
	if len(raw) != len(hash) {
		return 0, hash, errors.New("recordsqlite: the newest record has no hash")
	}
	return seq, record.Hash(raw), nil
}

func (s *session) Records(run string, from int64) iter.Seq2[record.StoredRecord, error] {
	return many(s, func(read scan) (record.StoredRecord, error) {
		var out record.StoredRecord
		var raw []byte
		err := read(&out.Seq, &raw, &out.Bytes)
		out.Hash = hashText(raw)
		return out, err
	}, "SELECT seq, hash, bytes"+ofRun+" AND seq >= ? ORDER BY seq", run, from)
}

func (s *session) AddRecord(run string, seq int64, bytes []byte, hash record.Hash) error {
	return s.exec("INSERT INTO records (run, seq, hash, bytes) VALUES ((SELECT key FROM runs WHERE id = ?), ?, ?, ?)",
		run, seq, hash[:], bytes)
}

func (s *session) DeleteRun(run string) error {
	if err := s.exec("DELETE"+ofRun, run); err != nil {
		return err
	}
	return s.exec("DELETE FROM runs WHERE id = ?", run)
}

const entryColumns = "SELECT id, kind, run_id, ts, hash, prev, body FROM install"

func entryOf(read scan) (record.InstallEntry, error) {
	var e record.InstallEntry
	var hash, prev []byte
	err := read(&e.ID, &e.Kind, &e.RunID, &e.Ts, &hash, &prev, &e.Body)
	e.Hash, e.Prev = hashText(hash), hashText(prev)
	return e, err
}

func (s *session) LastEntry() (record.InstallEntry, bool, error) {
	for entry, err := range many(s, entryOf, entryColumns+" ORDER BY id DESC LIMIT 1") {
		return entry, err == nil, err
	}
	return record.InstallEntry{}, false, nil
}

func (s *session) Entries(q record.EntryQuery) iter.Seq2[record.InstallEntry, error] {
	text, values := entryColumns+" WHERE id >= ?", []any{q.From}
	if q.Kind != "" {
		text, values = text+" AND kind = ?", append(values, q.Kind)
	}
	if q.Run != "" {
		text, values = text+" AND run_id = ?", append(values, q.Run)
	}
	return many(s, entryOf, text+" ORDER BY id", values...)
}

func (s *session) AddEntry(e record.InstallEntry) error {
	hash, ok := record.ParseHash(e.Hash)
	prev, linked := record.ParseHash(e.Prev)
	if !ok || !linked {
		return errors.New("recordsqlite: an entry has two hashes")
	}
	return s.exec("INSERT INTO install (id, kind, run_id, ts, hash, prev, body) VALUES (?, ?, ?, ?, ?, ?, ?)",
		e.ID, e.Kind, e.RunID, e.Ts, hash[:], prev[:], e.Body)
}

func (s *session) Seals(run string, newestFirst bool) iter.Seq2[[]byte, error] {
	text := "SELECT body FROM seals WHERE run_id = ? ORDER BY id"
	if newestFirst {
		text += " DESC"
	}
	return many(s, bodyOf, text, run)
}

func bodyOf(read scan) ([]byte, error) {
	var body []byte
	err := read(&body)
	return body, err
}

func (s *session) SealsBetween(run string, after, last int64) iter.Seq2[[]byte, error] {
	return many(s, bodyOf, "SELECT body FROM seals WHERE run_id = ? AND seq > ? AND seq <= ? ORDER BY seq, id", run, after, last)
}

// AddSeal keeps what a seal claims beside it, to find it by. A seal without a seq has 0, and no reader finds it by that.
func (s *session) AddSeal(run string, signed []byte) error {
	var seq int64
	if value, err := record.Parse(signed, record.MaxLine); err == nil {
		seq, _ = value.Get("seq").Whole()
	}
	return s.exec("INSERT INTO seals (run_id, seq, body) VALUES (?, ?, ?)", run, seq, signed)
}
