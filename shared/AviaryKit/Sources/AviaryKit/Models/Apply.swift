import Foundation

public enum ApplyMode: String, Sendable, Codable, CaseIterable {
    case auto, manual
}

/// One file of an apply, with the hash and mode before and after (spec 13.10, `applies.files`).
/// A nil hash means the file did not exist on that side.
public struct ApplyFileEntry: Sendable, Equatable, Codable {
    public var path: String
    public var preHash: String?
    public var postHash: String?
    public var preMode: Int?
    public var postMode: Int?

    public init(
        path: String, preHash: String? = nil, postHash: String? = nil, preMode: Int? = nil,
        postMode: Int? = nil
    ) {
        self.path = path
        self.preHash = preHash
        self.postHash = postHash
        self.preMode = preMode
        self.postMode = postMode
    }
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
    public var files: [ApplyFileEntry]
    public var undoneAt: EpochMicroseconds?

    public init(
        id: String, runId: RunID, changesetId: String, mode: ApplyMode, ts: EpochMicroseconds,
        files: [ApplyFileEntry] = [], undoneAt: EpochMicroseconds? = nil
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
