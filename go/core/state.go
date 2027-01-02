package core

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"net/url"
	"os"
	"strings"

	"github.com/iRavenIO/aviary/go/record"
	_ "modernc.org/sqlite" // the driver "sqlite"
)

// state is the core's own database beside the log: which keeper has a run, how far its items came, the wrapped
// keys and the list of the stored files. It is no evidence. The log is, and where the two could differ after a
// stop, the log decides (see settle).
type state struct{ db *sql.DB }

const (
	stateApplication = 0x41764372 // "AvCr"
	stateVersion     = 3
)

const stateSchema = `
CREATE TABLE core (
	one INTEGER PRIMARY KEY CHECK (one = 1),
	sender TEXT NOT NULL,
	-- boot is the start whose mark is outside; next_boot is the one that is being written there.
	boot TEXT NOT NULL,
	next_boot TEXT NOT NULL,
	-- restored: this volume was made from a backup.
	restored INTEGER NOT NULL,
	key_check BLOB NOT NULL,
	-- seal_keys is the fingerprint of the seal keys, wrapped with the key of the store.
	seal_keys BLOB NOT NULL,
	-- counted is the clock at the last count of what is left, and 0 before the first.
	counted INTEGER NOT NULL DEFAULT 0
) STRICT;
CREATE TABLE senders (id TEXT PRIMARY KEY, previous TEXT NOT NULL) STRICT;
CREATE TABLE runs (
	id TEXT PRIMARY KEY,
	sender TEXT NOT NULL,
	key BLOB NOT NULL,
	keeper INTEGER NOT NULL,
	spool TEXT NOT NULL,
	quota INTEGER NOT NULL,
	used INTEGER NOT NULL,
	cut INTEGER NOT NULL,
	heard INTEGER NOT NULL,
	going INTEGER NOT NULL,
	-- made is when the core first heard of the run. origin says who created it, and shown is the run as the
	-- place showed it last; both are wrapped with the key of the run.
	made INTEGER NOT NULL,
	-- beat is the interval of the heartbeats in seconds, from the start marker.
	beat INTEGER NOT NULL DEFAULT 60,
	origin BLOB NOT NULL,
	shown BLOB NOT NULL,
	-- said is who removes the run and why, from before its tombstone, as in removed. Empty before.
	said BLOB NOT NULL DEFAULT x'',
	-- left is for how many microseconds the files of the ended run stay; below 0 nobody counts yet. expired: such
	-- files were taken away.
	left INTEGER NOT NULL DEFAULT -1,
	expired INTEGER NOT NULL DEFAULT 0
) STRICT;
-- What stays of a run whose records were removed: who created it, and who removed it and why. Both are wrapped with the
-- key of the store. The tombstone has a digest of the second one, because it goes into the exports of other runs.
CREATE TABLE removed (run TEXT PRIMARY KEY, origin BLOB NOT NULL, said BLOB NOT NULL) STRICT;
-- A step is the items of one transaction of the log. It is written before that transaction. before is the seq of
-- the newest record then, so the log itself says afterwards whether the transaction was kept.
CREATE TABLE steps (
	run TEXT NOT NULL REFERENCES runs (id) ON DELETE CASCADE,
	keeper INTEGER NOT NULL,
	first INTEGER NOT NULL,
	count INTEGER NOT NULL,
	before INTEGER NOT NULL,
	closes INTEGER NOT NULL,
	done INTEGER NOT NULL,
	PRIMARY KEY (run, keeper, first)
) STRICT;
CREATE UNIQUE INDEX steps_open ON steps (run) WHERE done = 0;
-- An object is an encrypted file in the folder objects, with its id as its name. sha256 and sha384 are only there for a body.
CREATE TABLE objects (
	id TEXT PRIMARY KEY,
	run TEXT NOT NULL REFERENCES runs (id) ON DELETE CASCADE,
	sha256 TEXT NOT NULL,
	sha384 TEXT NOT NULL,
	stored INTEGER NOT NULL,
	key BLOB NOT NULL,
	about BLOB NOT NULL
) STRICT;
CREATE INDEX objects_run ON objects (run);
CREATE UNIQUE INDEX objects_body ON objects (run, sha256) WHERE sha256 != '';
`

