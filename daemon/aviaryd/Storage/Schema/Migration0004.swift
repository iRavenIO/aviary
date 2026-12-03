/// Migration 4 (M5 wave 6, ruling E70): the versions of the files of a run's workspace.
///
/// One row per version of a path, numbered per run and path from 1. `hash` and `size` describe
/// the content; `stored` is 1 when the content is in the blob store (text up to 1 MiB) and 0
/// when only the hash and size were kept. A delete has no hash and size 0.
public enum Migration0004 {
    public static let version = 4

    public static let sql = """
        CREATE TABLE file_versions (
            runId TEXT NOT NULL,
            path TEXT NOT NULL,
            seq INTEGER NOT NULL,
            ts INTEGER NOT NULL,
            op TEXT NOT NULL,
            hash TEXT,
            size INTEGER NOT NULL DEFAULT 0,
            stored INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (runId, path, seq)
        );
        CREATE INDEX idx_file_versions_run_ts ON file_versions (runId, ts);
        """
}
