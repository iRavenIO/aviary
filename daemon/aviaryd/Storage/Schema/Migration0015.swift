/// Migration 15: the chain of each run.
///
/// - `events.canonical`: the exact canonical bytes of the record; the verifier hashes these and
///   never serialises again. Null for an event of a run that was not chained (`legacy`).
/// - `installation`: one row with the device id, a random lower-case UUID made here once. It
///   never changes, and a copy of the data folder keeps it.
/// - `runs.chained`: whether the run must be chained, and two triggers
///   on `events`.
/// - `blob_digests`: the SHA-384 of each blob, by its SHA-256 name.
public enum Migration0015 {
    public static let version = 15

    public static let sql = """
        ALTER TABLE events ADD COLUMN canonical BLOB;
        CREATE TABLE installation (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            deviceId TEXT NOT NULL CHECK (length(deviceId) = 36)
        );
        INSERT INTO installation (id, deviceId) VALUES (1, lower(
            hex(randomblob(4)) || '-' || hex(randomblob(2)) || '-4' || substr(hex(randomblob(2)), 2)
            || '-' || substr('89ab', abs(random()) % 4 + 1, 1) || substr(hex(randomblob(2)), 2)
            || '-' || hex(randomblob(6))));
        CREATE TABLE blob_digests (
            sha256 TEXT PRIMARY KEY,
            sha384 TEXT NOT NULL
        );
        -- Review L3, fault 4: which runs must be chained. A run that had events when this
        -- migration ran is `legacy` (0); every other run is chained (1) from its first event.
        ALTER TABLE runs ADD COLUMN chained INTEGER NOT NULL DEFAULT 1;
        UPDATE runs SET chained = 0
            WHERE EXISTS (SELECT 1 FROM events WHERE events.runId = runs.id);
        -- Review L3, fault 5: the store itself refuses the two ways round the chain. A chained
        -- run takes no event without bytes once it has one with bytes, and no bytes, hash or
        -- link is rewritten. (Deleting a run still deletes its events.)
        CREATE TRIGGER events_chain_insert BEFORE INSERT ON events
        WHEN NEW.canonical IS NULL
            AND (SELECT chained FROM runs WHERE id = NEW.runId) = 1
            AND EXISTS (SELECT 1 FROM events WHERE runId = NEW.runId AND canonical IS NOT NULL)
        BEGIN
            SELECT RAISE(ABORT, 'a chained run takes only chained events');
        END;
        CREATE TRIGGER events_chain_update BEFORE UPDATE OF canonical, hash, prevHash ON events
        WHEN OLD.canonical IS NOT NULL
        BEGIN
            SELECT RAISE(ABORT, 'a chained event cannot be changed');
        END;
        """
}
