import AviaryKit
import Foundation
import GRDB

// How the AviaryKit models map to the rows, column by column. Timestamps are
// stored as INTEGER microseconds, booleans as INTEGER 0 or 1, JSON columns as TEXT.
//
// Written by hand rather than through GRDB's Codable support, so every column type is the one
// the DDL of migration 1 declares and nothing depends on how an encoder lays out a value.
//
// Project, Image, Run and Event are here. The
// other models are added when something first stores them.

/// Reading and writing the JSON and enum columns.
enum StoredColumn {
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    static func json<T: Encodable>(_ value: T?) throws -> String? {
        guard let value else { return nil }
        let data = try encoder.encode(value)
        // What a read refuses is not written.
        guard !CanonicalJSON.isTooDeep(data) else {
            throw AviaryError(
                .internal, message: "A value is nested too deep to be stored (64 levels).")
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// The depth is counted first (see `docs/record-contract.md`): `JSONDecoder` has no limit that
    /// a small stack can hold, so a changed column could end the daemon.
    static func json<T: Decodable>(_ type: T.Type, _ row: Row, _ name: String) throws -> T? {
        guard let text = try row.decode(String?.self, forColumn: name) else { return nil }
        guard !CanonicalJSON.isTooDeep(text.utf8) else {
            throw invalid(row, name, "is nested deeper than 64 levels")
        }
        do {
            return try JSONDecoder().decode(T.self, from: Data(text.utf8))
        } catch {
            throw invalid(row, name, "is not the JSON it should be")
        }
    }

    static func raw<T: RawRepresentable>(_ type: T.Type, _ row: Row, _ name: String) throws -> T
    where T.RawValue == String {
        let text = try row.decode(String.self, forColumn: name)
        guard let value = T(rawValue: text) else {
            throw invalid(row, name, "holds the unknown value \"\(text)\"")
        }
        return value
    }

    static func rawIfPresent<T: RawRepresentable>(
        _ type: T.Type, _ row: Row, _ name: String
    ) throws -> T? where T.RawValue == String {
        guard try row.decode(String?.self, forColumn: name) != nil else { return nil }
        return try raw(type, row, name)
    }

    static func bool(_ row: Row, _ name: String) throws -> Bool {
        try row.decode(Int64.self, forColumn: name) != 0
    }

    static func invalid(_ row: Row, _ name: String, _ problem: String) -> AviaryError {
        AviaryError(.internal, message: "A database row is damaged: column \(name) \(problem).")
    }
}

extension Project: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "projects"

    public init(row: Row) throws {
        self.init(
            id: try row.decode(forColumn: "id"),
            path: try row.decode(forColumn: "path"),
            name: try row.decode(forColumn: "name"),
            volumeId: try row.decode(forColumn: "volumeId"),
            fileId: try row.decode(forColumn: "fileId"),
            configHash: try row.decode(forColumn: "configHash"),
            configValid: try StoredColumn.bool(row, "configValid"),
            createdAt: try row.decode(forColumn: "createdAt"),
            lastRunAt: try row.decode(forColumn: "lastRunAt")
        )
    }

    public func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id
        container["path"] = path
        container["name"] = name
        container["volumeId"] = volumeId
        container["fileId"] = fileId
        container["configHash"] = configHash
        container["configValid"] = configValid ? 1 : 0
        container["createdAt"] = createdAt
        container["lastRunAt"] = lastRunAt
    }
}

extension Image: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "images"

    public init(row: Row) throws {
        self.init(
            id: try row.decode(forColumn: "id"),
            kind: try StoredColumn.raw(ImageKind.self, row, "kind"),
            baseDefinition: try row.decode(forColumn: "baseDefinition"),
            projectId: try row.decode(forColumn: "projectId"),
            agentId: try row.decode(forColumn: "agentId"),
            guest: try StoredColumn.raw(GuestOS.self, row, "guest"),
            version: try row.decode(forColumn: "version"),
            imageKey: try row.decode(forColumn: "imageKey"),
            digest: try row.decode(forColumn: "digest"),
            baseImageId: try row.decode(forColumn: "baseImageId"),
            configSchema: try row.decode(forColumn: "configSchema"),
            configHash: try row.decode(forColumn: "configHash"),
            state: try StoredColumn.raw(ImageState.self, row, "state"),
            current: try StoredColumn.bool(row, "current"),
            path: try row.decode(forColumn: "path"),
            sizeBytes: try row.decode(forColumn: "sizeBytes"),
            builtAt: try row.decode(forColumn: "builtAt"),
            buildId: try row.decode(forColumn: "buildId"),
            manifest: try StoredColumn.json(RecordJSON.self, row, "manifest")
        )
    }

    public func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id
        container["kind"] = kind.rawValue
        container["baseDefinition"] = baseDefinition
        container["projectId"] = projectId
        container["agentId"] = agentId
        container["guest"] = guest.rawValue
        container["version"] = version
        container["imageKey"] = imageKey
        container["digest"] = digest
        container["baseImageId"] = baseImageId
        container["configSchema"] = configSchema
        container["configHash"] = configHash
        container["state"] = state.rawValue
        container["current"] = current ? 1 : 0
        container["path"] = path
        container["sizeBytes"] = sizeBytes
        container["builtAt"] = builtAt
        container["buildId"] = buildId
        container["manifest"] = try StoredColumn.json(manifest)
    }
}

