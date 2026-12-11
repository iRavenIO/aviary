/// Migration 11 (next version plan, resume of a run with undecided Changes): the link from a run
/// whose undecided change set was carried into the run that resumed it.
///
/// - `runs.carriedInto`: the id of the run that resumed this one and took its undecided
///   changes, or NULL. Set together with `changeStatus = 'carried'`; a carried change set is
///   never applied, discarded or undone (its rows stay as they were).
/// - When that run is deleted (`handOverCarried`), its sources follow it: to the run it was
///   carried into itself, else they stay carried when it applied any of their changes, else
///   they get their status back (`partial` when a row was applied, else `pending`).
///
/// No existing row changes.
public enum Migration0011 {
    public static let version = 11

    /// The status a carried run gets back when the carry is released, for the run `runs.id`.
    /// Its rows did not change while it was carried, so `pending` or `partial` is all it can be.
    static let releasedStatus = """
        CASE WHEN EXISTS (
            SELECT 1 FROM changes c JOIN changesets s ON s.id = c.changesetId
            WHERE s.runId = runs.id AND s.checkpointN <> 0 AND c.decision = 'applied')
        THEN 'partial' ELSE 'pending' END
        """

    public static let sql = """
        ALTER TABLE runs ADD COLUMN carriedInto TEXT;
        """
}
