/// The `persist` entries of an agent definition and of `configureRun` (plan rulings T15 and
/// T16). One check serves the definition loader, the wire check and the state store, and it
/// agrees with the guest's `ValidatePersist` in `guest/linux/internal/proto/bulk.go`.
///
/// An entry is `~/` and a clean relative path below the guest home: at most
/// `maxRelativeBytes` bytes after `~/`, no empty, `.` or `..` part, no C0 or C1 control
/// character and no DEL. It may name a file or a folder. No entry is listed twice and no entry
/// lies below another, because that would send its files twice. Entries are compared by their
/// UTF-8 bytes and whole parts, as the guest does.
public enum PersistEntry {
    /// The prefix every entry has.
    public static let prefix = "~/"
    /// The most entries.
    public static let maxEntries = BulkLimits.persistEntries
    /// The most bytes of one entry after `~/`.
    public static let maxRelativeBytes = GuestLimits.relativePathBytes

    /// Why a list of entries was refused.
    public struct Refusal: Error, Sendable, Equatable, CustomStringConvertible {
        /// The entry refused, as written, or nil when the list as a whole is refused.
        public let entry: String?
        /// The reason, a sentence part such as `is listed twice`.
        public let reason: String

        /// For example: the "persist" entry "~/a/b" lies below the entry "~/a".
        public var description: String {
            if let entry {
                return "the \"persist\" entry \(WireJSON.quoted(entry)) \(reason)"
            }
            return "\"persist\" \(reason)"
        }
    }

    /// Checks `entries` as written (`~/...`) and returns each relative to the home as UTF-8
    /// bytes, in order. Throws for the first entry refused, naming it.
    @discardableResult
    public static func check(_ entries: [String]) throws(Refusal) -> [[UInt8]] {
        guard entries.count <= maxEntries else {
            throw Refusal(
                entry: nil,
                reason: "has \(entries.count) entries; at most \(maxEntries) are allowed")
        }
        var out: [[UInt8]] = []
        for entry in entries {
            let bytes = Array(entry.utf8)
            guard bytes.starts(with: Array(prefix.utf8)) else {
                throw Refusal(entry: entry, reason: "does not start with ~/")
            }
            let rest = bytes.count - 2
            guard rest > 0 else {
                throw Refusal(entry: entry, reason: "names no path after ~/")
            }
            guard rest <= maxRelativeBytes else {
                throw Refusal(
                    entry: entry,
                    reason: "is \(rest) bytes after ~/; at most \(maxRelativeBytes) are allowed")
            }
            guard let rel = relative(entry) else {
                throw Refusal(
                    entry: entry,
                    reason: "has an empty, . or .. part or holds a control character")
            }
            for (index, earlier) in out.enumerated() {
                if rel == earlier {
                    throw Refusal(entry: entry, reason: "is listed twice")
                }
                if isAtOrBelow(rel, earlier) || isAtOrBelow(earlier, rel) {
                    let other = String(decoding: Array(prefix.utf8) + out[index], as: UTF8.self)
                    throw Refusal(
                        entry: entry,
                        reason: "and the entry \(WireJSON.quoted(other)) lie one below the other")
                }
            }
            out.append(rel)
        }
        return out
    }

    /// The entry relative to the home as UTF-8 bytes, or nil when it is not `~/` and a clean
    /// relative path. It does not check the length.
    static func relative(_ entry: String) -> [UInt8]? {
        let bytes = Array(entry.utf8)
        guard bytes.count > 2, bytes[0] == 0x7E, bytes[1] == 0x2F else { return nil }
        let rest = String(decoding: bytes[2...], as: UTF8.self)
        guard WireCheck.allowed(rest, .cleanRelativePath) else { return nil }
        return Array(bytes[2...])
    }

    /// True when `path` is `entry` or below it by whole parts, compared by bytes.
    public static func isAtOrBelow(_ path: [UInt8], _ entry: [UInt8]) -> Bool {
        path == entry
            || (path.count > entry.count && path.starts(with: entry)
                && path[entry.count] == 0x2F)
    }
}
