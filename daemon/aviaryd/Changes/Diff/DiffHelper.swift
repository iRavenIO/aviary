import Darwin
import Foundation

/// A text diff of one file, made on request and never stored (H16).
public struct FileDiff: Sendable, Equatable {
    public enum Op: String, Sendable, Equatable {
        case context = " "
        case removed = "-"
        case added = "+"
    }

    public struct Line: Sendable, Equatable {
        public var op: Op
        public var text: String
    }

    public struct Hunk: Sendable, Equatable {
        public var baseStart: Int
        public var baseLines: Int
        public var headStart: Int
        public var headLines: Int
        public var lines: [Line]
    }

    public var hunks: [Hunk]
    /// "binary changed": no text diff, sizes and hashes only.
    public var binary: Bool
    /// The diff passed 2 MiB or a line was cut (H6).
    public var truncated: Bool
    /// Why there is no text diff besides binary content: `symlink`, `special`, `folder` or
    /// `absent`.
    public var reason: String?
    public var baseHash: String?
    public var headHash: String?
    public var baseSize: Int64?
    public var headSize: Int64?
}

/// Starts av-diff under `diff.sb` (H5, H6, H8) and checks everything it writes (H7).
public struct DiffHelper: Sendable {
    public static let sandboxExec = "/usr/bin/sandbox-exec"

    /// Absolute path of the av-diff binary.
    public let executable: String
    /// Absolute path of `diff.sb`. Nil only in tests that run a fake helper.
    let profile: String?
    /// Replaces the daemon's time limit in tests.
    var timeLimitOverride: Duration?
    /// Replaces the bound on all output in tests.
    var maxOutputOverride: Int?

    /// `executable` is the packaged `Helpers/av-diff`, `profile` the packaged
    /// `Resources/sandbox/diff.sb`. Both must be absolute.
    public init(executable: String, profile: String) throws(DiffFailure) {
        guard executable.hasPrefix("/"), profile.hasPrefix("/") else {
            throw DiffFailure(.helperFailed, "av-diff and its profile need absolute paths.")
        }
        self.executable = executable
        self.profile = profile
    }

    /// A helper started without a sandbox. For tests with a fake helper only.
    init(unsandboxed executable: String, timeLimit: Duration? = nil) {
        self.executable = executable
        self.profile = nil
        self.timeLimitOverride = timeLimit
    }

    // MARK: Tree mode

    /// Compares `base` (the baseline) with `head` (the checkpoint) and returns the checked
    /// records. Throws `DiffFailure` for any failure; the caller then stores nothing.
    public func tree(base: String, head: String, start: DiffStart) async throws -> DiffTreeOutput {
        try await Self.offThread { () throws(DiffFailure) in
            try self.treeNow(base: base, head: head, start: start)
        }
    }

    func treeNow(base: String, head: String, start: DiffStart) throws(DiffFailure) -> DiffTreeOutput
    {
        let input: [UInt8]
        do {
            input = Array(try JSONEncoder().encode(start))
        } catch {
            throw DiffFailure(.helperFailed, "The start message for av-diff could not be made.")
        }
        let process = try process(
            mode: "tree", base: base, head: head, input: input,
            maxTotal: DiffLimits.maxTreeOutputBytes, seconds: start.seconds)
        var checker = TreeRecordChecker(start: start)
        let ended = try process.run { (line: inout [UInt8]) throws(DiffFailure) in
            try checker.take(line)
        }
        return try checker.finish(status: ended.status)
    }

    // MARK: File mode

    /// The text diff of `path` between `base` and `head` (H16). Nothing is stored.
    public func file(base: String, head: String, path: String) async throws -> FileDiff {
        try await Self.offThread { () throws(DiffFailure) in
            try self.fileNow(base: base, head: head, path: path)
        }
    }

    func fileNow(base: String, head: String, path: String) throws(DiffFailure) -> FileDiff {
        if let why = DiffPath(bytes: Array(path.utf8)).refusal() {
            throw DiffFailure(.badRecord, "The path was refused: \(why).")
        }
        let input: [UInt8]
        do {
            input = Array(
                try JSONSerialization.data(withJSONObject: ["v": 1, "path": path] as [String: Any]))
        } catch {
            throw DiffFailure(.helperFailed, "The file request for av-diff could not be made.")
        }
        let process = try process(
            mode: "file", base: base, head: head, input: input,
            maxTotal: DiffLimits.maxFileOutputBytes, seconds: DiffLimits.fileSeconds)
        var checker = FileRecordChecker()
        let ended = try process.run { (line: inout [UInt8]) throws(DiffFailure) in
            try checker.take(line)
        }
        return try checker.finish(status: ended.status)
    }

    // MARK: Start

