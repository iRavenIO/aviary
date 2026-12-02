import AviaryKit
import Foundation

/// The type of one side of a change.
public enum DiffEntryType: String, Sendable, Equatable {
    case file, symlink, special
    /// An excluded folder, which the helper lists by name with no type (H12).
    case folder
}

/// One `change` record that passed every check of H7.
public struct DiffChangeRecord: Sendable, Equatable {
    public var kind: ChangeKind
    public var path: DiffPath
    /// The path before a rename.
    public var from: DiffPath?
    public var baseType: DiffEntryType?
    public var headType: DiffEntryType?
    public var baseHash: String?
    public var headHash: String?
    public var baseMode: Int?
    public var headMode: Int?
    public var baseSize: Int64?
    public var headSize: Int64?
    public var flags: Set<ChangeFlag>
    public var reason: String?
    /// True when the record lists an excluded name (H12, AI-12): name only, no hash.
    public var excluded: Bool
}

/// The `summary` record, checked against the records before it.
public struct DiffSummary: Sendable, Equatable {
    public var changes: Int
    public var excluded: Int
    public var ignored: Int
    public var notAppliable: Int
    public var baseEntries: Int
    public var headEntries: Int
}

/// The checked output of one tree run.
public struct DiffTreeOutput: Sendable, Equatable {
    public var changes: [DiffChangeRecord]
    public var summary: DiffSummary
}

/// The reasons av-diff gives for a change it never applies (`internal/tree/tree.go`).
enum HelperReason {
    static let symlink = "a symbolic link is never applied"
    static let special = "a special file is never applied"
    static let typeChanged = "a change of file type is never applied"
    static let badName = "the name is not valid UTF-8"
    static let longName = "a name is longer than 255 bytes"
    /// An `.npmrc`, `.pypirc` or `.yarnrc.yml` that holds a token (H13).
    static let authFile = "holds a registry token or password"
    static let all: Set<String> = [symlink, special, typeChanged, badName, longName]
}

/// Checks the records of a tree run, one line at a time (H7). The daemon trusts nothing from
/// av-diff: the first record that fails a check fails the whole change set.
struct TreeRecordChecker {
    private let start: DiffStart
    private let exclusionReasons: Set<String>
    private let vmLocal: Set<[UInt8]>
    private let aviaryFiles: [[UInt8]]
    private var seen = Set<[UInt8]>()
    private var headFolded = Set<[UInt8]>()
    private(set) var records: [DiffChangeRecord] = []
    private(set) var summary: DiffSummary?
    private(set) var limit: (name: String, max: Int)?
    private var line = 0

    init(start: DiffStart) {
        self.start = start
        exclusionReasons = Set(start.exclude.filter { !$0.keep }.map(\.reason))
            .union([HelperReason.authFile])
        vmLocal = Set(start.vmLocal.map { Array($0.utf8) })
        aviaryFiles = start.aviaryFiles.map { Array($0.utf8) }
    }

    /// Checks one line, without its newline.
    mutating func take(_ bytes: [UInt8]) throws(DiffFailure) {
        line += 1
        if summary != nil || limit != nil {
            throw DiffFailure.bad(line, "it comes after the last record")
        }
        let object = try WireDecode.object(bytes, number: line)
        switch object["type"] as? String {
        case "change":
            let raw = try WireDecode.record(
                WireChange.self, bytes, object: object, keys: WireChange.keys, number: line)
            guard records.count < DiffLimits.maxFiles else {
                throw DiffFailure.bad(line, "there are more changes than the file limit")
            }
            records.append(try check(raw))
        case "summary":
            let raw = try WireDecode.record(
                WireSummary.self, bytes, object: object, keys: WireSummary.keys, number: line)
            summary = try check(raw)
        case "limit":
            let raw = try WireDecode.record(
                WireLimit.self, bytes, object: object, keys: WireLimit.keys, number: line)
            limit = try DiffLimitCheck.check(raw, line: line, seconds: start.seconds)
        default:
            throw DiffFailure.bad(line, "its type is unknown")
        }
    }

