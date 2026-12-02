import Foundation

/// The records of the apply journal (ruling H21 of `docs/plans/m4-plan.md`).
///
/// The journal is `runs/<id>/applies/<n>/journal.jsonl`: one JSON object per line, keys sorted,
/// every line carrying the version field `v: 1` and a `type`.
public enum JournalFormat {
    /// The only version this code reads and writes.
    public static let version = 1
    /// File name inside the apply folder.
    public static let fileName = "journal.jsonl"
    /// The reader refuses a larger file.
    public static let maxFileBytes = 64 * 1024 * 1024
    /// The reader refuses a longer line; the writer never writes one. A path of 4096 control
    /// bytes encodes to six bytes per byte (`\u00XX`), 24 KiB; the other fields of a `plan`
    /// record take well under 1 KiB. 32 KiB holds both with room to spare (review A-7).
    public static let maxLineBytes = 32 * 1024
    /// Same bound as `av-diff` (ruling H6): 4 KiB per path.
    public static let maxPathBytes = 4096
    /// Same bound as ruling H7: 255 bytes per name.
    public static let maxNameBytes = 255
    /// Bound for the apply id and the change set id.
    public static let maxIdBytes = 256
    /// The temporary name of a `write` is this prefix and 16 lowercase hex digits, as made by
    /// `AtomicWrite` (review A-12).
    public static let tempNamePrefix = ".aviary-tmp-"
    public static let tempNameHexDigits = 16
}

/// The `begin` record: which apply, on which change set and which project root.
public struct JournalBegin: Equatable, Sendable {
    public var applyId: String
    public var changeSetId: String
    /// Device and inode of the project root at apply time (ruling H20).
    public var rootDevice: UInt64
    public var rootInode: UInt64
    /// Number of `plan` records that follow.
    public var count: Int

    public init(
        applyId: String, changeSetId: String, rootDevice: UInt64, rootInode: UInt64, count: Int
    ) {
        self.applyId = applyId
        self.changeSetId = changeSetId
        self.rootDevice = rootDevice
        self.rootInode = rootInode
        self.count = count
    }
}

/// The five operations of ruling H19.
public enum JournalOperationKind: String, Codable, Sendable, CaseIterable {
    case delete
    case rmdir
    case mkdir
    case write
    case chmod
}

/// What a path holds before or after an operation, as the journal records it.
/// An absent path is an absent value (`nil`), never a case here.
public enum JournalPathState: Equatable, Sendable {
    /// A regular file: SHA-256 as 64 lowercase hex digits, and the read, write and execute bits.
    case file(hash: String, mode: UInt16)
    /// A folder. Spec is silent on folder modes in the journal: folders are made with 0755
    /// (ruling H19), so the journal records only that the path is a folder.
    case directory
}

/// One `plan` record.
public struct JournalOperation: Equatable, Sendable {
    /// Position in the plan: the n-th `plan` record has sequence number n, from 0.
    public var seq: Int
    public var op: JournalOperationKind
    /// Path relative to the project root.
    public var path: String
    /// State before the operation, `nil` when the path is absent.
    public var before: JournalPathState?
    /// State after the operation, `nil` when the path is absent.
    public var after: JournalPathState?
    /// For a `write` or a `delete`, optional: the temporary name the engine uses in the folder
    /// of `path` (`.aviary-tmp-` and 16 hex digits). A new file is built under it; a replaced
    /// or deleted file is moved to it before it is unlinked. Recovery decides by content
    /// (reviews A-12 and A2-3): it removes a regular file of this name only when its hash is
    /// the operation's `after`; when its hash is the `before`, the file is the person's own
    /// and is moved back or listed, never removed. Optional, so the format version stays 1.
    public var tempName: String?

    public init(
        seq: Int, op: JournalOperationKind, path: String,
        before: JournalPathState?, after: JournalPathState?, tempName: String? = nil
    ) {
        self.seq = seq
        self.op = op
        self.path = path
        self.before = before
        self.after = after
        self.tempName = tempName
    }
}

/// One line of the journal.
public enum JournalRecord: Equatable, Sendable {
    case begin(JournalBegin)
    case plan(JournalOperation)
    case done(seq: Int)
    case end
    case rollback
}

/// Errors of the journal code. A decode error that is not one of these means the line does
/// not parse.
public enum JournalError: Error, Equatable, Sendable {
    /// A record with a version other than `JournalFormat.version`.
    case unknownVersion(Int)
    /// A record that parses but breaks a rule; the text says which.
    case invalidRecord(String)
    /// An encoded line longer than `JournalFormat.maxLineBytes`.
    case lineTooLong(Int)
    /// A system call failed.
    case io(call: String, errno: Int32)
    /// The journal path is not a regular file.
    case notRegularFile
    /// A sync failed earlier. What reached the disk is unknown, so the writer takes no more
    /// records; recovery reads the file and decides from the state of each path.
    case writerFailed
    /// `finish()` or `rollback()` was already written.
    case writerClosed
}

