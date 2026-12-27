/// Migration 16: the seals of the run chains and of the
/// installation log. A seal is never changed or removed; `reseal` appends a new one. The triggers
/// refuse an update and a delete. The seals of a deleted run stay, beside its
/// tombstone in `install_log`, as evidence of the head it had.
///
/// Migration 16 adds the `install_log` kind `seal-unavailable`. SQLite cannot change a CHECK, so
/// the
/// table is made again with the wider check and every row copied unchanged (ids, bodies and
/// hashes keep their bytes, so the chain holds). The AUTOINCREMENT counter is carried over:
/// copying explicit ids would set it to the highest id left, so the ids
/// of removed last rows could be given again and hide the gap.
public enum Migration0016 {
    public static let version = 16

    public static let sql = """
        CREATE TABLE seals (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            scope TEXT NOT NULL CHECK (scope IN ('run', 'install')),
            runId TEXT,
            head TEXT NOT NULL,
            seq INTEGER NOT NULL,
            ts INTEGER NOT NULL,
            body BLOB NOT NULL,
            CHECK ((scope = 'run') = (runId IS NOT NULL))
        );
        CREATE INDEX seals_run ON seals (runId, id);
        CREATE TRIGGER seals_no_update BEFORE UPDATE ON seals
        BEGIN SELECT RAISE(ABORT, 'a seal is never changed'); END;
        CREATE TRIGGER seals_no_delete BEFORE DELETE ON seals
        BEGIN SELECT RAISE(ABORT, 'a seal is never removed'); END;
        CREATE TABLE install_log_16 (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            kind TEXT NOT NULL CHECK (kind IN (
                'run-head', 'tombstone', 'key-made', 'key-retired', 'loss', 'seal-unavailable')),
            run_id TEXT,
            ts INTEGER NOT NULL,
            body BLOB NOT NULL,
            hash TEXT NOT NULL,
            prev_hash TEXT NOT NULL
        );
        INSERT INTO install_log_16 (id, kind, run_id, ts, body, hash, prev_hash)
            SELECT id, kind, run_id, ts, body, hash, prev_hash FROM install_log ORDER BY id;
        INSERT INTO sqlite_sequence (name, seq)
            SELECT 'install_log_16', seq FROM sqlite_sequence WHERE name = 'install_log'
            AND NOT EXISTS (SELECT 1 FROM sqlite_sequence WHERE name = 'install_log_16');
        UPDATE sqlite_sequence SET seq = MAX(seq, COALESCE(
            (SELECT seq FROM sqlite_sequence WHERE name = 'install_log'), 0))
            WHERE name = 'install_log_16';
        DROP TABLE install_log;
        ALTER TABLE install_log_16 RENAME TO install_log;
        CREATE INDEX install_log_run_id ON install_log (run_id);
        """
}
