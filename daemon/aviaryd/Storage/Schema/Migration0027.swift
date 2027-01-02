/// Migration 27: how far the trace of a run was sent to the server of the person or the company.
/// A run has a row only when sending was on when it was made. `level` and `address` are of that
/// moment. The events themselves stay in `events`, which is the queue.
public enum Migration0027 {
    public static let version = 27

    public static let sql = """
        CREATE TABLE trace_marks (
            runId TEXT NOT NULL PRIMARY KEY REFERENCES runs(id) ON DELETE CASCADE,
            level TEXT NOT NULL CHECK (level IN ('facts', 'content')),
            address TEXT NOT NULL,
            sent INTEGER NOT NULL DEFAULT 0 CHECK (sent >= 0),
            dropped INTEGER NOT NULL DEFAULT 0 CHECK (dropped >= 0),
            finished INTEGER NOT NULL DEFAULT 0 CHECK (finished IN (0, 1))
        );
        """
}