// stateFrom2 comes after stateSchema, and alone for a database of version 2.
const stateFrom2 = `
-- lost is when this core last began anew because its volume had lost something, and 0 when it never did.
ALTER TABLE core ADD COLUMN lost INTEGER NOT NULL DEFAULT 0;
-- late: the run was told that its time to start is over.
ALTER TABLE runs ADD COLUMN late INTEGER NOT NULL DEFAULT 0;
-- A start is a number that a request named and that is used up. number is a MAC over the creator and the number. It stays
-- until the time until, also when the records of the run are removed.
CREATE TABLE starts (number BLOB PRIMARY KEY, run TEXT NOT NULL, until INTEGER NOT NULL) STRICT;
`

// openState opens the database, and makes it when it is not there.
func openState(path string) (*state, error) {
	file, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE, 0o600)
	if err != nil {
		return nil, err
	}
	if err := file.Close(); err != nil {
		return nil, err
	}
	// The same settings as the log's: each commit waits for the disk.
	settings := []struct{ name, set, holds string }{{"journal_mode", "WAL", "wal"}, {"synchronous", "FULL", "2"}, {"fullfsync", "1", "1"},
		{"checkpoint_fullfsync", "1", "1"}, {"foreign_keys", "1", "1"}, {"secure_delete", "1", "1"}, {"trusted_schema", "0", "0"}, {"cell_size_check", "1", "1"}}
	query := url.Values{"_dqs": {"0"}, "_txlock": {"immediate"}, "_busy_timeout": {"30000"}}
	for _, s := range settings {
		query.Add("_pragma", s.name+"("+s.set+")")
	}
	db, err := sql.Open("sqlite", (&url.URL{Scheme: "file", Path: path, RawQuery: query.Encode()}).String())
	if err != nil {
		return nil, err
	}
	// One connection: everything here is short, and nobody waits for the log while he holds it.
	db.SetMaxOpenConns(1)
	s := &state{db: db}
	err = s.change(func(tx *sql.Tx) error {
		for _, want := range settings {
			var got string
			if err := tx.QueryRow("PRAGMA " + want.name).Scan(&got); err != nil {
				return err
			}
			if got != want.holds {
				return fmt.Errorf("the setting %s is %s and not %s", want.name, got, want.holds)
			}
		}
		var app, version, tables int64
		if err := tx.QueryRow(`SELECT a.application_id, v.user_version, (SELECT count(*) FROM sqlite_schema)
			FROM pragma_application_id a, pragma_user_version v`).Scan(&app, &version, &tables); err != nil {
			return err
		}
		switch {
		case app == stateApplication && version == stateVersion:
			return nil
		case app == stateApplication && version == 2:
			_, err := tx.Exec(fmt.Sprintf("%s\nPRAGMA user_version = %d;", stateFrom2, stateVersion))
			return err
		case app != 0 || version != 0 || tables != 0:
			return fmt.Errorf("the database is of something else, or of the form %d and not %d", version, stateVersion)
		}
		_, err := tx.Exec(fmt.Sprintf("%s%s\nPRAGMA application_id = %d; PRAGMA user_version = %d;", stateSchema, stateFrom2, stateApplication, stateVersion))
		return err
	})
	if err != nil {
		return nil, errors.Join(fmt.Errorf("core: %s: %w", path, err), db.Close())
	}
	return s, nil
}

// change runs f in one transaction, which is durable when change returns without an error.
func (s *state) change(f func(*sql.Tx) error) error {
	tx, err := s.db.BeginTx(context.Background(), nil)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()
	if err := f(tx); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *state) exec(text string, values ...any) error {
	return s.change(func(tx *sql.Tx) error {
		_, err := tx.Exec(text, values...)
		return err
	})
}

// one reads a row. False: there is none.
func (s *state) one(text string, values []any, into ...any) (bool, error) {
	err := s.db.QueryRow(text, values...).Scan(into...)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	return err == nil, err
}