    // MARK: change

    private func fail(_ why: String) -> DiffFailure { DiffFailure.bad(line, why) }

    private mutating func check(_ raw: WireChange) throws(DiffFailure) -> DiffChangeRecord {
        let kind: ChangeKind
        switch raw.kind {
        case "added": kind = .added
        case "modified": kind = .modified
        case "modeChanged": kind = .modeChanged
        case "deleted": kind = .deleted
        case "renamed": kind = .renamed
        case "typeChanged": kind = .typeChanged
        default: throw fail("its kind is unknown")
        }
        guard let path = try decodePath(raw.path, raw.pathBase64) else {
            throw fail("it has no path")
        }
        let from = try decodePath(raw.from, raw.fromBase64)
        if (kind == .renamed) != (from != nil) {
            throw fail("only a rename has a former path, and a rename needs one")
        }
        var flags = Set<ChangeFlag>()
        for name in raw.flags ?? [] {
            guard let flag = ChangeFlag(rawValue: name), flag != .protected,
                !flags.contains(flag)
            else { throw fail("it has an unknown or repeated flag") }
            flags.insert(flag)
        }
        let notAppliable = flags.contains(.notAppliable)
        if notAppliable != (raw.reason != nil) {
            throw fail("a reason belongs to a change that is not appliable, and only to one")
        }
        if let reason = raw.reason,
            !HelperReason.all.contains(reason) && !exclusionReasons.contains(reason)
        {
            throw fail("its reason is not one the helper gives")
        }
        let excluded = raw.reason.map(exclusionReasons.contains) ?? false
        let baseType = try entryType(raw.baseType, excluded: false)
        let headType = try entryType(raw.headType, excluded: excluded)
        try checkSides(raw, kind: kind, baseType: baseType, headType: headType, excluded: excluded)
        var record = DiffChangeRecord(
            kind: kind, path: path, from: from, baseType: baseType, headType: headType,
            baseHash: try hash(raw.baseHash), headHash: try hash(raw.headHash),
            baseMode: raw.baseMode, headMode: raw.headMode,
            baseSize: raw.baseSize, headSize: raw.headSize,
            flags: flags, reason: raw.reason, excluded: excluded)
        try checkHashes(&record)
        try checkTypeFlags(record)
        if path.text == nil || from.map({ $0.text == nil }) == true {
            guard notAppliable, flags.contains(.hiddenChars) else {
                throw fail("a name that is not UTF-8 must be not appliable and flagged")
            }
        }
        try remember(record)
        return record
    }

    /// One of `path` and `pathBase64`, never both (`wire.go`): base64 only for bytes that are
    /// not valid UTF-8. Then the H7 path checks and the start message's skipped paths.
    private func decodePath(_ text: String?, _ base64: String?) throws(DiffFailure) -> DiffPath? {
        let path: DiffPath
        switch (text, base64) {
        case (nil, nil), ("", nil): return nil
        case (let text?, nil):
            path = DiffPath(bytes: Array(text.utf8))
        case (nil, let base64?), ("", let base64?):
            guard base64.utf8.count <= DiffLimits.maxPathBytes * 2,
                let data = Data(base64Encoded: base64)
            else { throw fail("pathBase64 is not base64") }
            path = DiffPath(bytes: Array(data))
            guard path.text == nil else { throw fail("pathBase64 holds a UTF-8 path") }
        default:
            throw fail("it has both path and pathBase64")
        }
        if let why = path.refusal() { throw fail(why) }
        let parts = path.parts
        // Spec is silent: av-diff skips VM-local folders and Aviary's own paths, so a record
        // below one is refused here and fails the whole set.
        for part in parts.dropLast() where vmLocal.contains(Array(part)) {
            throw fail("the path is inside a VM-local folder")
        }
        for own in aviaryFiles
        where path.bytes == own
            || (path.bytes.starts(with: own) && path.bytes[own.count] == UInt8(ascii: "/"))
        {
            throw fail("the path is one of Aviary's own files")
        }
        return path
    }

