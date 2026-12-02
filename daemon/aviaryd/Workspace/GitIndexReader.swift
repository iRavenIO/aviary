import CryptoKit
import Foundation

/// One path the git index tracks.
public struct GitIndexEntry: Sendable, Equatable {
    /// The path relative to the repository root, `/` separated. Bytes that are not UTF-8 are
    /// shown as U+FFFD.
    public let path: String
    /// The mode git records: a regular file, a symbolic link or a submodule (gitlink).
    public let mode: UInt32

    public init(path: String, mode: UInt32) {
        self.path = path
        self.mode = mode
    }

    /// True for a submodule, which is a folder in the working tree.
    public var isGitlink: Bool { mode & 0o170000 == 0o160000 }
}

/// What the reader made of an index file.
public enum GitIndexResult: Sendable, Equatable {
    /// Every entry of the index, in the order of the file. A path in conflict appears once per
    /// stage.
    case tracked([GitIndexEntry])
    /// The paths are not listed. The reason is a sentence for the person using Aviary.
    case notListed(reason: String)
}

/// A parser for `.git/index` (amendment A5, plan ruling T7). It works on bytes only and opens
/// no file, so it can be fuzzed. The bytes come from any cloned project and are untrusted:
/// every count, length and offset is checked before it is used, and anything the reader does
/// not understand gives "not listed", never a guess.
///
/// It reads versions 2, 3 and 4 (with prefix-compressed names). It reads no extension: it
/// walks their headers only, and a split index (`link`), a sparse index (`sdir`) or any other
/// extension git calls required gives "not listed".
public enum GitIndexReader {
    /// The largest index file that is read (plan ruling T9: a starting value).
    public static let maxIndexBytes = 128 * 1024 * 1024
    /// The most entries an index may hold (plan ruling T9: a starting value).
    public static let maxEntries = 2_000_000
    /// The longest path of one entry, in bytes (plan ruling T9: a starting value).
    public static let maxNameBytes = 4096
    /// The most bytes all paths together may take once expanded. Spec is silent: a version 4
    /// index can expand 64 bytes of file into a 4,096-byte path, so the expanded names are held
    /// to the file size limit, which is what a version 2 index of the same paths could hold.
    public static let maxTotalNameBytes = maxIndexBytes

    static let notListedPrefix = "The git index"

    /// Parses an index file and keeps every entry. `TrackedExcluded` uses `scanChecked`, which
    /// keeps nothing (review A finding 1.3).
    public static func parse(_ bytes: [UInt8]) -> GitIndexResult {
        var entries: [GitIndexEntry] = []
        if let reason = scanChecked(bytes, visit: { entries.append($0) }) {
            return .notListed(reason: reason)
        }
        return .tracked(entries)
    }

    /// Checks the trailing checksum, then walks the entries and calls `visit` for each. Returns
    /// nil when the whole index was read, or the reason it is not listed. On a reason, entries
    /// already visited must be thrown away by the caller. `visit` is called for one reading of
    /// the file only, so nothing needs to be undone between tries.
    ///
    /// The trailing checksum tells SHA-1 from SHA-256 repositories. Spec is silent: an index
    /// written with `index.skipHash` ends in zeros; it is read as SHA-1 first, then as SHA-256.
    public static func scanChecked(_ bytes: [UInt8], visit: (GitIndexEntry) -> Void) -> String? {
        switch checksum(bytes) {
        case .refused(let reason):
            return reason
        case .hashSize(let size):
            return scan(bytes, hashSize: size, visit: visit)
        }
    }

    private enum Checksum {
        case hashSize(Int)
        case refused(String)
    }

