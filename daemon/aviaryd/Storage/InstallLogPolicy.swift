import AviaryKit
import Foundation
import GRDB

// The policy in the installation log. One `policy` entry each time
// the policy the daemon reads differs from the last one recorded; the digest decides, so a
// policy that goes away is a change too.

/// The facts of an active policy that the log keeps. The target of `AviaryStorage` does not
/// know the policy types, so the caller passes plain values.
public struct PolicyLogStamp: Sendable, Equatable {
    public let id: String
    public let version: Int
    public let source: String
    public let sha384: String
    /// When the server's document was fetched.
    public let fetchedAt: EpochMicroseconds?
    /// Every document that took part, when more than one did.
    public let layers: [PolicyLogStamp]

    public init(
        id: String, version: Int, source: String, sha384: String,
        fetchedAt: EpochMicroseconds? = nil, layers: [PolicyLogStamp] = []
    ) {
        self.id = id
        self.version = version
        self.source = source
        self.sha384 = sha384
        self.fetchedAt = fetchedAt
        self.layers = layers
    }

    /// What tells one set of documents from another. The time of a fetch is no part of it.
    public var digest: String { ([sha384] + layers.map(\.sha384)).joined(separator: ",") }

    var members: [String: JSONValue] {
        var members: [String: JSONValue] = [
            "id": .string(id), "version": .number(Double(version)), "source": .string(source),
            "sha384": .string(sha384),
        ]
        if let fetchedAt { members["fetchedAt"] = .number(Double(fetchedAt)) }
        if !layers.isEmpty { members["layers"] = .array(layers.map { .object($0.members) }) }
        return members
    }
}

extension InstallLog {
    /// The largest integer a canonical record may hold (ADR 0010): 2^53.
    static let largestSafeInteger = 1 << 53

    /// The digest (`PolicyLogStamp.digest`) of the last `policy` entry, `""` for an entry that says there was none, or
    /// `nil` when the log has no policy entry yet.
    static func lastPolicyDigest(in db: GRDB.Database) throws -> String? {
        guard
            let body = try Data.fetchOne(
                db,
                sql: "SELECT body FROM install_log WHERE kind = 'policy' ORDER BY id DESC LIMIT 1")
        else { return nil }
        let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        guard let first = object?["sha384"] as? String else { return "" }
        let layers = (object?["layers"] as? [[String: Any]]) ?? []
        return ([first] + layers.compactMap { $0["sha384"] as? String }).joined(separator: ",")
    }

    /// Appends a `policy` entry inside the caller's write transaction when `stamp` (or its
    /// absence, `nil`) differs from the last policy entry, and returns it; otherwise writes
    /// nothing and returns nil. A log with no policy entry and no policy writes nothing: a Mac
    /// that never had a policy has nothing to say. The body has no null and no integer beyond
    /// 2^53 (ADR 0010).
    @discardableResult
    public static func appendPolicyIfChanged(
        _ stamp: PolicyLogStamp?, ts: EpochMicroseconds = Date().epochMicroseconds,
        in db: GRDB.Database
    ) throws -> InstallLogEntry? {
        let last = try lastPolicyDigest(in: db)
        if last == nil && stamp == nil { return nil }
        if last == (stamp?.digest ?? "") { return nil }
        guard let stamp else {
            return try append(
                kind: .policy, runId: nil, body: .object(["policy": .string("none")]), ts: ts,
                in: db)
        }
        guard stamp.version >= 0, stamp.version <= largestSafeInteger else {
            throw DatabaseError(message: "the policy version is out of range")
        }
        var body = stamp.members
        body["policy"] = .string("active")
        return try append(kind: .policy, runId: nil, body: .object(body), ts: ts, in: db)
    }
}