// runRow is a run as the core knows it beside the log.
type runRow struct {
	id, sender, spool string
	key               []byte
	keeper, quota     int64
	used, heard       int64
	cut, going        bool
}

const runColumns = "SELECT id, sender, key, keeper, spool, quota, used, cut, heard, going FROM runs"

func (s *state) run(id string) (runRow, bool, error) {
	var r runRow
	there, err := s.one(runColumns+" WHERE id = ?", []any{id}, &r.id, &r.sender, &r.key, &r.keeper, &r.spool, &r.quota, &r.used, &r.cut, &r.heard, &r.going)
	return r, there, err
}

type ownRow struct {
	sender, boot, nextBoot string
	restored               bool
	keyCheck, sealKeys     []byte
}

func (s *state) own() (ownRow, bool, error) {
	var r ownRow
	there, err := s.one("SELECT sender, boot, next_boot, restored, key_check, seal_keys FROM core", nil, &r.sender, &r.boot, &r.nextBoot, &r.restored, &r.keyCheck, &r.sealKeys)
	if there && !isSender(r.sender) {
		return r, there, errors.New("core: the sender in the database is no sender")
	}
	return r, there, err
}

// senders gives the ids of all senders, the oldest first. They become parts of a path.
func (s *state) senders() ([]string, error) {
	ids, err := s.texts("SELECT id FROM senders ORDER BY rowid")
	for _, id := range ids {
		if !isSender(id) {
			return nil, errors.New("core: a sender in the database is no sender")
		}
	}
	return ids, err
}

func isSender(id string) bool { return len(id) == 36 && isID(strings.ReplaceAll(id, "-", "")) }

// texts reads one column.
func (s *state) texts(text string, values ...any) ([]string, error) {
	rows, err := s.db.Query(text, values...)
	if err != nil {
		return nil, err
	}
	defer func() { _ = rows.Close() }()
	var out []string
	for rows.Next() {
		var one string
		if err := rows.Scan(&one); err != nil {
			return nil, err
		}
		out = append(out, one)
	}
	return out, rows.Err()
}

// logStore is the store of a Writer with what the core has to see and to refuse in the same transaction. Its
// fields are of the one transaction that the Writer has open: a Writer has one at a time.
type logStore struct {
	record.Store
	core *Core

	about   about
	failed  error
	written int64
	// open is the transaction that several calls of a Writer share: see [Core.together].
	open *logTx
}

// about is what a call of the core tells the store about its transaction.
type about struct {
	// run is whose parts of records move to the store of bodies.
	run string
	// written gets the bytes of the records.
	written *int64
	// tombstone are members for the entry of a deletion (section 9 of the contract).
	tombstone []record.Member
}

type aboutKey struct{}

func with(ctx context.Context, a about) context.Context { return context.WithValue(ctx, aboutKey{}, a) }

// sealRefused says that a seal must not be made, because the log does not hold what was sealed before.
type sealRefused struct{ why string }

func (e *sealRefused) Error() string { return "core: not sealed: " + e.why }

func (s *logStore) Update(ctx context.Context, f func(record.Tx) error) error {
	if s.open != nil {
		return f(s.open)
	}
	s.about, _ = ctx.Value(aboutKey{}).(about)
	s.failed, s.written = nil, 0
	tx := &logTx{store: s, heads: map[string]Head{}}
	err := s.Store.Update(ctx, func(inner record.Tx) error {
		tx.Tx = inner
		if err := f(tx); err != nil {
			return errors.Join(err, s.failed)
		}
		// The Writer takes a part that was not kept for an event that cannot be recorded. Here it is a disk
		// that failed, and that must stop the write.
		return s.failed
	})
	if err != nil {
		return err
	}
	if s.about.written != nil {
		*s.about.written += s.written
	}
	s.core.marker.move(tx.heads, tx.gone)
	s.core.news.tell(append(tx.changed, tx.gone...))
	return nil
}

// Keep is part of [record.Blobs]: it keeps the parts of a record that moved out of it.
func (s *logStore) Keep(digest record.Digest, content []byte) error {
	stored, err := s.core.keepPart(s.about.run, digest, content)
	if err != nil {
		s.failed = err
	}
	s.written += stored
	return err
}