extension ImageBuild: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "image_builds"

    public init(row: Row) throws {
        self.init(
            id: try row.decode(forColumn: "id"),
            kind: try StoredColumn.raw(ImageKind.self, row, "kind"),
            projectId: try row.decode(forColumn: "projectId"),
            agentId: try row.decode(forColumn: "agentId"),
            baseDefinition: try row.decode(forColumn: "baseDefinition"),
            trigger: try StoredColumn.raw(BuildTrigger.self, row, "trigger"),
            state: try StoredColumn.raw(BuildState.self, row, "state"),
            imageKey: try row.decode(forColumn: "imageKey"),
            startedAt: try row.decode(forColumn: "startedAt"),
            endedAt: try row.decode(forColumn: "endedAt"),
            failedStep: try row.decode(forColumn: "failedStep"),
            logBlob: try row.decode(forColumn: "logBlob"),
            imageId: try row.decode(forColumn: "imageId")
        )
    }

    public func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id
        container["kind"] = kind.rawValue
        container["projectId"] = projectId
        container["agentId"] = agentId
        container["baseDefinition"] = baseDefinition
        container["trigger"] = trigger.rawValue
        container["state"] = state.rawValue
        container["imageKey"] = imageKey
        container["startedAt"] = startedAt
        container["endedAt"] = endedAt
        container["failedStep"] = failedStep
        container["logBlob"] = logBlob
        container["imageId"] = imageId
    }
}

extension VM: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "vms"

    /// The text stored when a VM has no profile. The column is NOT NULL but the model field is
    /// optional, so "no profile" is stored as the JSON
    /// text `null` and read back as nil.
    static let noProfile = "null"

    public init(row: Row) throws {
        let imageText: String? = try row.decode(forColumn: "imageId")
        var imageId: AnyImageID?
        if let imageText {
            guard let parsed = AnyImageID(rawValue: imageText) else {
                throw StoredColumn.invalid(
                    row, "imageId", "holds \"\(imageText)\", which is no image id")
            }
            imageId = parsed
        }
        var runId: RunID?
        if let runText: String = try row.decode(forColumn: "runId") {
            guard let parsed = RunID(rawValue: runText) else {
                throw StoredColumn.invalid(
                    row, "runId", "holds \"\(runText)\", which is not a run id")
            }
            runId = parsed
        }
        let profileText: String = try row.decode(forColumn: "profile")
        var profile: RecordJSON?
        if profileText != VM.noProfile {
            profile = try StoredColumn.json(RecordJSON.self, row, "profile")
        }
        self.init(
            id: VMID(rawValue: try row.decode(forColumn: "id")),
            kind: try StoredColumn.raw(VMKind.self, row, "kind"),
            imageId: imageId,
            guest: try StoredColumn.raw(GuestOS.self, row, "guest"),
            profile: profile,
            state: try StoredColumn.raw(VMState.self, row, "state"),
            runId: runId,
            buildId: try row.decode(forColumn: "buildId"),
            createdAt: try row.decode(forColumn: "createdAt"),
            startedAt: try row.decode(forColumn: "startedAt"),
            stoppedAt: try row.decode(forColumn: "stoppedAt"),
            deleteAfter: try row.decode(forColumn: "deleteAfter")
        )
    }

    public func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id.rawValue
        container["kind"] = kind.rawValue
        container["imageId"] = imageId?.rawValue
        container["guest"] = guest.rawValue
        container["profile"] = try StoredColumn.json(profile) ?? VM.noProfile
        container["state"] = state.rawValue
        container["runId"] = runId?.rawValue
        container["buildId"] = buildId
        container["createdAt"] = createdAt
        container["startedAt"] = startedAt
        container["stoppedAt"] = stoppedAt
        container["deleteAfter"] = deleteAfter
    }
}

