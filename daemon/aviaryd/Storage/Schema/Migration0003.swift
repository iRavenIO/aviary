/// Migration 3 (M5 wave 6, ruling E69): a title and a pin on a run, for the session list.
///
/// `title` is nil until the person names the run. `pinned` is 0 or 1. Existing rows get no
/// title and are not pinned.
public enum Migration0003 {
    public static let version = 3

    public static let sql = """
        ALTER TABLE runs ADD COLUMN title TEXT;
        ALTER TABLE runs ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0;
        """
}
