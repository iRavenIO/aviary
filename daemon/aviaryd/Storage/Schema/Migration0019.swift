/// Migration 19: `sift_sums`, the sums of Sift's
/// reports per run and rule. The numbers come from the agent's side of the run's VM and are kept
/// only to be shown; they are display data, not events, and are not in the chain. A rule is
/// stored only when it is on the daemon's own list (`SiftRuleList`). The rows go with their run.
///
/// No existing row changes.
public enum Migration0019 {
    public static let version = 19

    public static let sql = """
        CREATE TABLE sift_sums (
            runId TEXT NOT NULL REFERENCES runs (id) ON DELETE CASCADE,
            rule TEXT NOT NULL CHECK (length(rule) BETWEEN 1 AND 32),
            calls INTEGER NOT NULL CHECK (calls >= 0),
            bytesIn INTEGER NOT NULL CHECK (bytesIn >= 0),
            bytesOut INTEGER NOT NULL CHECK (bytesOut BETWEEN 0 AND bytesIn),
            linesLeftOut INTEGER NOT NULL CHECK (linesLeftOut >= 0),
            PRIMARY KEY (runId, rule)
        ) WITHOUT ROWID;
        """
}