// MARK: - Coding

/// Any key of a JSON object, to find keys the format does not know.
private struct AnyJournalKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// Throws when the object holds a key outside `allowed` (review A-9).
private func refuseUnknownKeys(_ decoder: any Decoder, allowed: Set<String>) throws {
    let all = try decoder.container(keyedBy: AnyJournalKey.self)
    for key in all.allKeys where !allowed.contains(key.stringValue) {
        throw DecodingError.dataCorruptedError(
            forKey: key, in: all, debugDescription: "unknown key")
    }
}

extension JournalPathState: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, hash, mode
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "file":
            try refuseUnknownKeys(decoder, allowed: ["kind", "hash", "mode"])
            self = .file(
                hash: try c.decode(String.self, forKey: .hash),
                mode: try c.decode(UInt16.self, forKey: .mode))
        case "directory":
            if c.contains(.hash) || c.contains(.mode) {
                throw DecodingError.dataCorruptedError(
                    forKey: .kind, in: c, debugDescription: "directory with hash or mode")
            }
            try refuseUnknownKeys(decoder, allowed: ["kind"])
            self = .directory
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: c, debugDescription: "unknown kind")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .file(let hash, let mode):
            try c.encode("file", forKey: .kind)
            try c.encode(hash, forKey: .hash)
            try c.encode(mode, forKey: .mode)
        case .directory:
            try c.encode("directory", forKey: .kind)
        }
    }
}

extension JournalRecord: Codable {
    private enum CodingKeys: String, CodingKey {
        case v, type
        case applyId, changeSetId, rootDevice, rootInode, count
        case seq, op, path, before, after, tempName
    }

    /// The keys each record type may hold. Checked after the version, so a newer version
    /// with new keys reads as `unknownVersion`.
    private static func allowedKeys(_ type: String) -> Set<String> {
        let common: Set<String> = ["v", "type"]
        switch type {
        case "begin":
            return common.union(["applyId", "changeSetId", "rootDevice", "rootInode", "count"])
        case "plan": return common.union(["seq", "op", "path", "before", "after", "tempName"])
        case "done": return common.union(["seq"])
        default: return common
        }
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .v)
        guard version == JournalFormat.version else {
            throw JournalError.unknownVersion(version)
        }
        let type = try c.decode(String.self, forKey: .type)
        try refuseUnknownKeys(decoder, allowed: Self.allowedKeys(type))
        switch type {
        case "begin":
            self = .begin(
                JournalBegin(
                    applyId: try c.decode(String.self, forKey: .applyId),
                    changeSetId: try c.decode(String.self, forKey: .changeSetId),
                    rootDevice: try c.decode(UInt64.self, forKey: .rootDevice),
                    rootInode: try c.decode(UInt64.self, forKey: .rootInode),
                    count: try c.decode(Int.self, forKey: .count)))
        case "plan":
            self = .plan(
                JournalOperation(
                    seq: try c.decode(Int.self, forKey: .seq),
                    op: try c.decode(JournalOperationKind.self, forKey: .op),
                    path: try c.decode(String.self, forKey: .path),
                    before: try c.decodeIfPresent(JournalPathState.self, forKey: .before),
                    after: try c.decodeIfPresent(JournalPathState.self, forKey: .after),
                    tempName: try c.decodeIfPresent(String.self, forKey: .tempName)))
        case "done":
            self = .done(seq: try c.decode(Int.self, forKey: .seq))
        case "end":
            self = .end
        case "rollback":
            self = .rollback
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: c, debugDescription: "unknown record type")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(JournalFormat.version, forKey: .v)
        switch self {
        case .begin(let b):
            try c.encode("begin", forKey: .type)
            try c.encode(b.applyId, forKey: .applyId)
            try c.encode(b.changeSetId, forKey: .changeSetId)
            try c.encode(b.rootDevice, forKey: .rootDevice)
            try c.encode(b.rootInode, forKey: .rootInode)
            try c.encode(b.count, forKey: .count)
        case .plan(let p):
            try c.encode("plan", forKey: .type)
            try c.encode(p.seq, forKey: .seq)
            try c.encode(p.op, forKey: .op)
            try c.encode(p.path, forKey: .path)
            try c.encodeIfPresent(p.before, forKey: .before)
            try c.encodeIfPresent(p.after, forKey: .after)
            try c.encodeIfPresent(p.tempName, forKey: .tempName)
        case .done(let seq):
            try c.encode("done", forKey: .type)
            try c.encode(seq, forKey: .seq)
        case .end:
            try c.encode("end", forKey: .type)
        case .rollback:
            try c.encode("rollback", forKey: .type)
        }
    }
}