    private func process(
        mode: String, base: String, head: String, input: [UInt8], maxTotal: Int, seconds: Int
    ) throws(DiffFailure) -> DiffProcess {
        let base = try Self.realFolder(base)
        let head = try Self.realFolder(head)
        let helperArgs = [mode, "--base", base, "--head", head]
        let limit = timeLimitOverride ?? .seconds(seconds) + DiffLimits.killGrace
        guard let profile else {
            return DiffProcess(
                path: executable, argv: [executable] + helperArgs, input: input,
                maxLine: DiffLimits.maxRecordBytes, maxTotal: maxOutputOverride ?? maxTotal,
                timeLimit: limit)
        }
        // The profile compares real paths, so every parameter is one (diff.sb header).
        let helper = try Self.realPath(executable)
        let argv =
            [
                Self.sandboxExec, "-D", "BASE_DIR=\(base)", "-D", "HEAD_DIR=\(head)", "-D",
                "HELPER=\(helper)", "-f", profile, helper,
            ] + helperArgs
        return DiffProcess(
            path: Self.sandboxExec, argv: argv, input: input,
            maxLine: DiffLimits.maxRecordBytes, maxTotal: maxTotal, timeLimit: limit)
    }

    static func realPath(_ path: String) throws(DiffFailure) -> String {
        guard path.hasPrefix("/"), let resolved = realpath(path, nil) else {
            throw DiffFailure(.helperFailed, "A path given to av-diff does not exist.")
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func realFolder(_ path: String) throws(DiffFailure) -> String {
        let real = try realPath(path)
        var info = stat()
        guard lstat(real, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw DiffFailure(.helperFailed, "A folder given to av-diff is not a folder.")
        }
        return real
    }

    private static func offThread<T: Sendable>(
        _ body: @escaping @Sendable () throws(DiffFailure) -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                do {
                    continuation.resume(returning: try body())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

/// Checks the records of a file run: `hunk` records, then one `end` (H6, H7).
struct FileRecordChecker {
    private var hunks: [FileDiff.Hunk] = []
    private var end: WireEnd?
    private var limit: (name: String, max: Int)?
    private var textBytes = 0
    private var line = 0

    mutating func take(_ bytes: [UInt8]) throws(DiffFailure) {
        line += 1
        if end != nil || limit != nil {
            throw DiffFailure.bad(line, "it comes after the last record")
        }
        guard line <= DiffLimits.maxFileRecords else {
            throw DiffFailure.bad(line, "there are too many records")
        }
        let object = try WireDecode.object(bytes, number: line)
        switch object["type"] as? String {
        case "hunk":
            let raw = try WireDecode.record(
                WireHunk.self, bytes, object: object, keys: WireHunk.keys, number: line)
            hunks.append(try check(raw))
        case "end":
            let raw = try WireDecode.record(
                WireEnd.self, bytes, object: object, keys: WireEnd.keys, number: line)
            end = try check(raw)
        case "limit":
            let raw = try WireDecode.record(
                WireLimit.self, bytes, object: object, keys: WireLimit.keys, number: line)
            limit = try DiffLimitCheck.check(raw, line: line, seconds: DiffLimits.fileSeconds)
        default:
            throw DiffFailure.bad(line, "its type is unknown")
        }
    }

    private mutating func check(_ raw: WireHunk) throws(DiffFailure) -> FileDiff.Hunk {
        guard !raw.lines.isEmpty, raw.baseStart >= 0, raw.headStart >= 0 else {
            throw DiffFailure.bad(line, "a hunk is empty or starts before the file")
        }
        var lines: [FileDiff.Line] = []
        var base = 0
        var head = 0
        for raw in raw.lines {
            guard let op = FileDiff.Op(rawValue: raw.op) else {
                throw DiffFailure.bad(line, "a line has an unknown operation")
            }
            if op != .added { base += 1 }
            if op != .removed { head += 1 }
            textBytes += raw.text.utf8.count
            lines.append(FileDiff.Line(op: op, text: raw.text))
        }
        guard textBytes <= DiffLimits.maxFileDiffBytes else {
            throw DiffFailure.bad(line, "the diff is over the file diff limit")
        }
        guard base == raw.baseLines, head == raw.headLines else {
            throw DiffFailure.bad(line, "a hunk's line counts do not match its lines")
        }
        return FileDiff.Hunk(
            baseStart: raw.baseStart, baseLines: raw.baseLines, headStart: raw.headStart,
            headLines: raw.headLines, lines: lines)
    }

    private func check(_ raw: WireEnd) throws(DiffFailure) -> WireEnd {
        let reasons: Set<String> = ["symlink", "special", "folder", "absent"]
        if let reason = raw.reason, !reasons.contains(reason) {
            throw DiffFailure.bad(line, "the end record has an unknown reason")
        }
        for hash in [raw.baseHash, raw.headHash].compactMap({ $0 }) {
            guard hash.utf8.count == 64,
                hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { throw DiffFailure.bad(line, "a hash is not 64 hex digits") }
        }
        for size in [raw.baseSize, raw.headSize].compactMap({ $0 }) where size < 0 {
            throw DiffFailure.bad(line, "a size is negative")
        }
        if (raw.binary || raw.reason != nil) && !hunks.isEmpty {
            throw DiffFailure.bad(line, "a binary or non-text answer comes after hunks")
        }
        return raw
    }

    func finish(status: Int32) throws(DiffFailure) -> FileDiff {
        try DiffLimitCheck.finish(limit: limit, status: status, line: line)
        guard let end, status == 0 else {
            throw DiffFailure(
                .helperFailed, "av-diff ended with status \(status) and no complete output.")
        }
        return FileDiff(
            hunks: hunks, binary: end.binary, truncated: end.truncated, reason: end.reason,
            baseHash: end.baseHash, headHash: end.headHash, baseSize: end.baseSize,
            headSize: end.headSize)
    }
}
