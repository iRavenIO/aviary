import Foundation

// Protocol 22 (rulings S6, S7, S9 of `context-plan.md`): a client lists the context entries the
// agent's definition names and reads the start of one file of an entry, out of a running VM.
// No path comes from the client: an entry is named by its id and a file by its number.

/// The folder a context entry's path is relative to.
public enum ContextEntryBase: String, Codable, Sendable, Equatable, CaseIterable {
    case home
    case workspace
}

/// What the guest answered for one entry.
public enum ContextEntryStatus: String, Codable, Sendable, Equatable, CaseIterable {
    /// The entry was listed.
    case ok
    /// The entry's file or folder does not exist in the VM.
    case notFound
    /// The guest refused: the entry is a link, not a regular file or folder, or the agent's
    /// user cannot read it.
    case refused
    /// The guest could not list it.
    case failed
}

/// One file of an entry's listing: its path relative to the entry (empty when the entry is a
/// file) and its size in bytes. The daemon replaced every control character and every bidi
/// mark in `name` with U+FFFD.
public struct ContextFileItem: Codable, Sendable, Equatable {
    public var name: String
    public var size: Int

    public init(name: String, size: Int) {
        self.name = name
        self.size = size
    }
}

/// One context entry of the agent's definition with the guest's listing of it.
public struct ContextEntryListing: Codable, Sendable, Equatable {
    public var id: String
    /// From the agent's definition, not from the guest.
    public var title: String
    public var base: ContextEntryBase
    /// True for a folder, false for one file.
    public var folder: Bool
    public var status: ContextEntryStatus
    /// In the guest's order; the number of a file is its place here. Empty unless `status` is
    /// `ok`.
    public var files: [ContextFileItem]

    public init(
        id: String, title: String, base: ContextEntryBase, folder: Bool,
        status: ContextEntryStatus, files: [ContextFileItem]
    ) {
        self.id = id
        self.title = title
        self.base = base
        self.folder = folder
        self.status = status
        self.files = files
    }
}

/// `contextFiles(ContextFilesRequest) -> ContextFilesReply`.
public struct ContextFilesRequest: Codable, Sendable, Equatable {
    public var runId: String

    public init(runId: String) {
        self.runId = runId
    }
}

/// The reply of `contextFiles`: every entry of the agent's definition, in its order.
public struct ContextFilesReply: Codable, Sendable, Equatable {
    public var entries: [ContextEntryListing]

    public init(entries: [ContextEntryListing]) {
        self.entries = entries
    }
}

/// `readContextFile(ContextFileRequest) -> ContextFileReply`: file `index` of the listing of
/// entry `entry`.
public struct ContextFileRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var entry: String
    public var index: Int

    public init(runId: String, entry: String, index: Int) {
        self.runId = runId
        self.entry = entry
        self.index = index
    }
}

/// The reply of `readContextFile`: the start of the file as text, at most 256 KiB of it.
/// Bytes that are not UTF-8, control characters other than newline and tab, and bidi marks are
/// replaced with U+FFFD. Show it as plain text.
public struct ContextFileReply: Codable, Sendable, Equatable {
    public var text: String
    /// The file's full size in bytes.
    public var size: Int
    /// True when `text` holds only the start of the file.
    public var truncated: Bool

    public init(text: String, size: Int, truncated: Bool) {
        self.text = text
        self.size = size
        self.truncated = truncated
    }
}
