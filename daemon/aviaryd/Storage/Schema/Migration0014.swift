/// Migration 14: `install_log`, the installation-level log
/// with one entry per run head, one per deleted run, one per key made or retired, and one per
/// loss that belongs to no run. Each row carries its own hash and the hash of the row before.
///
/// `id` is AUTOINCREMENT so that an id is never given twice: a removed row leaves a gap that the
/// walk finds. `body` is canonical JSON bytes. `hash` and `prev_hash` are `sha384:<hex>`.
public enum Migration0014 {
    public static let version = 14

    public static let sql = """
        CREATE TABLE install_log (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            kind TEXT NOT NULL CHECK (kind IN (
                'run-head', 'tombstone', 'key-made', 'key-retired', 'loss')),
            run_id TEXT,
            ts INTEGER NOT NULL,
            body BLOB NOT NULL,
            hash TEXT NOT NULL,
            prev_hash TEXT NOT NULL
        );
        CREATE INDEX install_log_run_id ON install_log (run_id);
        """
}
