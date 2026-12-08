import AviaryKit
import Foundation
import Observation

/// The two history calls of the run's page (ruling E71). Tests use a fake.
public protocol FileHistoryClient: Sendable {
    func fileHistory(_ request: FileHistoryRequest) async throws -> FileHistoryReply
    func fileVersionDiff(_ request: FileVersionDiffRequest) async throws -> FileDiffReply
}

/// The wording of the history list.
public enum FileHistoryText {
    public static let button = "History"
    public static let loading = "Loading the history..."
    public static let empty = "No change to this file was recorded in this run."
    public static let unavailable = "Aviary's background service is not available."
    public static let truncated = "The run has more versions than this list holds."
    public static let notStored = "The content of this version was not kept, so there is no diff."
    public static let noTool = "no tool call"
    public static let diffFailed = "The diff could not be made."
    public static let cutInput = "The input of the tool call is cut, so the change cannot be shown."

    /// "create", "change" or "delete" in the words of the list.
    public static func op(_ op: String) -> String {
        switch op {
        case "create": "created"
        case "delete": "deleted"
        default: "changed"
        }
    }
}

/// Where a row of the history comes from.
public enum FileHistorySource: Equatable, Sendable {
    /// The host watcher saw the file change.
    case watcher(seq: Int)
    /// Only a tool call of the agent is known (a memory file in the guest's home, ruling E72).
    case toolCall
}

/// One line of a file's history.
public struct FileHistoryRow: Identifiable, Equatable, Sendable {
    public let id: String
    public let ts: EpochMicroseconds
    /// `create`, `change` or `delete`.
    public let op: String
    public let source: FileHistorySource
    /// The version's own path (watcher rows); the tool's path otherwise.
    public let path: String
    public let stored: Bool
    /// The tool call whose span holds the time of the version, or the call itself.
    public let tool: String?
    public let toolEventId: Int?
    /// The diff a tool call row holds in its input, when it is whole.
    public let toolDiff: FileDiffReply?
    /// Why a tool call row has no diff.
    public let toolNote: String?
}

/// What the app knows of the diff of one row.
public enum FileHistoryDiffState: Equatable, Sendable {
    case loading
    case ready(FileDiffReply)
    case note(String)
}

/// The history of one file of a run: the versions the daemon recorded, merged with the agent's
/// own tool calls that wrote it, each linked to the tool call whose span holds its time.
@MainActor @Observable
public final class FileHistoryModel {
    /// A version is written after the tool call ends (the watcher waits 500 ms before it reads
    /// the file), so a call's span is taken as this much longer, in microseconds.
    public static let grace: Int64 = 1_000_000

    public let runId: String
    public let path: String
    public private(set) var rows: [FileHistoryRow] = []
    public private(set) var truncated = false
    public private(set) var isLoaded = false
    public private(set) var failure: String? {
        didSet { AppLog.showed(failure, on: "FileHistoryModel") }
    }
    public private(set) var expanded: Set<String> = []
    public private(set) var diffs: [String: FileHistoryDiffState] = [:]

    @ObservationIgnored private let client: (any FileHistoryClient)?

    public init(runId: String, path: String, client: (any FileHistoryClient)?) {
        self.runId = runId
        self.path = path
        self.client = client
    }

    /// Whether the tool call's guest path is this file. An absolute `path` (a tool's path) is
    /// matched by its tail; a path of the project is matched whole.
    static func same(version: String, as path: String) -> Bool {
        if !path.hasPrefix("/") { return version == path }
        let a = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let b = version.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return !b.isEmpty && (a == b || a.hasSuffix("/" + b))
    }

    /// Merges versions and tool writes into rows, oldest first. A tool write that a version
    /// links to is not a row of its own: the version is the row and names the tool.
    public static func merge(
        versions: [FileVersion], writes: [FileWrite], path: String
    ) -> [FileHistoryRow] {
        let mine = writes.filter {
            $0.op != .read && (path.hasPrefix("/") ? $0.path == path : $0.touches(changePath: path))
        }
        var linked = Set<Int>()
        var rows: [FileHistoryRow] = []
        for version in versions where same(version: version.path, as: path) {
            let call = link(ts: version.ts, writes: mine)
            if let call { linked.insert(call.id) }
            rows.append(
                FileHistoryRow(
                    id: "v\(version.path)#\(version.seq)", ts: version.ts, op: version.op,
                    source: .watcher(seq: version.seq), path: version.path,
                    stored: version.stored, tool: call?.tool, toolEventId: call?.id,
                    toolDiff: nil, toolNote: nil))
        }
        for write in mine where !linked.contains(write.id) {
            let diff = FileWrites.diff(path: write.path, edit: write.edit)
            var note: String?
            if diff == nil {
                if case .unknown(let reason) = write.edit {
                    note = reason
                } else {
                    note = FileHistoryText.cutInput
                }
            }
            rows.append(
                FileHistoryRow(
                    id: "t\(write.id)", ts: write.ts, op: write.op == .write ? "create" : "change",
                    source: .toolCall, path: write.path, stored: diff != nil, tool: write.tool,
                    toolEventId: write.id, toolDiff: diff, toolNote: note))
        }
        return rows.sorted { ($0.ts, $0.id) < ($1.ts, $1.id) }
    }

    /// The tool call whose span holds `ts`; the latest one that began before it when several do.
    static func link(ts: EpochMicroseconds, writes: [FileWrite]) -> FileWrite? {
        writes.filter { $0.ts <= ts && ts <= $0.endTs + grace }.max { $0.ts < $1.ts }
    }

    /// Reads the versions from the daemon and merges them with the tool writes of `events`.
    public func load(events: [Event]) async {
        let writes = FileWrites.writes(from: events)
        var versions: [FileVersion] = []
        if let client {
            do {
                let request = FileHistoryRequest(
                    runId: runId, path: path.hasPrefix("/") ? nil : path)
                let reply = try await client.fileHistory(request)
                versions = reply.versions
                truncated = reply.truncated
                failure = nil
            } catch {
                failure = FileHistoryText.unavailable
            }
        } else {
            failure = FileHistoryText.unavailable
        }
        if Task.isCancelled { return }
        rows = Self.merge(versions: versions, writes: writes, path: path)
        isLoaded = true
    }

    /// Opens or closes a row; the diff of a daemon version is asked for once.
    public func toggle(_ row: FileHistoryRow) async {
        if expanded.contains(row.id) {
            expanded.remove(row.id)
            return
        }
        expanded.insert(row.id)
        guard diffs[row.id] == nil else { return }
        switch row.source {
        case .toolCall:
            if let diff = row.toolDiff {
                diffs[row.id] = .ready(diff)
            } else {
                diffs[row.id] = .note(row.toolNote ?? FileHistoryText.cutInput)
            }
        case .watcher(let seq):
            guard row.stored else {
                diffs[row.id] = .note(FileHistoryText.notStored)
                return
            }
            guard let client else {
                diffs[row.id] = .note(FileHistoryText.unavailable)
                return
            }
            diffs[row.id] = .loading
            do {
                let reply = try await client.fileVersionDiff(
                    FileVersionDiffRequest(runId: runId, path: row.path, seq: seq))
                diffs[row.id] = .ready(reply)
            } catch {
                diffs[row.id] = .note(FileHistoryText.diffFailed)
            }
        }
    }

    /// The header of a row's diff.
    public func badge(of row: FileHistoryRow) -> DiffBadge {
        switch row.op {
        case "create": .added
        case "delete": .deleted
        default: .changed
        }
    }
}
