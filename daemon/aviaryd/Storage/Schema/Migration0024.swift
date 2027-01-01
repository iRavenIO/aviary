/// Migration 24: a key of the person. `variable` is the variable of a run that holds the key's
/// placeholder; `projects` is the JSON list of the projects that may use it, or NULL for all.
public enum Migration0024 {
    public static let version = 24

    public static let sql = """
        ALTER TABLE credentials ADD COLUMN variable TEXT;
        ALTER TABLE credentials ADD COLUMN projects TEXT;
        """
}
