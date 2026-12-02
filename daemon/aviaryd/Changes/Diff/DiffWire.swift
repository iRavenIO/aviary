import AviaryKit
import Foundation

// The messages between aviaryd and av-diff (plan ruling H6). The contract is
// `helpers/av-diff/internal/wire/wire.go`; the names and limits here follow it.

/// The limits of plan ruling H6.
public enum DiffLimits {
    public static let maxFiles = 200_000
    public static let maxPathBytes = 4 * 1024
    public static let maxRecordBytes = 64 * 1024
    public static let maxFileDiffBytes = 2 * 1024 * 1024
    public static let treeSeconds = 120
    public static let fileSeconds = 10
    /// The longest name of one path part (spec 9.14).
    public static let maxNameBytes = 255
    /// Spec is silent: the daemon kills the helper this long after the helper's own time limit,
    /// so the helper's `limit` record can arrive first.
    public static let killGrace: Duration = .seconds(5)
    /// Spec is silent: the most bytes the daemon reads from a tree run. 200,000 records of the
    /// usual size fit many times over; a helper that writes more is killed.
    public static let maxTreeOutputBytes = 256 * 1024 * 1024
    /// Spec is silent: the most bytes read from a file run. The 2 MiB of H6 count line text;
    /// this leaves room for the record framing of many one-line hunks.
    public static let maxFileOutputBytes = 16 * 1024 * 1024
    /// Spec is silent: the most records of a file run.
    public static let maxFileRecords = 200_000
    /// Spec is silent: the most bytes of the helper's standard error that are kept.
    public static let maxStderrBytes = 4 * 1024
}

/// One excluded pattern of the start message (H13). `keep` marks an exception, `filesOnly` a
/// pattern for the last part of a path only.
public struct DiffPattern: Sendable, Equatable, Encodable {
    public var pattern: String
    public var reason: String
    public var keep: Bool
    public var filesOnly: Bool

    public init(pattern: String, reason: String, keep: Bool = false, filesOnly: Bool = false) {
        self.pattern = pattern
        self.reason = reason
        self.keep = keep
        self.filesOnly = filesOnly
    }

    private enum CodingKeys: String, CodingKey { case pattern, reason, keep, filesOnly }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(pattern, forKey: .pattern)
        try c.encode(reason, forKey: .reason)
        if keep { try c.encode(true, forKey: .keep) }
        if filesOnly { try c.encode(true, forKey: .filesOnly) }
    }
}

/// The start message of the tree mode.
public struct DiffStart: Sendable, Equatable, Encodable {
    public var exclude: [DiffPattern]
    /// Folder names that stay in the VM (spec 9.4), skipped at any depth.
    public var vmLocal: [String]
    /// Aviary's own paths, relative to the root, skipped with everything below them.
    public var aviaryFiles: [String]
    /// The time limit of the tree mode in seconds; the H6 value when nil.
    public var treeSeconds: Int?

    public init(
        exclude: [DiffPattern], vmLocal: [String], aviaryFiles: [String], treeSeconds: Int? = nil
    ) {
        self.exclude = exclude
        self.vmLocal = vmLocal
        self.aviaryFiles = aviaryFiles
        self.treeSeconds = treeSeconds
    }

    private enum CodingKeys: String, CodingKey { case v, exclude, vmLocal, aviaryFiles, limits }
    private struct Limits: Encodable { var treeSeconds: Int? }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(1, forKey: .v)
        try c.encode(exclude, forKey: .exclude)
        try c.encode(vmLocal, forKey: .vmLocal)
        try c.encode(aviaryFiles, forKey: .aviaryFiles)
        try c.encode(Limits(treeSeconds: treeSeconds), forKey: .limits)
    }

    /// The time limit in force.
    public var seconds: Int { treeSeconds ?? DiffLimits.treeSeconds }
}

/// Why a run of av-diff gave no result. Nothing is stored when any of these is thrown.
public struct DiffFailure: Error, Sendable, Equatable, CustomStringConvertible {
    public enum Kind: Sendable, Equatable {
        /// The helper stopped at a limit of H6 and said so in a `limit` record.
        case limit(name: String, max: Int)
        /// The daemon's own time limit passed and it killed the helper.
        case timeout
        /// The helper wrote more than the daemon reads.
        case outputTooLarge
        /// A record broke a check of H7.
        case badRecord
        /// The helper could not be started, failed, or ended its output wrongly.
        case helperFailed
    }

