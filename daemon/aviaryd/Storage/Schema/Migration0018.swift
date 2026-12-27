/// Migration 18: the `install_log` kind `policy`. An entry is written when
/// the policy a daemon reads changes (or goes away). The table is made again with the wider
/// check and every row copied unchanged, as in migration 17, so the chain holds. The
/// AUTOINCREMENT counter is carried over.
public enum Migration0018 {
    public static let version = 18

    public static let sql = """
        CREATE TABLE install_log_18 (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            kind TEXT NOT NULL CHECK (kind IN (
                'run-head', 'tombstone', 'key-made', 'key-retired', 'loss', 'seal-unavailable',
                'export', 'policy')),
            run_id TEXT,
            ts INTEGER NOT NULL,
            body BLOB NOT NULL,
            hash TEXT NOT NULL,
            prev_hash TEXT NOT NULL
        );
        INSERT INTO install_log_18 (id, kind, run_id, ts, body, hash, prev_hash)
            SELECT id, kind, run_id, ts, body, hash, prev_hash FROM install_log ORDER BY id;
        INSERT INTO sqlite_sequence (name, seq)
            SELECT 'install_log_18', seq FROM sqlite_sequence WHERE name = 'install_log'
            AND NOT EXISTS (SELECT 1 FROM sqlite_sequence WHERE name = 'install_log_18');
        UPDATE sqlite_sequence SET seq = MAX(seq, COALESCE(
            (SELECT seq FROM sqlite_sequence WHERE name = 'install_log'), 0))
            WHERE name = 'install_log_18';
        DROP TABLE install_log;
        ALTER TABLE install_log_18 RENAME TO install_log;
        CREATE INDEX install_log_run_id ON install_log (run_id);
        """
}
