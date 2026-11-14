/// Migration 1: every table and index of spec 13.10.
///
/// Conventions: JSON columns are TEXT, timestamps are INTEGER microseconds UTC (spec 11.5),
/// booleans are INTEGER 0 or 1. Spec 13.10 names no foreign keys, so none are declared.
public enum Migration0001 {
    public static let version = 1

    public static let sql = """
        CREATE TABLE app_state (
            key TEXT NOT NULL PRIMARY KEY,
            value TEXT NOT NULL
        );

        CREATE TABLE projects (
            id TEXT NOT NULL PRIMARY KEY,
            path TEXT NOT NULL UNIQUE,
            name TEXT NOT NULL,
            volumeId TEXT,
            fileId TEXT,
            configHash TEXT,
            configValid INTEGER NOT NULL DEFAULT 0,
            createdAt INTEGER NOT NULL,
            lastRunAt INTEGER
        );

        CREATE TABLE credentials (
            id TEXT NOT NULL PRIMARY KEY,
            label TEXT NOT NULL,
            header TEXT NOT NULL,
            format TEXT NOT NULL,
            hosts TEXT NOT NULL,
            createdAt INTEGER NOT NULL,
            lastUsedAt INTEGER
        );

        CREATE TABLE images (
            id TEXT NOT NULL PRIMARY KEY,
            kind TEXT NOT NULL CHECK (kind IN ('base', 'project')),
            baseDefinition TEXT,
            projectId TEXT,
            agentId TEXT,
            guest TEXT NOT NULL,
            version INTEGER NOT NULL,
            imageKey TEXT NOT NULL,
            digest TEXT,
            baseImageId TEXT,
            configSchema INTEGER,
            configHash TEXT,
            state TEXT NOT NULL CHECK (state IN ('ready', 'superseded', 'deleting')),
            current INTEGER NOT NULL DEFAULT 0,
            path TEXT NOT NULL,
            sizeBytes INTEGER,
            builtAt INTEGER,
            buildId TEXT,
            manifest TEXT
        );

        CREATE TABLE image_builds (
            id TEXT NOT NULL PRIMARY KEY,
            kind TEXT NOT NULL CHECK (kind IN ('base', 'project')),
            projectId TEXT,
            agentId TEXT,
            baseDefinition TEXT,
            trigger TEXT NOT NULL
                CHECK (trigger IN ('config', 'base', 'age', 'manual', 'guest-update')),
            -- 'interrupted' is not in the 13.10 list; spec 3.12 (work cut by a crash or host
            -- shutdown is Interrupted) and 8.4 ("A failed, cancelled or interrupted build")
            -- both name it.
            state TEXT NOT NULL
                CHECK (state IN (
                    'queued', 'running', 'succeeded', 'failed', 'cancelled', 'interrupted')),
            imageKey TEXT,
            startedAt INTEGER,
            endedAt INTEGER,
            failedStep TEXT,
            logBlob TEXT,
            imageId TEXT
        );

        CREATE TABLE vms (
            id TEXT NOT NULL PRIMARY KEY,
            kind TEXT NOT NULL CHECK (kind IN ('run', 'warm', 'build')),
            imageId TEXT,
            guest TEXT NOT NULL,
            profile TEXT NOT NULL,
            state TEXT NOT NULL,
            runId TEXT,
            buildId TEXT,
            createdAt INTEGER NOT NULL,
            startedAt INTEGER,
            stoppedAt INTEGER,
            deleteAfter INTEGER
        );

        CREATE TABLE runs (
            id TEXT NOT NULL PRIMARY KEY,
            projectId TEXT NOT NULL,
            agentId TEXT NOT NULL,
            agentVersion TEXT,
            vmId TEXT,
            state TEXT NOT NULL,
            exitCode INTEGER,
            startedAt INTEGER,
            endedAt INTEGER,
            cwd TEXT NOT NULL,
            argv TEXT NOT NULL,
            imageId TEXT,
            imageVersion INTEGER,
            imageDigest TEXT,
            profile TEXT,
            filesystemMode TEXT NOT NULL,
            guestUser TEXT NOT NULL,
            guestUid INTEGER,
            guestPrivileged INTEGER NOT NULL DEFAULT 0,
            networkMode TEXT NOT NULL,
            changeApply TEXT,
            changeStatus TEXT NOT NULL DEFAULT 'none',
            snapshotTaken INTEGER NOT NULL DEFAULT 0,
            effectiveConfig TEXT,
            configOrigins TEXT,
            configHash TEXT,
            coverage TEXT,
            gapCount INTEGER NOT NULL DEFAULT 0,
            chainHead TEXT,
            stats TEXT
        );

        -- Spec is silent: the types of the events fields beyond 11.5 (blobs and attrs are JSON
        -- TEXT, prevHash and hash are hex TEXT, and endTs, parentId, toolUseId are nullable).
        CREATE TABLE events (
            runId TEXT NOT NULL,
            id INTEGER NOT NULL,
            ts INTEGER NOT NULL,
            endTs INTEGER,
            kind TEXT NOT NULL CHECK (kind IN (
                'system', 'user', 'context', 'assistant', 'tool', 'process', 'file', 'net',
                'dns', 'blocked', 'checkpoint', 'apply', 'gap', 'alert', 'lifecycle')),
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

        -- Spec is silent: 13.10 says events_fts indexes "summary and text content" but gives
        -- events no text column. The table is a standalone FTS5 table keyed by runId and eventId
        -- (not indexed), with a content column the writer fills from the event's text blobs.
        CREATE VIRTUAL TABLE events_fts USING fts5(
            runId UNINDEXED,
            eventId UNINDEXED,
            summary,
            content
        );

        -- Spec is silent: port is INTEGER, pid is INTEGER, pidTrust is TEXT, visibility and
        -- status are TEXT without a closed list (13.10 gives none). protocol, visibility and
        -- status are recorded for every connection (10.10), so they are NOT NULL.
        CREATE TABLE connections (
            runId TEXT NOT NULL,
            id INTEGER NOT NULL,
            startTs INTEGER NOT NULL,
            endTs INTEGER,
            protocol TEXT NOT NULL,
            visibility TEXT NOT NULL,
            name TEXT,
            address TEXT,
            port INTEGER,
            sni TEXT,
            alpn TEXT,
            bytesUp INTEGER NOT NULL DEFAULT 0,
            bytesDown INTEGER NOT NULL DEFAULT 0,
            packetsUp INTEGER NOT NULL DEFAULT 0,
            packetsDown INTEGER NOT NULL DEFAULT 0,
            status TEXT NOT NULL,
            ruleId TEXT,
            reason TEXT,
            pid INTEGER,
            pidTrust TEXT,
            PRIMARY KEY (runId, id)
        );

        CREATE TABLE exchanges (
            runId TEXT NOT NULL,
            id INTEGER NOT NULL,
            connectionId INTEGER NOT NULL,
            ts INTEGER NOT NULL,
            method TEXT NOT NULL,
            host TEXT NOT NULL,
            path TEXT NOT NULL,
            status INTEGER,
            bytesUp INTEGER NOT NULL DEFAULT 0,
            bytesDown INTEGER NOT NULL DEFAULT 0,
            durationMs INTEGER,
            ruleId TEXT,
            blocked INTEGER NOT NULL DEFAULT 0,
            reason TEXT,
            requestBlob TEXT,
            responseBlob TEXT,
            timings TEXT,
            tls TEXT,
            PRIMARY KEY (runId, id)
        );

        CREATE TABLE drop_counters (
            runId TEXT NOT NULL,
            kind TEXT NOT NULL,
            packets INTEGER NOT NULL DEFAULT 0,
            firstTs INTEGER,
            lastTs INTEGER,
            PRIMARY KEY (runId, kind)
        );

        -- Spec is silent: metric values are REAL for cpu and INTEGER bytes or counters otherwise.
        CREATE TABLE metrics (
            runId TEXT NOT NULL,
            ts INTEGER NOT NULL,
            cpu REAL,
            memUsed INTEGER,
            memTotal INTEGER,
            diskUsed INTEGER,
            diskTotal INTEGER,
            ioRead INTEGER,
            ioWrite INTEGER,
            netIn INTEGER,
            netOut INTEGER,
            PRIMARY KEY (runId, ts)
        );

        -- Spec is silent: level and source are TEXT without a closed list.
        CREATE TABLE logs (
            runId TEXT NOT NULL,
            seq INTEGER NOT NULL,
            ts INTEGER NOT NULL,
            level TEXT,
            source TEXT,
            line TEXT NOT NULL,
            PRIMARY KEY (runId, seq)
        );

        CREATE TABLE checkpoints (
            runId TEXT NOT NULL,
            n INTEGER NOT NULL,
            ts INTEGER NOT NULL,
            trigger TEXT NOT NULL CHECK (trigger IN ('run-end', 'stop', 'turn', 'manual')),
            complete INTEGER NOT NULL DEFAULT 0,
            path TEXT,
            PRIMARY KEY (runId, n)
        );

        CREATE TABLE changesets (
            id TEXT NOT NULL PRIMARY KEY,
            runId TEXT NOT NULL,
            checkpointN INTEGER NOT NULL,
            state TEXT NOT NULL CHECK (state IN ('pending', 'partial', 'applied', 'discarded')),
            incomplete INTEGER NOT NULL DEFAULT 0,
            stats TEXT,
            createdAt INTEGER NOT NULL,
            decidedAt INTEGER
        );

        -- Spec is silent: kind is TEXT without a closed list; baseHash and agentHash are hex TEXT.
        CREATE TABLE changes (
            changesetId TEXT NOT NULL,
            path TEXT NOT NULL,
            kind TEXT NOT NULL,
            flags TEXT,
            baseHash TEXT,
            agentHash TEXT,
            mode INTEGER,
            decision TEXT NOT NULL DEFAULT 'pending'
                CHECK (decision IN ('pending', 'held', 'applied', 'skipped', 'discarded')),
            PRIMARY KEY (changesetId, path)
        );

        CREATE TABLE applies (
            id TEXT NOT NULL PRIMARY KEY,
            runId TEXT NOT NULL,
            changesetId TEXT NOT NULL,
            mode TEXT NOT NULL CHECK (mode IN ('auto', 'manual')),
            ts INTEGER NOT NULL,
            files TEXT,
            undoneAt INTEGER
        );

        -- Spec is silent: hostSeen and guestAttributed are INTEGER booleans.
        CREATE TABLE direct_changes (
            runId TEXT NOT NULL,
            path TEXT NOT NULL,
            kind TEXT NOT NULL,
            hostSeen INTEGER NOT NULL DEFAULT 0,
            guestAttributed INTEGER NOT NULL DEFAULT 0,
            flags TEXT,
            PRIMARY KEY (runId, path)
        );

        -- Open question for task 29: build logs have no owning run (13.11)
        -- Spec is silent: 13.10 says "reference counts" but names no count column, and the
        -- key (sha, runId) is one row per run, so a row is one reference and there is no count.
        CREATE TABLE blob_refs (
            sha TEXT NOT NULL,
            runId TEXT NOT NULL,
            PRIMARY KEY (sha, runId)
        );

        CREATE INDEX events_runId_ts ON events (runId, ts);
        CREATE INDEX events_runId_kind ON events (runId, kind);
        CREATE INDEX connections_runId_name ON connections (runId, name);
        CREATE INDEX exchanges_runId_host ON exchanges (runId, host);
        CREATE INDEX runs_state ON runs (state);
        CREATE INDEX runs_projectId_startedAt ON runs (projectId, startedAt);
        CREATE INDEX images_projectId_agentId_current ON images (projectId, agentId, current);
        CREATE INDEX logs_runId_ts ON logs (runId, ts);
        """
}
