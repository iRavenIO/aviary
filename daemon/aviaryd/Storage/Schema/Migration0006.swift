/// Migration 6 (M5 wave 6 step 5c, ruling E93): a run's measured size and the time of its
/// clean-up.
///
/// All four are nil for every existing row until the run is measured or cleaned up.
/// `diskBytes` is the private bytes (ruling E85), `diskApparentBytes` the allocated bytes.
public enum Migration0006 {
    public static let version = 6

    public static let sql = """
        ALTER TABLE runs ADD COLUMN diskBytes INTEGER;
        ALTER TABLE runs ADD COLUMN diskApparentBytes INTEGER;
        ALTER TABLE runs ADD COLUMN diskMeasuredAt INTEGER;
        ALTER TABLE runs ADD COLUMN cleanedAt INTEGER;
        """
}
