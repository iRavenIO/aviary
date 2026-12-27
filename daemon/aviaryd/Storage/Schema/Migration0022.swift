/// Migration 22: an index on `runs.resumeOf`. A list asks for the chain of resumes
/// of every ended run it shows, and without the index each question read the whole table.
public enum Migration0022 {
    public static let version = 22

    public static let sql =
        "CREATE INDEX runs_resumeOf ON runs (resumeOf) WHERE resumeOf IS NOT NULL;"
}