    public let kind: Kind
    /// Plain text for the run's change status. Never holds a path from the helper.
    public let message: String

    public init(_ kind: Kind, _ message: String) {
        self.kind = kind
        self.message = message
    }

    public var description: String { message }

    /// The error the API returns.
    public var aviaryError: AviaryError {
        switch kind {
        case .limit, .outputTooLarge: AviaryError(.capacity, message: message)
        case .timeout, .badRecord, .helperFailed: AviaryError(.internal, message: message)
        }
    }

    static func bad(_ line: Int, _ why: String) -> DiffFailure {
        DiffFailure(.badRecord, "av-diff record \(line) was refused: \(why).")
    }
}

// MARK: Records as decoded. Every field is checked by `DiffRecordChecker`.

struct WireChange: Decodable {
    var type: String
    var kind: String
    var path: String?
    var pathBase64: String?
    var from: String?
    var fromBase64: String?
    var baseType: String?
    var headType: String?
    var baseHash: String?
    var headHash: String?
    var baseMode: Int?
    var headMode: Int?
    var baseSize: Int64?
    var headSize: Int64?
    var flags: [String]?
    var reason: String?

    static let keys: Set<String> = [
        "type", "kind", "path", "pathBase64", "from", "fromBase64", "baseType", "headType",
        "baseHash", "headHash", "baseMode", "headMode", "baseSize", "headSize", "flags", "reason",
    ]
}

struct WireSummary: Decodable {
    var type: String
    var changes: Int
    var added: Int
    var modified: Int
    var modeChanged: Int
    var deleted: Int
    var renamed: Int
    var typeChanged: Int
    var ignored: Int
    var excluded: Int
    var notAppliable: Int
    var baseEntries: Int
    var headEntries: Int

    static let keys: Set<String> = [
        "type", "changes", "added", "modified", "modeChanged", "deleted", "renamed",
        "typeChanged", "ignored", "excluded", "notAppliable", "baseEntries", "headEntries",
    ]
}

struct WireLimit: Decodable {
    var type: String
    var limit: String
    var max: Int

    static let keys: Set<String> = ["type", "limit", "max"]
}

struct WireLine: Decodable {
    var op: String
    var text: String

    static let keys: Set<String> = ["op", "text"]
}

struct WireHunk: Decodable {
    var type: String
    var baseStart: Int
    var baseLines: Int
    var headStart: Int
    var headLines: Int
    var lines: [WireLine]

    static let keys: Set<String> = [
        "type", "baseStart", "baseLines", "headStart", "headLines", "lines",
    ]
}

struct WireEnd: Decodable {
    var type: String
    var binary: Bool
    var truncated: Bool
    var reason: String?
    var baseHash: String?
    var headHash: String?
    var baseSize: Int64?
    var headSize: Int64?

    static let keys: Set<String> = [
        "type", "binary", "truncated", "reason", "baseHash", "headHash", "baseSize", "headSize",
    ]
}

/// Decodes one line: a JSON object with only `keys`, then the typed record.
enum WireDecode {
    static func object(_ line: [UInt8], number: Int) throws(DiffFailure) -> [String: Any] {
        let data = Data(line)
        guard let any = try? JSONSerialization.jsonObject(with: data),
            let object = any as? [String: Any]
        else { throw DiffFailure.bad(number, "it is not a JSON object") }
        return object
    }

    static func record<T: Decodable>(
        _ type: T.Type, _ line: [UInt8], object: [String: Any], keys: Set<String>, number: Int
    ) throws(DiffFailure) -> T {
        for key in object.keys where !keys.contains(key) {
            throw DiffFailure.bad(number, "it has an unknown field")
        }
        do {
            return try JSONDecoder().decode(T.self, from: Data(line))
        } catch {
            throw DiffFailure.bad(number, "a field has the wrong type or is missing")
        }
    }
}
