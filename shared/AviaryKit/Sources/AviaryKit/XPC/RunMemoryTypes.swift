import Foundation

// `runMemory(runId)`: the memory files of one run, read from the
// project's saved agent state. Read only. Protocol 47.

/// The limits of a `runMemory` reply.
public enum RunMemoryLimits {
    /// The most bytes of one file. A larger file is cut.
    public static let maxFileBytes = 256 << 10
    /// The most bytes of all files together. Later files are left out.
    public static let maxTotalBytes = 2 << 20
}

/// One memory file of a run.
public struct RunMemoryFile: Codable, Sendable, Equatable {
    /// The path relative to the agent's home, always a memory path.
    public var path: String
    /// The text, cleaned of control characters other than line break and tab, possibly cut.
    public var text: String
    /// The size of the whole file.
    public var sizeBytes: Int64
    /// True when `text` is cut.
    public var truncated: Bool

    public init(path: String, text: String, sizeBytes: Int64, truncated: Bool) {
        self.path = path
        self.text = text
        self.sizeBytes = sizeBytes
        self.truncated = truncated
    }
}

/// Where the files came from.
public struct RunMemorySource: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case thisRun, earlierRun }
    public var kind: Kind
    /// The place of the saving run among the runs of the project and agent, counted from 1.
    public var runNumber: Int
    /// How many runs the project and agent have.
    public var runCount: Int

    public init(kind: Kind, runNumber: Int, runCount: Int) {
        self.kind = kind
        self.runNumber = runNumber
        self.runCount = runCount
    }
}

/// The reply of `runMemory`: no files and no source when nothing is saved.
public struct RunMemoryReply: Codable, Sendable, Equatable {
    public var files: [RunMemoryFile]
    public var source: RunMemorySource?
    /// Short notes, for example that some files were left out for size.
    public var notes: [String]
    /// True when the files were read from the running VM, false or nil when they are the
    /// memory saved on the Mac. A live reply has no `source`.
    public var live: Bool?

    public init(
        files: [RunMemoryFile], source: RunMemorySource?, notes: [String] = [], live: Bool? = nil
    ) {
        self.files = files
        self.source = source
        self.notes = notes
        self.live = live
    }

    public static let empty = RunMemoryReply(files: [], source: nil)
}