extension Run: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "runs"

    public init(row: Row) throws {
        let idText: String = try row.decode(forColumn: "id")
        guard let id = RunID(rawValue: idText) else {
            throw StoredColumn.invalid(row, "id", "holds \"\(idText)\", which is not a run id")
        }
        let imageText: String? = try row.decode(forColumn: "imageId")
        var imageId: AnyImageID?
        if let imageText {
            guard let parsed = AnyImageID(rawValue: imageText) else {
                throw StoredColumn.invalid(
                    row, "imageId", "holds \"\(imageText)\", which is no image id")
            }
            imageId = parsed
        }
        let vmText: String? = try row.decode(forColumn: "vmId")
        let guestText: String = try row.decode(forColumn: "guestUser")
        self.init(
            id: id,
            projectId: try row.decode(forColumn: "projectId"),
            agentId: try row.decode(forColumn: "agentId"),
            agentVersion: try row.decode(forColumn: "agentVersion"),
            vmId: vmText.map { VMID(rawValue: $0) },
            state: try StoredColumn.raw(RunState.self, row, "state"),
            exitCode: try row.decode(forColumn: "exitCode"),
            startedAt: try row.decode(forColumn: "startedAt"),
            endedAt: try row.decode(forColumn: "endedAt"),
            cwd: try row.decode(forColumn: "cwd"),
            argv: try StoredColumn.json([String].self, row, "argv") ?? [],
            imageId: imageId,
            imageVersion: try row.decode(forColumn: "imageVersion"),
            imageDigest: try row.decode(forColumn: "imageDigest"),
            // Profile is a nullable column but a required model field; a NULL
            // reads as "", and Aviary itself always writes a value.
            profile: try row.decode(String?.self, forColumn: "profile") ?? "",
            filesystemMode: try StoredColumn.raw(FilesystemMode.self, row, "filesystemMode"),
            guestUser: GuestUser(guestText),
            guestUid: try row.decode(forColumn: "guestUid"),
            guestPrivileged: try StoredColumn.bool(row, "guestPrivileged"),
            networkMode: try StoredColumn.raw(NetworkMode.self, row, "networkMode"),
            changeApply: try StoredColumn.rawIfPresent(ChangeApplyMode.self, row, "changeApply"),
            changeStatus: try StoredColumn.raw(RunChangeStatus.self, row, "changeStatus"),
            snapshotTaken: try StoredColumn.bool(row, "snapshotTaken"),
            effectiveConfig: try StoredColumn.json(RecordJSON.self, row, "effectiveConfig"),
            configOrigins: try StoredColumn.json(RecordJSON.self, row, "configOrigins"),
            configHash: try row.decode(forColumn: "configHash"),
            coverage: try StoredColumn.json(RecordJSON.self, row, "coverage"),
            gapCount: try row.decode(forColumn: "gapCount"),
            chainHead: try row.decode(forColumn: "chainHead"),
            stats: try StoredColumn.json(RecordJSON.self, row, "stats"),
            title: try row.decode(String?.self, forColumn: "title"),
            pinned: try StoredColumn.bool(row, "pinned"),
            resumeOf: try row.decode(String?.self, forColumn: "resumeOf"),
            agentSessionId: try row.decode(String?.self, forColumn: "agentSessionId"),
            diskBytes: try row.decode(Int64?.self, forColumn: "diskBytes"),
            diskApparentBytes: try row.decode(Int64?.self, forColumn: "diskApparentBytes"),
            diskMeasuredAt: try row.decode(Int64?.self, forColumn: "diskMeasuredAt"),
            cleanedAt: try row.decode(Int64?.self, forColumn: "cleanedAt"),
            keepRunning: try StoredColumn.bool(row, "keepRunning"),
            restartRule: try row.decode(String?.self, forColumn: "restartRule"),
            restartCount: try row.decode(forColumn: "restartCount"),
            restartWindowStart: try row.decode(Int64?.self, forColumn: "restartWindowStart"),
            vmDiskKept: try StoredColumn.bool(row, "vmDiskKept")
        )
    }

    public func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id.rawValue
        container["projectId"] = projectId
        container["agentId"] = agentId
        container["agentVersion"] = agentVersion
        container["vmId"] = vmId?.rawValue
        container["state"] = state.rawValue
        container["exitCode"] = exitCode
        container["startedAt"] = startedAt
        container["endedAt"] = endedAt
        container["cwd"] = cwd
        container["argv"] = try StoredColumn.json(argv)
        container["imageId"] = imageId?.rawValue
        container["imageVersion"] = imageVersion
        container["imageDigest"] = imageDigest
        container["profile"] = profile
        container["filesystemMode"] = filesystemMode.rawValue
        container["guestUser"] = guestUser.name
        container["guestUid"] = guestUid
        container["guestPrivileged"] = guestPrivileged ? 1 : 0
        container["networkMode"] = networkMode.rawValue
        container["changeApply"] = changeApply?.rawValue
        container["changeStatus"] = changeStatus.rawValue
        container["snapshotTaken"] = snapshotTaken ? 1 : 0
        container["effectiveConfig"] = try StoredColumn.json(effectiveConfig)
        container["configOrigins"] = try StoredColumn.json(configOrigins)
        container["configHash"] = configHash
        container["coverage"] = try StoredColumn.json(coverage)
        container["gapCount"] = gapCount
        container["chainHead"] = chainHead
        container["stats"] = try StoredColumn.json(stats)
        container["title"] = title
        container["pinned"] = pinned ? 1 : 0
        container["resumeOf"] = resumeOf
        container["agentSessionId"] = agentSessionId
        container["diskBytes"] = diskBytes
        container["diskApparentBytes"] = diskApparentBytes
        container["diskMeasuredAt"] = diskMeasuredAt
        container["cleanedAt"] = cleanedAt
        container["keepRunning"] = keepRunning ? 1 : 0
        container["restartRule"] = restartRule
        container["restartCount"] = restartCount
        container["restartWindowStart"] = restartWindowStart
        container["vmDiskKept"] = vmDiskKept ? 1 : 0
    }
}

