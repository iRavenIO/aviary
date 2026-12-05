/// Migration 7 (amendment C45): the event kind `advisor`, a step of a suggestion.
///
/// SQLite cannot change a CHECK in place, so `events` is made again with the longer list, its
/// rows copied in id order, and its two indexes made again. `events_fts` is a table of its own
/// and is not touched.
public enum Migration0007 {
    public static let version = 7

    public static let sql = """
        CREATE TABLE events_v7 (
            runId TEXT NOT NULL,
            id INTEGER NOT NULL,
            ts INTEGER NOT NULL,
            endTs INTEGER,
            kind TEXT NOT NULL CHECK (kind IN (
                'system', 'user', 'context', 'assistant', 'tool', 'process', 'file', 'net',
                'dns', 'blocked', 'checkpoint', 'apply', 'gap', 'alert', 'lifecycle',
                'advisor')),
            source TEXT NOT NULL CHECK (source IN (
                'host.gateway', 'host.share', 'host.vm', 'host.monitor', 'guest.sensor',
                'guest.terminal', 'agent.hook', 'agent.otel')),
            trust TEXT NOT NULL CHECK (trust IN ('host', 'guest', 'guest-root', 'agent')),
            parentId INTEGER,
            toolUseId TEXT,
            summary TEXT NOT NULL CHECK (length(summary) <= 200),
            status TEXT NOT NULL CHECK (status IN ('ok', 'error', 'blocked', 'running')),
            attrs TEXT,
            blobs TEXT,
            prevHash TEXT,
            hash TEXT,
            PRIMARY KEY (runId, id)
        );
        INSERT INTO events_v7 (runId, id, ts, endTs, kind, source, trust, parentId, toolUseId,
            summary, status, attrs, blobs, prevHash, hash)
            SELECT runId, id, ts, endTs, kind, source, trust, parentId, toolUseId, summary,
                status, attrs, blobs, prevHash, hash
            FROM events ORDER BY runId, id;
        DROP TABLE events;
        ALTER TABLE events_v7 RENAME TO events;
        CREATE INDEX events_runId_ts ON events (runId, ts);
        CREATE INDEX events_runId_kind ON events (runId, kind);
        """
}
