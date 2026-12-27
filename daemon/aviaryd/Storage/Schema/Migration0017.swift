/// Migration 17: the `install_log` kind `export`. Each
/// export of a run is one entry (run id, file SHA-384, time). SQLite cannot change a CHECK, so
/// the table is made again with the wider check and every row copied unchanged (ids, bodies and
/// hashes keep their bytes, so the chain holds). The AUTOINCREMENT counter is carried over as in
/// migration 16.
public enum Migration0017 {
    public static let version = 17

    public static let sql = """
        CREATE TABLE install_log_17 (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            kind TEXT NOT NULL CHECK (kind IN (
                'run-head', 'tombstone', 'key-made', 'key-retired', 'loss', 'seal-unavailable',
                'export')),
            run_id TEXT,
            ts INTEGER NOT NULL,
            body BLOB NOT NULL,
            hash TEXT NOT NULL,
            prev_hash TEXT NOT NULL
        );
        INSERT INTO install_log_17 (id, kind, run_id, ts, body, hash, prev_hash)
            SELECT id, kind, run_id, ts, body, hash, prev_hash FROM install_log ORDER BY id;
        INSERT INTO sqlite_sequence (name, seq)
            SELECT 'install_log_17', seq FROM sqlite_sequence WHERE name = 'install_log'
            AND NOT EXISTS (SELECT 1 FROM sqlite_sequence WHERE name = 'install_log_17');
        UPDATE sqlite_sequence SET seq = MAX(seq, COALESCE(
            (SELECT seq FROM sqlite_sequence WHERE name = 'install_log'), 0))
            WHERE name = 'install_log_17';
        DROP TABLE install_log;
        ALTER TABLE install_log_17 RENAME TO install_log;
        CREATE INDEX install_log_run_id ON install_log (run_id);
        """
}
