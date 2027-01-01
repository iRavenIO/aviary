/// Migration 25: the SSH key that runs may use. One row at most: where its file is and its
/// public half. The key and its passphrase are never in the database.
public enum Migration0025 {
    public static let version = 25

    public static let sql = """
        CREATE TABLE ssh_key (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            path TEXT NOT NULL,
            publicKey BLOB NOT NULL,
            hasPassphrase INTEGER NOT NULL,
            createdAt INTEGER NOT NULL
        );
        """
}
