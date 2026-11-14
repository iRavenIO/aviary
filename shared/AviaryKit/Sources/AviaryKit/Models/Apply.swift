import Foundation

public enum ApplyMode: String, Sendable, Codable, CaseIterable {
    case auto, manual
}

/// Spec 13.10, table `applies`.
public struct Apply: Sendable, Equatable, Codable {
    // Spec is silent: the id type; kept as text.
    public var id: String
    public var runId: RunID
    public var changesetId: String
    public var mode: ApplyMode
    public var ts: EpochMicroseconds
    /// Files with their pre and post hashes.
    public var files: RecordJSON?
    public var undoneAt: EpochMicroseconds?

    public init(
        id: String, runId: RunID, changesetId: String, mode: ApplyMode, ts: EpochMicroseconds,
        files: RecordJSON? = nil, undoneAt: EpochMicroseconds? = nil
    ) {
        self.id = id
        self.runId = runId
        self.changesetId = changesetId
        self.mode = mode
        self.ts = ts
        self.files = files
        self.undoneAt = undoneAt
    }
}
