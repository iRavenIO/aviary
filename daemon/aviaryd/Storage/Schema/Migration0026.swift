/// Migration 26: the hosts for which a person allowed a key for all runs of a project. A key that
/// is replaced or removed loses them.
public enum Migration0026 {
    public static let version = 26

    public static let sql = """
        CREATE TABLE key_grants (
            slot TEXT NOT NULL,
            projectId TEXT NOT NULL,
            host TEXT NOT NULL,
            createdAt INTEGER NOT NULL,
            PRIMARY KEY (slot, projectId, host)
        );
        """
}