type logTx struct {
	record.Tx
	store *logStore
	heads map[string]Head
	gone  []string
	// changed are the runs with a new record.
	changed []string
	// ending is the run whose end this transaction writes. It needs no mark any more.
	ending string
}

func (t *logTx) AddRecord(run string, seq int64, bytes []byte, hash record.Hash) error {
	t.store.written += int64(len(bytes))
	if n := len(t.changed); n == 0 || t.changed[n-1] != run {
		t.changed = append(t.changed, run)
	}
	return t.Tx.AddRecord(run, seq, bytes, hash)
}

// addEntry and addSeal count what goes to the disk beside the records. A run pays for its own.
func (t *logTx) addEntry(e record.InstallEntry) error {
	t.store.written += int64(len(e.Body))
	return t.Tx.AddEntry(e)
}

func (t *logTx) addSeal(run string, signed []byte) error {
	t.store.written += int64(len(signed))
	return t.Tx.AddSeal(run, signed)
}

func (t *logTx) PutRun(row record.RunRow) error {
	if row.State != "" {
		t.gone = append(t.gone, row.ID)
	}
	return t.Tx.PutRun(row)
}

func (t *logTx) DeleteRun(run string) error {
	t.gone = append(t.gone, run)
	return t.Tx.DeleteRun(run)
}

// AddEntry gives the tombstone of a cluster its member `said` (section 9 of the contract).
func (t *logTx) AddEntry(e record.InstallEntry) error {
	if e.Kind == "run-head" && e.RunID != nil {
		t.ending = *e.RunID
	}
	if e.Kind != "tombstone" || len(t.store.about.tombstone) == 0 {
		return t.addEntry(e)
	}
	body, err := record.Parse(e.Body, record.MaxLine)
	if err != nil {
		return err
	}
	members := append([]record.Member{}, t.store.about.tombstone...)
	for _, member := range body.Members() {
		switch member.Name {
		case "kind", "ts", "run_id", "prev_hash":
		default:
			members = append(members, member)
		}
	}
	prev := record.Hash{}
	if e.ID > 1 {
		prev, _ = record.ParseHash(e.Prev)
	}
	made, err := record.MakeInstallEntry(e.ID, e.Ts, e.Kind, e.RunID, prev, members...)
	if err != nil {
		return err
	}
	return t.addEntry(made)
}

// AddSeal lets a seal through only when the chain under it still has the head of the mark. The Writer has
// checked the chain from its newest seal on; the mark finds the case where somebody took that seal away.
func (t *logTx) AddSeal(run string, signed []byte) error {
	marked := run != t.ending || run == ""
	if run != "" && marked {
		row, _, err := t.Tx.Run(run)
		if err != nil {
			return err
		}
		marked = row.State == ""
	}
	if marked && run != "" && !t.store.core.marker.room(run) {
		return &sealRefused{fmt.Sprintf("more than %d runs are live, and this one has no place for its mark", maxMarks)}
	}
	if mark, has := t.store.core.marker.head(run); has {
		if holds, err := holds(t.Tx, run, mark); err != nil {
			return err
		} else if !holds {
			return &sealRefused{"the log does not have the newest head that was sealed"}
		}
	}
	value, err := record.Parse(signed, record.MaxLine)
	if err != nil {
		return err
	}
	head, ok := headOf(value)
	if !ok {
		return errors.New("core: a seal has no head")
	}
	if marked {
		t.heads[run] = head
	}
	return t.addSeal(run, signed)
}

// holds is true when the chain has this head, by the bytes that are there.
func holds(r record.Reader, run string, head Head) (bool, error) {
	if run == "" {
		for entry, err := range r.Entries(record.EntryQuery{From: head.Seq}) {
			return err == nil && entry.ID == head.Seq && record.HashOf(entry.Body) == head.Hash, err
		}
		return false, nil
	}
	for stored, err := range r.Records(run, head.Seq) {
		return err == nil && stored.Seq == head.Seq && record.HashOf(stored.Bytes) == head.Hash, err
	}
	return false, nil
}