    private func entryType(_ raw: String?, excluded: Bool) throws(DiffFailure) -> DiffEntryType? {
        guard let raw else { return excluded ? .folder : nil }
        guard let type = DiffEntryType(rawValue: raw), type != .folder else {
            throw fail("an entry type is unknown")
        }
        return type
    }

    /// Which fields each kind has (H11, H12 and `internal/tree/tree.go`).
    private func checkSides(
        _ raw: WireChange, kind: ChangeKind, baseType: DiffEntryType?, headType: DiffEntryType?,
        excluded: Bool
    ) throws(DiffFailure) {
        let hasBase = baseType != nil
        let hasHead = headType != nil
        let baseFields = raw.baseHash != nil || raw.baseMode != nil || raw.baseSize != nil
        let headFields = raw.headHash != nil || raw.headMode != nil || raw.headSize != nil
        if excluded {
            // Name only: no hash, mode or size (AI-12).
            guard kind == .added || kind == .modified, hasHead, !baseFields, !headFields,
                (kind == .modified) == hasBase
            else { throw fail("an excluded name carries more than its name") }
            return
        }
        guard (hasBase || !baseFields) && (hasHead || !headFields) else {
            throw fail("it has fields of a side that does not exist")
        }
        for (type, mode, size) in [
            (baseType, raw.baseMode, raw.baseSize), (headType, raw.headMode, raw.headSize),
        ] where type != nil {
            guard let mode, (0...0o777).contains(mode) else {
                throw fail("a mode is missing or out of range")
            }
            guard let size, size >= 0 else { throw fail("a size is missing or negative") }
        }
        switch kind {
        case .added:
            guard !hasBase, hasHead else { throw fail("an addition has a base or no head") }
        case .deleted:
            guard hasBase, !hasHead else { throw fail("a deletion has a head or no base") }
        case .modified:
            guard hasBase, baseType == headType else { throw fail("a modification changes type") }
        case .modeChanged:
            guard baseType == .file, headType == .file, raw.baseMode != raw.headMode else {
                throw fail("a mode change is not one regular file with two modes")
            }
        case .renamed:
            guard baseType == .file, headType == .file else {
                throw fail("a rename is not between regular files")
            }
        case .typeChanged:
            guard let baseType, let headType, baseType != headType || baseType == .special else {
                throw fail("a change of type keeps its type")
            }
        }
    }

