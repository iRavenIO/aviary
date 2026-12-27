import AviaryKit
import Foundation
import GRDB

// GRDB mapping for the tables `checkpoints`, `changesets`, `changes` and `applies`. The `changes.flags` column holds a JSON object with the keys `flags`,
// `oldPath`, `reason` and `baseMode` (see `Change`); it is NULL when all four are empty.

private struct ChangeExtras: Codable {
    var flags: [String]?
    var oldPath: String?
    var reason: String?
    var baseMode: Int?
}

extension Checkpoint: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "checkpoints"

    public init(row: Row) throws {
        let runText: String = try row.decode(forColumn: "runId")
        guard let runId = RunID(rawValue: runText) else {
            throw StoredColumn.invalid(row, "runId", "holds \"\(runText)\", which is not a run id")
        }
        self.init(
            runId: runId, n: try row.decode(forColumn: "n"), ts: try row.decode(forColumn: "ts"),
            trigger: try StoredColumn.raw(CheckpointTrigger.self, row, "trigger"),
            complete: try StoredColumn.bool(row, "complete"),
            path: try row.decode(forColumn: "path"))
    }

    public func encode(to container: inout PersistenceContainer) throws {
        container["runId"] = runId.rawValue
        container["n"] = n
        container["ts"] = ts
        container["trigger"] = trigger.rawValue
        container["complete"] = complete
        container["path"] = path
    }
}

extension ChangeSet: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "changesets"

    public init(row: Row) throws {
        let runText: String = try row.decode(forColumn: "runId")
        guard let runId = RunID(rawValue: runText) else {
            throw StoredColumn.invalid(row, "runId", "holds \"\(runText)\", which is not a run id")
        }
        self.init(
            id: try row.decode(forColumn: "id"), runId: runId,
            checkpointN: try row.decode(forColumn: "checkpointN"),
            state: try StoredColumn.raw(ChangeSetState.self, row, "state"),
            incomplete: try StoredColumn.bool(row, "incomplete"),
            stats: try StoredColumn.json(ChangeSetStats.self, row, "stats"),
            createdAt: try row.decode(forColumn: "createdAt"),
            decidedAt: try row.decode(forColumn: "decidedAt"))
    }

    public func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id
        container["runId"] = runId.rawValue
        container["checkpointN"] = checkpointN
        container["state"] = state.rawValue
        container["incomplete"] = incomplete
        container["stats"] = try StoredColumn.json(stats)
        container["createdAt"] = createdAt
        container["decidedAt"] = decidedAt
    }
}

extension Change: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "changes"

    public init(row: Row) throws {
        let extras = try StoredColumn.json(ChangeExtras.self, row, "flags")
        var flags = Set<ChangeFlag>()
        for name in extras?.flags ?? [] {
            guard let flag = ChangeFlag(rawValue: name) else {
                throw StoredColumn.invalid(row, "flags", "holds the unknown flag \"\(name)\"")
            }
            flags.insert(flag)
        }
        self.init(
            changesetId: try row.decode(forColumn: "changesetId"),
            path: try row.decode(forColumn: "path"),
            kind: try StoredColumn.raw(ChangeKind.self, row, "kind"), flags: flags,
            oldPath: extras?.oldPath, reason: extras?.reason,
            baseHash: try row.decode(forColumn: "baseHash"),
            agentHash: try row.decode(forColumn: "agentHash"),
            mode: try row.decode(forColumn: "mode"), baseMode: extras?.baseMode,
            decision: try StoredColumn.raw(ChangeDecision.self, row, "decision"))
    }

    public func encode(to container: inout PersistenceContainer) throws {
        container["changesetId"] = changesetId
        container["path"] = path
        container["kind"] = kind.rawValue
        if flags.isEmpty && oldPath == nil && reason == nil && baseMode == nil {
            container["flags"] = nil as String?
        } else {
            container["flags"] = try StoredColumn.json(
                ChangeExtras(
                    flags: flags.isEmpty ? nil : flags.sorted().map(\.rawValue),
                    oldPath: oldPath, reason: reason, baseMode: baseMode))
        }
        container["baseHash"] = baseHash
        container["agentHash"] = agentHash
        container["mode"] = mode
        container["decision"] = decision.rawValue
    }
}

extension Apply: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "applies"

    public init(row: Row) throws {
        let runText: String = try row.decode(forColumn: "runId")
        guard let runId = RunID(rawValue: runText) else {
            throw StoredColumn.invalid(row, "runId", "holds \"\(runText)\", which is not a run id")
        }
        self.init(
            id: try row.decode(forColumn: "id"), runId: runId,
            changesetId: try row.decode(forColumn: "changesetId"),
            mode: try StoredColumn.raw(ApplyMode.self, row, "mode"),
            ts: try row.decode(forColumn: "ts"),
            files: try StoredColumn.json([ApplyFileEntry].self, row, "files") ?? [],
            undoneAt: try row.decode(forColumn: "undoneAt"))
    }

    public func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id
        container["runId"] = runId.rawValue
        container["changesetId"] = changesetId
        container["mode"] = mode.rawValue
        container["ts"] = ts
        container["files"] = try StoredColumn.json(files)
        container["undoneAt"] = undoneAt
    }
}
