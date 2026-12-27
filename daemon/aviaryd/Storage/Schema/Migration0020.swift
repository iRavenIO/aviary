/// Migration 20: what a run marked "Keep running" needs stored.
/// `restartRule` is the run's `run.restart`; the count and the window's start are for the
/// restart limit; `vmDiskKept` says the VM disk is kept for a restart.
///
/// Every earlier row reads as not kept, with no rule.
public enum Migration0020 {
    public static let version = 20

    public static let sql = """
        ALTER TABLE runs ADD COLUMN keepRunning INTEGER NOT NULL DEFAULT 0
            CHECK (keepRunning IN (0, 1));
        ALTER TABLE runs ADD COLUMN restartRule TEXT;
        ALTER TABLE runs ADD COLUMN restartCount INTEGER NOT NULL DEFAULT 0
            CHECK (restartCount >= 0);
        ALTER TABLE runs ADD COLUMN restartWindowStart INTEGER;
        ALTER TABLE runs ADD COLUMN vmDiskKept INTEGER NOT NULL DEFAULT 0
            CHECK (vmDiskKept IN (0, 1));
        """
}
