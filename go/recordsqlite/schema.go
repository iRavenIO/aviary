package recordsqlite

// application marks the file as a log of this package ("AvLg"); version is the form of the tables.
const (
	application = 0x41764C67
	version     = 2
)

// schema makes the tables. The bytes of a record, an entry and a seal are the log. What stands beside
// them is a copy that a check holds against them.
//
// The triggers keep a faulty program from harming the log: a record, an entry and a seal are never
// changed, each number follows the one before, and records go only after their tombstone. They are no
// wall against somebody who writes the file himself. The seals are for him.
const schema = `
CREATE TABLE sender (one INTEGER PRIMARY KEY CHECK (one = 1), id TEXT NOT NULL) STRICT;

CREATE TABLE runs (
	key INTEGER PRIMARY KEY AUTOINCREMENT,
	id TEXT NOT NULL UNIQUE,
	started INTEGER NOT NULL,
	started_at INTEGER NOT NULL,
	state TEXT NOT NULL CHECK (state IN ('', 'completed', 'failed', 'interrupted')),
	ended_at INTEGER NOT NULL,
	beats INTEGER NOT NULL,
	noted INTEGER NOT NULL
) STRICT;

CREATE TABLE records (
	run INTEGER NOT NULL REFERENCES runs (key),
	seq INTEGER NOT NULL,
	hash BLOB NOT NULL CHECK (length(hash) = 48),
	bytes BLOB NOT NULL CHECK (length(bytes) BETWEEN 1 AND 32768),
	PRIMARY KEY (run, seq)
) STRICT;

CREATE TABLE install (
	id INTEGER PRIMARY KEY,
	kind TEXT NOT NULL,
	run_id TEXT,
	ts INTEGER NOT NULL,
	hash BLOB NOT NULL CHECK (length(hash) = 48),
	prev BLOB NOT NULL CHECK (length(prev) = 48),
	body BLOB NOT NULL
) STRICT;
CREATE INDEX install_kind ON install (kind, run_id, id);

CREATE TABLE seals (id INTEGER PRIMARY KEY, run_id TEXT NOT NULL, seq INTEGER NOT NULL, body BLOB NOT NULL) STRICT;
CREATE INDEX seals_run ON seals (run_id, id);
CREATE INDEX seals_seq ON seals (run_id, seq, id);

CREATE TRIGGER records_follow BEFORE INSERT ON records
	WHEN NEW.seq != (SELECT coalesce(max(seq), 0) + 1 FROM records WHERE run = NEW.run)
	BEGIN SELECT RAISE(ABORT, 'a record does not follow the newest one'); END;
CREATE TRIGGER records_stay BEFORE UPDATE ON records
	BEGIN SELECT RAISE(ABORT, 'a record is never changed'); END;
CREATE TRIGGER records_go BEFORE DELETE ON records
	WHEN NOT EXISTS (SELECT 1 FROM install JOIN runs ON install.run_id = runs.id
		WHERE install.kind = 'tombstone' AND runs.key = OLD.run)
	BEGIN SELECT RAISE(ABORT, 'records go only after a tombstone'); END;

CREATE TRIGGER install_follows BEFORE INSERT ON install
	WHEN NEW.id != (SELECT coalesce(max(id), 0) + 1 FROM install)
	BEGIN SELECT RAISE(ABORT, 'an entry does not follow the newest one'); END;
CREATE TRIGGER install_stays BEFORE UPDATE ON install
	BEGIN SELECT RAISE(ABORT, 'an entry is never changed'); END;
CREATE TRIGGER install_remains BEFORE DELETE ON install
	BEGIN SELECT RAISE(ABORT, 'an entry is never deleted'); END;

CREATE TRIGGER seals_stay BEFORE UPDATE ON seals
	BEGIN SELECT RAISE(ABORT, 'a seal is never changed'); END;
CREATE TRIGGER seals_remain BEFORE DELETE ON seals
	BEGIN SELECT RAISE(ABORT, 'a seal is never deleted'); END;
`