    private static func checksum(_ bytes: [UInt8]) -> Checksum {
        guard bytes.count <= maxIndexBytes else {
            return .refused("\(notListedPrefix) is larger than \(maxIndexBytes / 1024 / 1024) MiB.")
        }
        if case .notListed(let reason) = checkHeader(bytes) { return .refused(reason) }
        if bytes.count >= 12 + 20 {
            let trailer = Array(bytes[(bytes.count - 20)...])
            let digest = Array(Insecure.SHA1.hash(data: bytes[..<(bytes.count - 20)]))
            if trailer == digest { return .hashSize(20) }
        }
        if bytes.count >= 12 + 32 {
            let trailer = Array(bytes[(bytes.count - 32)...])
            let digest = Array(SHA256.hash(data: bytes[..<(bytes.count - 32)]))
            if trailer == digest { return .hashSize(32) }
        }
        if bytes.count >= 12 + 20, bytes[(bytes.count - 20)...].allSatisfy({ $0 == 0 }) {
            // A dry run that keeps nothing picks the hash size.
            guard let first = scan(bytes, hashSize: 20, visit: { _ in }) else {
                return .hashSize(20)
            }
            if bytes.count >= 12 + 32, bytes[(bytes.count - 32)...].allSatisfy({ $0 == 0 }),
                scan(bytes, hashSize: 32, visit: { _ in }) == nil
            {
                return .hashSize(32)
            }
            return .refused(first)
        }
        return .refused("\(notListedPrefix) is damaged: its checksum does not match.")
    }

    private static func checkHeader(_ bytes: [UInt8]) -> GitIndexResult? {
        guard bytes.count >= 12 else {
            return .notListed(reason: "\(notListedPrefix) is cut short.")
        }
        guard bytes[0] == 0x44, bytes[1] == 0x49, bytes[2] == 0x52, bytes[3] == 0x43 else {
            return .notListed(reason: "\(notListedPrefix) does not start with the DIRC signature.")
        }
        let version = be32(bytes, 4)
        guard (2...4).contains(version) else {
            return .notListed(
                reason:
                    "\(notListedPrefix) has version \(version); Aviary reads versions 2, 3 and 4.")
        }
        return nil
    }

    /// Parses without checking the trailing checksum, for tests. `hashSize` is 20 (SHA-1) or 32
    /// (SHA-256); the last `hashSize` bytes are the checksum and are not read.
    static func parseUnchecked(_ bytes: [UInt8], hashSize: Int) -> GitIndexResult {
        var entries: [GitIndexEntry] = []
        if let reason = scan(bytes, hashSize: hashSize, visit: { entries.append($0) }) {
            return .notListed(reason: reason)
        }
        return .tracked(entries)
    }

