import AviaryKit
import AviaryStorage
import AviaryWorkspace
import Foundation
import GRDB

/// What the run's row says about its final checkpoint. Spec is silent on where: the
/// `checkpoints` table has no reason column and `runs` no timing column, so this goes into
/// `runs.stats` under `checkpoint`, next to `failureReason` (H4, H24, H31).
public struct CheckpointSummary: Sendable, Equatable {
    /// Why the checkpoint is incomplete; empty when it is complete.
    public var incomplete: [String] = []
    /// Why there is no clone and so no change set, or nil.
    public var noChangeSet: String?
    /// Why the diff failed, or nil.
    public var diffFailure: String?
    /// The id of the stored change set, or nil.
    public var changeSet: String?
    /// Milliseconds per step: `flush`, `pause`, `clone`, `diff` (H31).
    public var timings: [String: Int] = [:]
    /// The number of entries the clone made (files, folders and links).
    public var entries: Int?

    public init() {}

    var json: RecordJSON {
        var members: [String: RecordJSON] = [
            "complete": .bool(incomplete.isEmpty && noChangeSet == nil),
            "timingsMs": .object(timings.mapValues { .int(Int64($0)) }),
        ]
        if !incomplete.isEmpty { members["incomplete"] = .array(incomplete.map(RecordJSON.string)) }
        if let noChangeSet { members["noChangeSet"] = .string(noChangeSet) }
        if let diffFailure { members["diffFailure"] = .string(diffFailure) }
        if let changeSet { members["changeSet"] = .string(changeSet) }
        if let entries { members["entries"] = .int(Int64(entries)) }
        return .object(members)
    }

    init(json: RecordJSON?) {
        guard case .object(let members)? = json else { return }
        if case .array(let list)? = members["incomplete"] {
            incomplete = list.compactMap { if case .string(let s) = $0 { s } else { nil } }
        }
        if case .string(let s)? = members["noChangeSet"] { noChangeSet = s }
        if case .string(let s)? = members["diffFailure"] { diffFailure = s }
        if case .string(let s)? = members["changeSet"] { changeSet = s }
        if case .int(let n)? = members["entries"] { entries = Int(n) }
        if case .object(let times)? = members["timingsMs"] {
            for (key, value) in times { if case .int(let n) = value { timings[key] = Int(n) } }
        }
    }
}

/// The settings of one run that the checkpoint and its diff need, read from the run's stored
/// effective configuration, so a restart reads the same ones (H13).
struct CheckpointRunSettings: Sendable, Equatable {
    var exclude: [String] = []
    var vmLocal: [String] = CloneWalk.defaultVMLocalNames
    var protected: [String] = []

    init() {}

    /// Reads `run.security.exclude`, `run.filesystem.vmLocal` and `run.changes.protected`. A
    /// key that is missing or of another type keeps its default.
    init(effectiveConfig: RecordJSON?) {
        func strings(_ path: [String]) -> [String]? {
            var node = effectiveConfig
            for key in path {
                guard case .object(let members)? = node else { return nil }
                node = members[key]
            }
            guard case .array(let list)? = node else { return nil }
            return list.compactMap { if case .string(let s) = $0 { s } else { nil } }
        }
        exclude = strings(["run", "security", "exclude"]) ?? []
        vmLocal = strings(["run", "filesystem", "vmLocal"]) ?? CloneWalk.defaultVMLocalNames
        protected = strings(["run", "changes", "protected"]) ?? []
    }
}

extension GRDB.Database {
    /// Writes `summary` into `runs.stats` under `checkpoint`, keeping every other member.
    func setCheckpointSummary(_ summary: CheckpointSummary, runId: RunID) throws {
        guard let run = try run(id: runId) else {
            throw AviaryError(.notFound, message: "The run \(runId.rawValue) does not exist.")
        }
        var members: [String: RecordJSON] = [:]
        if case .object(let old)? = run.stats { members = old }
        members["checkpoint"] = summary.json
        let data = try JSONEncoder().encode(RecordJSON.object(members))
        try execute(
            sql: "UPDATE runs SET stats = ? WHERE id = ?",
            arguments: [String(decoding: data, as: UTF8.self), runId.rawValue])
    }

    /// The checkpoint summary of a run, or nil when none was written.
    func checkpointSummary(runId: RunID) throws -> CheckpointSummary? {
        guard let run = try run(id: runId), case .object(let members)? = run.stats,
            let json = members["checkpoint"]
        else { return nil }
        return CheckpointSummary(json: json)
    }

    /// Removes the row of checkpoint `n`, for a clone that turned out not to be whole.
    func deleteCheckpoint(runId: RunID, n: Int) throws {
        try execute(
            sql: "DELETE FROM checkpoints WHERE runId = ? AND n = ?",
            arguments: [runId.rawValue, n])
    }
}