    private func hash(_ raw: String?) throws(DiffFailure) -> String? {
        guard let raw else { return nil }
        guard raw.utf8.count == 64,
            raw.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw fail("a hash is not 64 hex digits") }
        return raw
    }

    /// The SHA-256 of no bytes. The helper does not hash an empty file.
    static let emptyHash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

    private func checkHashes(_ record: inout DiffChangeRecord) throws(DiffFailure) {
        if record.baseType != .file && record.baseHash != nil
            || record.headType != .file && record.headHash != nil
        {
            throw fail("a hash belongs to a side that is not a regular file")
        }
        guard !record.excluded else { return }
        if record.baseType == .file && record.baseHash == nil {
            guard record.baseSize == 0 else { throw fail("a regular file has no hash") }
            record.baseHash = Self.emptyHash
        }
        if record.headType == .file && record.headHash == nil {
            guard record.headSize == 0 else { throw fail("a regular file has no hash") }
            record.headHash = Self.emptyHash
        }
        if record.baseType == .file && record.headType == .file {
            let same = record.baseHash == record.headHash
            switch record.kind {
            case .modified where same: throw fail("a modification keeps its content")
            case .modeChanged where !same, .renamed where !same:
                throw fail("a mode change or rename changes the content")
            default: break
            }
        }
    }

    /// `symlink` and `special` say exactly which sides are such; both, and a type change, are
    /// never applied (H12).
    private func checkTypeFlags(_ record: DiffChangeRecord) throws(DiffFailure) {
        guard !record.excluded else { return }
        let types = [record.baseType, record.headType]
        let symlink = types.contains(.symlink)
        let special = types.contains(.special)
        guard record.flags.contains(.symlink) == symlink,
            record.flags.contains(.special) == special
        else { throw fail("the symlink and special flags do not match the entry types") }
        if symlink || special || record.kind == .typeChanged {
            guard record.flags.contains(.notAppliable) else {
                throw fail("a link, special file or change of type is not marked not appliable")
            }
        }
    }

    /// No path twice, compared as bytes, and no two paths on the checkpoint side that fold to
    /// one name (H7, AI-6). A deletion and an addition may fold together: that is a change of
    /// letter case on a case-insensitive volume.
    private mutating func remember(_ record: DiffChangeRecord) throws(DiffFailure) {
        for path in [record.path, record.from].compactMap({ $0 }) {
            guard seen.insert(path.bytes).inserted else { throw fail("a path comes twice") }
        }
        // Spec is silent: the fold check covers checkpoint-side paths only, so a deletion and
        // an addition that differ in letter case (a case rename) pass.
        if record.kind != .deleted {
            guard headFolded.insert(record.path.foldKey).inserted else {
                throw fail("two paths fold to one name")
            }
        }
    }

    // MARK: summary

    private func check(_ raw: WireSummary) throws(DiffFailure) -> DiffSummary {
        func count(_ kind: ChangeKind) -> Int { records.count(where: { $0.kind == kind }) }
        let all = [
            raw.changes, raw.added, raw.modified, raw.modeChanged, raw.deleted, raw.renamed,
            raw.typeChanged, raw.ignored, raw.excluded, raw.notAppliable, raw.baseEntries,
            raw.headEntries,
        ]
        guard all.allSatisfy({ (0...DiffLimits.maxFiles).contains($0) }) else {
            throw fail("a count of the summary is out of range")
        }
        guard raw.changes == records.count, raw.added == count(.added),
            raw.modified == count(.modified), raw.modeChanged == count(.modeChanged),
            raw.deleted == count(.deleted), raw.renamed == count(.renamed),
            raw.typeChanged == count(.typeChanged),
            raw.ignored == records.count(where: { $0.flags.contains(.ignored) }),
            raw.notAppliable == records.count(where: { $0.flags.contains(.notAppliable) }),
            raw.excluded == records.count(where: \.excluded)
        else { throw fail("the summary does not match the records") }
        return DiffSummary(
            changes: raw.changes, excluded: raw.excluded, ignored: raw.ignored,
            notAppliable: raw.notAppliable, baseEntries: raw.baseEntries,
            headEntries: raw.headEntries)
    }

    /// The output once the stream ended with status `status`.
    func finish(status: Int32) throws(DiffFailure) -> DiffTreeOutput {
        try DiffLimitCheck.finish(limit: limit, status: status, line: line)
        guard let summary, status == 0 else {
            throw DiffFailure(
                .helperFailed, "av-diff ended with status \(status) and no complete output.")
        }
        return DiffTreeOutput(changes: records, summary: summary)
    }
}

/// The `limit` record, shared by both modes.
enum DiffLimitCheck {
    static func check(
        _ raw: WireLimit, line: Int, seconds: Int
    ) throws(DiffFailure) -> (name: String, max: Int) {
        let allowed: [String: Int] = [
            "files": DiffLimits.maxFiles, "pathBytes": DiffLimits.maxPathBytes,
            "recordBytes": DiffLimits.maxRecordBytes, "time": seconds,
        ]
        guard let max = allowed[raw.limit], raw.max == max else {
            throw DiffFailure.bad(line, "the limit record names an unknown limit")
        }
        return (raw.limit, raw.max)
    }

    /// A limit record must be the last record and the status 3 (`main.go`).
    static func finish(
        limit: (name: String, max: Int)?, status: Int32, line: Int
    ) throws(DiffFailure) {
        guard let limit else { return }
        guard status == 3 else {
            throw DiffFailure(
                .helperFailed, "av-diff wrote a limit record and ended with status \(status).")
        }
        throw DiffFailure(
            .limit(name: limit.name, max: limit.max),
            "av-diff stopped at its \(limit.name) limit (\(limit.max)); no change set was made.")
    }
}