extension Event: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "events"

    public init(row: Row) throws {
        let runText: String = try row.decode(forColumn: "runId")
        guard let runId = RunID(rawValue: runText) else {
            throw StoredColumn.invalid(row, "runId", "holds \"\(runText)\", which is not a run id")
        }
        self.init(
            runId: runId,
            id: try row.decode(forColumn: "id"),
            ts: try row.decode(forColumn: "ts"),
            endTs: try row.decode(forColumn: "endTs"),
            kind: try StoredColumn.raw(EventKind.self, row, "kind"),
            source: try StoredColumn.raw(EventSource.self, row, "source"),
            trust: try StoredColumn.raw(Trust.self, row, "trust"),
            parentId: try row.decode(forColumn: "parentId"),
            toolUseId: try row.decode(forColumn: "toolUseId"),
            summary: try row.decode(forColumn: "summary"),
            status: try StoredColumn.raw(EventStatus.self, row, "status"),
            attrs: try StoredColumn.json(RecordJSON.self, row, "attrs"),
            blobs: try StoredColumn.json(RecordJSON.self, row, "blobs"),
            prevHash: try row.decode(forColumn: "prevHash"),
            hash: try row.decode(forColumn: "hash"),
            // The actor has no column: it is read from the record itself.
            actor: row.hasColumn("canonical")
                ? (row["canonical"] as Data?).flatMap(EventActor.stored(in:)) : nil
        )
    }

    public func encode(to container: inout PersistenceContainer) throws {
        container["runId"] = runId.rawValue
        container["id"] = id
        container["ts"] = ts
        container["endTs"] = endTs
        container["kind"] = kind.rawValue
        container["source"] = source.rawValue
        container["trust"] = trust.rawValue
        container["parentId"] = parentId
        container["toolUseId"] = toolUseId
        container["summary"] = summary
        container["status"] = status.rawValue
        container["attrs"] = try StoredColumn.json(attrs)
        container["blobs"] = try StoredColumn.json(blobs)
        container["prevHash"] = prevHash
        container["hash"] = hash
    }
}

extension GRDB.Database {
    /// Inserts an event and its row in `events_fts` in the caller's transaction.
    /// `content` is the text the writer takes from the event's text blobs.
    ///
    /// The event is chained here, so every writer's events are.
    /// Returns the event as stored, with its `prevHash` and `hash`.
    @discardableResult
    public func insertEvent(_ event: Event, searchContent content: String? = nil) throws -> Event {
        // A `loss` event carries exactly the attributes of `LossEvent`.
        if event.kind == .loss, let problem = LossEvent.violation(attrs: event.attrs) {
            throw AviaryError(.invalidState, message: "A loss event was refused: \(problem).")
        }
        let chained = try chainEvent(event)
        let stored = chained?.event ?? event
        if let chained {
            try insertChained(chained)
            noteWritten(event.runId, seq: stored.id)
        } else {
            try stored.insert(self)
        }
        try execute(
            sql: "INSERT INTO events_fts (runId, eventId, summary, content) VALUES (?, ?, ?, ?)",
            arguments: [event.runId.rawValue, event.id, event.summary, content ?? ""])
        return stored
    }

    /// The events whose summary or content match `text`, in run and id order.
    ///
    /// The search syntax. The text is searched as one phrase, so characters
    /// that FTS5 reads as operators are taken literally.
    public func searchEvents(_ text: String, runId: RunID? = nil, limit: Int = 100) throws
        -> [Event]
    {
        let phrase = "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        var sql = """
            SELECT events.* FROM events_fts
            JOIN events ON events.runId = events_fts.runId AND events.id = events_fts.eventId
            WHERE events_fts MATCH ?
            """
        var arguments: StatementArguments = [phrase]
        if let runId {
            sql += " AND events_fts.runId = ?"
            arguments += [runId.rawValue]
        }
        sql += " ORDER BY events.runId, events.id LIMIT ?"
        arguments += [limit]
        return try Event.fetchAll(self, sql: sql, arguments: arguments)
    }
}
