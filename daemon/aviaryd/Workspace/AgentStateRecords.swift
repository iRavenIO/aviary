import AviaryKit
import Foundation

// Saved agent state (plan ruling T15, amendments A2 and A6). Every value in a record comes from
// the guest and is hostile. Paths are compared as UTF-8 bytes, never as Swift strings, because
// Swift compares strings by canonical equivalence and two names that look equal here can be two
// different names in the guest's file system.

/// The limits of one saved state. A save beyond any of them is refused as a whole.
public struct AgentStateLimits: Sendable, Equatable {
    /// The most files.
    public var maxFiles: Int
    /// The most bytes in one file.
    public var maxFileBytes: UInt64
    /// The most bytes of all files together.
    public var maxTotalBytes: UInt64
    /// The most bytes in one path, in UTF-8.
    public var maxPathBytes: Int

    /// The limits of ruling T15: 20,000 files, 64 MiB per file, 256 MiB together, 1,024 bytes
    /// per path.
    public static let standard = AgentStateLimits(
        maxFiles: 20_000, maxFileBytes: 64 << 20, maxTotalBytes: 256 << 20, maxPathBytes: 1_024)

    public init(maxFiles: Int, maxFileBytes: UInt64, maxTotalBytes: UInt64, maxPathBytes: Int) {
        self.maxFiles = maxFiles
        self.maxFileBytes = maxFileBytes
        self.maxTotalBytes = maxTotalBytes
        self.maxPathBytes = maxPathBytes
    }
}

/// The head of one file record: where the file goes below the guest home, its mode, and how
/// many bytes follow.
public struct AgentStateFileHeader: Sendable, Equatable {
    /// The path relative to the guest home, for example `.claude/todos/a.json`.
    public let path: String
    /// The permission bits, at most `0o777`.
    public let mode: UInt32
    /// The number of bytes of the file.
    public let byteCount: UInt64

    public init(path: String, mode: UInt32, byteCount: UInt64) {
        self.path = path
        self.mode = mode
        self.byteCount = byteCount
    }
}

/// The rules for one relative path, on its UTF-8 bytes.
enum AgentStatePath {
    /// Why the path is refused, or nil when it is a plain relative path.
    static func problem(_ bytes: [UInt8], maxBytes: Int) -> String? {
        if bytes.isEmpty { return "is empty" }
        if bytes.count > maxBytes { return "is \(bytes.count) bytes long; at most \(maxBytes)" }
        if bytes.first == UInt8(ascii: "/") { return "is absolute" }
        if bytes.contains(0) { return "holds a NUL byte" }
        for part in bytes.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false) {
            if part.isEmpty { return "has an empty part" }
            if part.elementsEqual([UInt8(ascii: ".")]) { return "has a . part" }
            if part.elementsEqual([UInt8(ascii: "."), UInt8(ascii: ".")]) {
                return "has a .. part"
            }
        }
        return nil
    }
}

/// Checks a stream of records against the `persist` entries and the limits. It sees no file
/// system; it only counts. A thrown error means the whole save is refused.
///
/// The order is: `file`, then `bytes` until the file's byte count is reached, then the next
/// `file`, and last `end`.
public struct AgentStateRecordChecker {
    public let limits: AgentStateLimits
    /// The `persist` entries relative to the home, as bytes.
    private let entries: [[UInt8]]
    /// The files seen, as bytes, to refuse a path twice. At most `maxFiles` paths of at most
    /// `maxPathBytes` each.
    private var files = Set<[UInt8]>()
    /// The bytes still due for the current file.
    private var due: UInt64 = 0
    private var ended = false

    /// The files accepted so far.
    public private(set) var fileCount = 0
    /// The bytes of all files declared so far.
    public private(set) var totalBytes: UInt64 = 0

    /// `persist` holds the definition's entries as written, `~/...`, checked by
    /// `PersistEntry.check` (plan ruling T16).
    public init(persist: [String], limits: AgentStateLimits = .standard) throws {
        self.limits = limits
        do {
            entries = try PersistEntry.check(persist)
        } catch {
            throw AviaryError(
                .internal, message: "The agent definition is not valid: \(error.description).")
        }
    }