    /// Walks the entries and calls `visit` for each. Returns nil when the whole index was
    /// read, or the reason it is not listed. On a reason, entries already visited must be
    /// thrown away by the caller.
    static func scan(
        _ bytes: [UInt8], hashSize: Int, visit: (GitIndexEntry) -> Void
    ) -> String? {
        let damaged = "\(notListedPrefix) is damaged"
        guard hashSize == 20 || hashSize == 32 else { return "\(damaged)." }
        guard bytes.count <= maxIndexBytes else { return "\(notListedPrefix) is too large." }
        if case .notListed(let reason) = checkHeader(bytes) { return reason }
        guard bytes.count >= 12 + hashSize else { return "\(notListedPrefix) is cut short." }
        let version = be32(bytes, 4)
        let count = Int(be32(bytes, 8))
        let end = bytes.count - hashSize
        guard count <= maxEntries else {
            return "\(notListedPrefix) has more than \(maxEntries) entries."
        }
        let fixed = 40 + hashSize + 2
        // The smallest entry: the fixed part, a name of one byte (or, in version 4, the strip
        // count) and its terminator.
        guard count * (fixed + 2) <= end - 12 else {
            return "\(damaged): it counts more entries than it holds."
        }
        var at = 12
        var previous: [UInt8] = []
        var totalNames = 0
        for _ in 0..<count {
            guard at <= end - fixed else { return "\(notListedPrefix) is cut short." }
            let mode = be32(bytes, at + 24)
            let flags = Int(be16(bytes, at + 40 + hashSize))
            var p = at + fixed
            if flags & 0x4000 != 0 {
                guard version >= 3 else { return "\(damaged): extended flags in version 2." }
                guard p <= end - 2 else { return "\(notListedPrefix) is cut short." }
                // Only skip-worktree and intent-to-add are defined; git refuses any other bit.
                guard Int(be16(bytes, p)) & ~0x6000 == 0 else {
                    return "\(damaged): unknown extended flags."
                }
                p += 2
            }
            let lengthField = flags & 0xFFF
            var name: [UInt8]
            if version == 4 {
                guard let (strip, after) = varint(bytes, p, end: end, max: previous.count) else {
                    return "\(damaged): a path prefix is wrong."
                }
                guard let nul = terminator(bytes, after, end: end, max: maxNameBytes) else {
                    return nameFault(bytes, after, end: end)
                }
                name = Array(previous[..<(previous.count - strip)])
                name.append(contentsOf: bytes[after..<nul])
                guard name.count <= maxNameBytes else { return nameTooLong }
                at = nul + 1
            } else {
                guard let nul = terminator(bytes, p, end: end, max: maxNameBytes) else {
                    return nameFault(bytes, p, end: end)
                }
                name = Array(bytes[p..<nul])
                // Entries are padded with 1 to 8 zero bytes to a multiple of 8.
                let size = (p - at + name.count + 8) & ~7
                guard size <= end - at else { return "\(notListedPrefix) is cut short." }
                guard bytes[nul..<(at + size)].allSatisfy({ $0 == 0 }) else {
                    return "\(damaged): an entry is not padded with zeros."
                }
                at += size
            }
            guard !name.isEmpty else { return "\(damaged): an entry has no path." }
            guard lengthField == 0xFFF ? name.count >= 0xFFF : name.count == lengthField else {
                return "\(damaged): a path length does not match."
            }
            totalNames += name.count
            guard totalNames <= maxTotalNameBytes else {
                return
                    "\(notListedPrefix) holds more than \(maxTotalNameBytes / 1024 / 1024) MiB of paths."
            }
            switch mode & 0o170000 {
            case 0o100000, 0o120000, 0o160000:
                break
            case 0o040000:
                return sparse
            default:
                return "\(damaged): an entry has an unknown mode."
            }
            visit(GitIndexEntry(path: String(decoding: name, as: UTF8.self), mode: mode))
            previous = name
        }
        // Extensions: a 4-byte signature and a 4-byte size, then data that is not read.
        while at < end {
            guard at <= end - 8 else { return "\(damaged): an extension is cut short." }
            let signature = Array(bytes[at..<(at + 4)])
            let size = Int(be32(bytes, at + 4))
            guard size <= end - at - 8 else { return "\(damaged): an extension is cut short." }
            if signature == Array("link".utf8) {
                return "\(notListedPrefix) is a split index (the link extension), which Aviary "
                    + "does not read."
            }
            if signature == Array("sdir".utf8) { return sparse }
            // Git requires a reader to understand an extension whose name does not start with
            // a capital letter.
            guard (0x41...0x5A).contains(signature[0]) else {
                return "\(notListedPrefix) uses an extension Aviary does not know."
            }
            at += 8 + size
        }
        return nil
    }

    private static let sparse =
        "\(notListedPrefix) is a sparse index (folders stand for their files), which Aviary does "
        + "not read."
    private static let nameTooLong =
        "\(notListedPrefix) has a path longer than \(maxNameBytes) bytes."

    /// Why no terminator was found from `start`: the path is too long, or the file ends first.
    private static func nameFault(_ bytes: [UInt8], _ start: Int, end: Int) -> String {
        if start <= end, end - start > maxNameBytes { return nameTooLong }
        return "\(notListedPrefix) is cut short: a path has no terminator."
    }

    /// The index of the first zero byte in `start..<end`, looking at no more than `max + 1`
    /// bytes, or nil.
    private static func terminator(_ bytes: [UInt8], _ start: Int, end: Int, max: Int) -> Int? {
        guard start <= end else { return nil }
        let stop = min(end, start + max + 1)
        var i = start
        while i < stop {
            if bytes[i] == 0 { return i }
            i += 1
        }
        return nil
    }

    /// Git's offset varint (`decode_varint`). Returns the value and the index after it, or
    /// nil when it runs past `end` or exceeds `max`.
    private static func varint(_ bytes: [UInt8], _ start: Int, end: Int, max: Int) -> (Int, Int)? {
        var i = start
        guard i < end else { return nil }
        var c = bytes[i]
        i += 1
        var value = Int(c & 0x7F)
        while c & 0x80 != 0 {
            guard i < end, value < max else { return nil }
            c = bytes[i]
            i += 1
            value = ((value + 1) << 7) + Int(c & 0x7F)
        }
        guard value <= max else { return nil }
        return (value, i)
    }

    static func be32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16 | UInt32(bytes[at + 2]) << 8
            | UInt32(bytes[at + 3])
    }

    static func be16(_ bytes: [UInt8], _ at: Int) -> UInt16 {
        UInt16(bytes[at]) << 8 | UInt16(bytes[at + 1])
    }
}