extension JournalRecord {
    /// The record as one line: JSON with sorted keys, then a newline. Throws when the line
    /// would be longer than `JournalFormat.maxLineBytes`.
    public func encodedLine() throws -> Data {
        var data = try JournalCoding.encoder.encode(self)
        data.append(0x0A)
        guard data.count <= JournalFormat.maxLineBytes else {
            throw JournalError.lineTooLong(data.count)
        }
        return data
    }

    /// Checks the rules a parsed record must meet on its own. Rules between records are the
    /// reader's.
    public func validate() throws {
        switch self {
        case .begin(let b):
            try JournalValidation.checkId(b.applyId, name: "applyId")
            try JournalValidation.checkId(b.changeSetId, name: "changeSetId")
            guard b.count >= 0 else { throw JournalError.invalidRecord("negative count") }
        case .plan(let p):
            try JournalValidation.checkOperation(p)
        case .done(let seq):
            guard seq >= 0 else { throw JournalError.invalidRecord("negative sequence number") }
        case .end, .rollback:
            break
        }
    }
}

enum JournalCoding {
    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()
    static var decoder: JSONDecoder { JSONDecoder() }
}

enum JournalValidation {
    static func checkId(_ id: String, name: String) throws {
        let bytes = id.utf8.count
        guard bytes > 0, bytes <= JournalFormat.maxIdBytes else {
            throw JournalError.invalidRecord("\(name) empty or too long")
        }
        guard !id.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw JournalError.invalidRecord("\(name) holds a control character")
        }
    }

    /// A path relative to the project root, checked on its bytes by `RelativePath`, the same
    /// check SafeFS makes before it touches the path (review A-6): no leading slash, no NUL, no
    /// empty part, no `.` or `..` part, at most 4 KiB, at most 255 bytes per name.
    static func checkPath(_ path: String) throws {
        do {
            _ = try RelativePath(path)
        } catch SafeFSError.invalidPath(let reason) {
            throw JournalError.invalidRecord("path: \(reason)")
        } catch {
            throw JournalError.invalidRecord("path: \(error)")
        }
    }

    /// One path part of the form `.aviary-tmp-` and 16 lowercase hex digits (review A-12).
    static func checkTempName(_ name: String) throws {
        do {
            guard try RelativePath(name).parts.count == 1 else {
                throw JournalError.invalidRecord("tempName is not one path part")
            }
        } catch let error as JournalError {
            throw error
        } catch {
            throw JournalError.invalidRecord("tempName is not one path part")
        }
        let bytes = Array(name.utf8)
        let prefix = Array(JournalFormat.tempNamePrefix.utf8)
        guard bytes.count == prefix.count + JournalFormat.tempNameHexDigits,
            bytes.starts(with: prefix),
            bytes.dropFirst(prefix.count).allSatisfy({
                ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66)
            })
        else {
            throw JournalError.invalidRecord("tempName is not .aviary-tmp- and 16 hex digits")
        }
    }

    static func checkState(_ state: JournalPathState) throws {
        guard case .file(let hash, let mode) = state else { return }
        guard hash.utf8.count == 64,
            hash.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) })
        else {
            throw JournalError.invalidRecord("hash is not 64 lowercase hex digits")
        }
        // Ruling H19: read, write and execute bits only.
        guard mode & ~0o777 == 0 else {
            throw JournalError.invalidRecord("mode outside the permission bits")
        }
    }

    /// The shape each operation must have, so recovery can judge it from before and after.
    static func checkOperation(_ p: JournalOperation) throws {
        guard p.seq >= 0 else { throw JournalError.invalidRecord("negative sequence number") }
        try checkPath(p.path)
        if let tempName = p.tempName {
            guard p.op == .write || p.op == .delete else {
                throw JournalError.invalidRecord("tempName on \(p.op.rawValue)")
            }
            try checkTempName(tempName)
        }
        if let before = p.before { try checkState(before) }
        if let after = p.after { try checkState(after) }
        let ok: Bool
        switch (p.op, p.before, p.after) {
        case (.delete, .file?, nil):
            ok = true
        case (.rmdir, .directory?, nil):
            ok = true
        case (.mkdir, nil, .directory?):
            ok = true
        case (.write, nil, .file?):
            ok = true
        case (.write, .file?, .file?):
            // Equal states would make done and not done the same; recovery could not tell.
            ok = p.before != p.after
        case (.chmod, .file(let h1, let m1)?, .file(let h2, let m2)?):
            // A mode change alone (ruling H19): same content, other bits.
            ok = h1 == h2 && m1 != m2
        default:
            ok = false
        }
        guard ok else {
            throw JournalError.invalidRecord("before and after do not fit \(p.op.rawValue)")
        }
    }
}