    /// Accepts the head of the next file.
    public mutating func file(_ header: AgentStateFileHeader) throws {
        guard !ended else { throw Self.refused("a record came after the end record") }
        guard due == 0 else {
            throw Self.refused("a file began before the previous file's bytes were all sent")
        }
        let bytes = Array(header.path.utf8)
        let shown = Self.shown(header.path)
        if let reason = AgentStatePath.problem(bytes, maxBytes: limits.maxPathBytes) {
            throw Self.refused("the path \(shown) \(reason)")
        }
        // A path that equals an entry is a file entry (C-2); compared by whole parts.
        guard entries.contains(where: { PersistEntry.isAtOrBelow(bytes, $0) }) else {
            throw Self.refused("the path \(shown) is not a persist entry or below one")
        }
        // Spec is silent on modes other than permission bits: set-id, sticky and type bits are
        // refused, not cleared, so a guest that sends them is noticed.
        guard header.mode & ~UInt32(0o777) == 0 else {
            throw Self.refused(
                "the file \(shown) has mode \(String(header.mode, radix: 8)), more than permission bits"
            )
        }
        guard fileCount < limits.maxFiles else {
            throw Self.overLimit("more than \(limits.maxFiles) files")
        }
        guard header.byteCount <= limits.maxFileBytes else {
            throw Self.overLimit("the file \(shown) is larger than \(limits.maxFileBytes) bytes")
        }
        let (sum, overflow) = totalBytes.addingReportingOverflow(header.byteCount)
        guard !overflow, sum <= limits.maxTotalBytes else {
            throw Self.overLimit("the files together are larger than \(limits.maxTotalBytes) bytes")
        }
        // Spec is silent on a path sent twice: it is refused. A file where another file needs
        // a folder is found at the end record, from the paths kept here (ruling T17, D-1).
        guard files.insert(bytes).inserted else {
            throw Self.refused("the path \(shown) is sent twice")
        }
        fileCount += 1
        totalBytes = sum
        due = header.byteCount
    }

    /// Accepts `count` bytes of the current file.
    public mutating func bytes(_ count: Int) throws {
        guard !ended else { throw Self.refused("bytes came after the end record") }
        guard count >= 0, UInt64(count) <= due else {
            throw Self.refused("a file sent more bytes than its record declared")
        }
        due -= UInt64(count)
    }

    /// Accepts the end record. The count and the byte total must match what came before.
    public mutating func end(count: UInt64, totalBytes declared: UInt64) throws {
        guard !ended else { throw Self.refused("the end record came twice") }
        guard due == 0 else { throw Self.refused("the last file's bytes were not all sent") }
        guard count == UInt64(fileCount), declared == totalBytes else {
            throw Self.refused(
                "the end record says \(count) files and \(declared) bytes, "
                    + "but \(fileCount) files and \(totalBytes) bytes came")
        }
        // Plan ruling T17, D-1: a file that another record needs as a folder can never be
        // restored, whichever of the two came first. The earlier stored state stays.
        if let parent = BulkPathOrder.fileAboveRecord(files) {
            throw Self.refused(
                "the file \(Self.shown(String(decoding: parent, as: UTF8.self))) is also the "
                    + "folder of another file")
        }
        ended = true
    }

    /// True once the end record was accepted.
    public var isComplete: Bool { ended }

    /// A path for a message: quoted, cut to 120 characters, control characters replaced.
    static func shown(_ path: String) -> String {
        let cleaned = String(
            path.unicodeScalars.prefix(120).map {
                $0.properties.generalCategory == .control ? "?" : Character($0)
            })
        return "\"" + cleaned + (path.unicodeScalars.count > 120 ? "...\"" : "\"")
    }

    static func refused(_ reason: String) -> AviaryError {
        AviaryError(.invalidState, message: "The saved agent state was refused: \(reason).")
    }

    static func overLimit(_ reason: String) -> AviaryError {
        AviaryError(.capacity, message: "The saved agent state was refused: \(reason).")
    }
}
