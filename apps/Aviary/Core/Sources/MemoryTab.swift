import AviaryKit
import Foundation
import Observation

/// One write to the agent's memory, with the diff of what it wrote.
public struct MemoryEntry: Identifiable, Equatable, Sendable {
    public var id: Int { write.id }
    public let write: FileWrite
    /// The change in the form the Changes tab's diff view draws; nil when the input is cut or was
    /// not captured.
    public let diff: FileDiffReply?
    /// Why there is no diff: the input is cut or was not captured.
    public let note: String?
}

/// The wording of the Memory tab.
public enum MemoryTabText {
    public static let caption =
        "From the agent's own tool calls. Changes made another way are not shown."
    /// Shown for a call found through its summary, until the whole input arrives from its blob.
    public static let contentInText = "Content in the call's text."
    public static let empty = "The agent has not written to its memory in this run."
    public static let emptyInRange = "The agent wrote nothing to its memory in the selected time."
}

/// The Memory tab of a run's page: the writes to the agent's memory in time order, limited to the
/// selected range, each with its diff. All text is plain. A call whose input is cut
/// is read whole from its `text` blob when the app can load one.
@MainActor @Observable
public final class MemoryTabModel {
    /// Whole inputs read from blobs, by call event id.
    public private(set) var loaded: [Int: String] = [:]
    @ObservationIgnored private let runId: String
    @ObservationIgnored private let loader: (any EventBlobLoading)?
    @ObservationIgnored private var asked: Set<Int> = []

    /// The memory files kept from earlier runs or written in this one; nil without a
    /// daemon that serves them.
    public let files: RunMemoryModel?

    public init(
        runId: String, loader: (any EventBlobLoading)?, files: RunMemoryModel? = nil
    ) {
        self.runId = runId
        self.loader = loader
        self.files = files
    }

    /// The memory writes of `events` that touch `range` (all when nil), oldest first.
    public func entries(events: [Event], range: TraceTimeRange?) -> [MemoryEntry] {
        FileWrites.writes(from: events)
            .filter { $0.isMemory }
            .filter { range?.overlaps(from: $0.ts, to: $0.endTs) ?? true }
            .map { write in
                var edit = write.edit
                if case .unknown = edit, let text = loaded[write.id] {
                    edit = FileWrites.parse(input: text).edit
                }
                if let diff = FileWrites.diff(path: write.path, edit: edit) {
                    return MemoryEntry(write: write, diff: diff, note: nil)
                }
                var note = FileWrites.cutReason
                if case .unknown(let reason) = edit { note = reason }
                if write.hasBlob, loaded[write.id] == nil { note = MemoryTabText.contentInText }
                return MemoryEntry(write: write, diff: nil, note: note)
            }
    }

    /// Reads the whole input of each entry that has none and names a blob. Each is asked for once.
    public func load(_ entries: [MemoryEntry]) async {
        guard let loader else { return }
        for entry in entries where entry.diff == nil && entry.write.hasBlob {
            let id = entry.write.id
            guard !asked.contains(id) else { continue }
            asked.insert(id)
            guard
                let blob = try? await loader.blob(
                    runId: runId, eventId: id, name: TraceKeys.blobText)
            else { continue }
            if Task.isCancelled { return }
            let text = String(decoding: blob.data.prefix(FileWrites.maxInputBytes), as: UTF8.self)
            loaded[id] = text
        }
    }
}
