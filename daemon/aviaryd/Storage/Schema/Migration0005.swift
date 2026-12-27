/// Migration 5: the run a run resumes, and the id of the agent's
/// own session.
///
/// Both are nil for every existing row and for every run that did not resume another.
public enum Migration0005 {
    public static let version = 5

    public static let sql = """
        ALTER TABLE runs ADD COLUMN resumeOf TEXT;
        ALTER TABLE runs ADD COLUMN agentSessionId TEXT;
        """
}
