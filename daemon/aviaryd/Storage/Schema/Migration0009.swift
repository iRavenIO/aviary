/// Migration 9 (amendment C67): an index on the kind and time of events. The host rows of
/// `networkHosts` and the network pages of `allEvents` ask for the `net` and `blocked` events of
/// a time range across all runs; without it SQLite scans every event (`EXPLAIN QUERY PLAN` shows
/// `SCAN e`), with it a range search. No row changes.
public enum Migration0009 {
    public static let version = 9

    public static let sql = """
        CREATE INDEX events_kind_ts ON events (kind, ts);
        """
}
