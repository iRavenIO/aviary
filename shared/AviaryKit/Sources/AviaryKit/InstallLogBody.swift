import Foundation

/// The body of one entry of the installation log, read under the strict rules (record contract,
/// The daemon and the verifier both read a body through here, so the
/// daemon never seals an entry that a verifier refuses.
public struct InstallLogBody: Sendable {
    public let members: [String: JSONValue]
    public let kind: String
    public let ts: Int64
    public let runId: String?
    /// The hash of the entry before, or nil for the first entry and for the entries of the
    /// preview 0.5.4, whose link is the column alone.
    public let prevHash: String?

    /// Nil for a body that is not one strict JSON object, lacks `kind` or `ts`, or has a member
    /// of a wrong type or a number with a fraction. A body with `schema` or `seq` is refused as
    /// well: it is an event record, which has every other member an entry needs.
    public init?(_ body: Data) {
        guard case .object(let members)? = try? CanonicalJSON.parseStrict(body),
            members["schema"] == nil, members["seq"] == nil,
            case .string(let kind)? = members["kind"],
            let ts = Self.whole(members["ts"])
        else { return nil }
        for name in ["run_id", "prev_hash"] {
            guard let member = members[name] else { continue }
            guard case .string = member else { return nil }
        }
        if kind == "run-head", let count = members["eventCount"], Self.whole(count) == nil {
            return nil
        }
        self.members = members
        self.kind = kind
        self.ts = ts
        self.runId = Self.text(members["run_id"])
        self.prevHash = Self.text(members["prev_hash"])
    }

    /// True when the copies beside the body say the same.
    public func agrees(kind: String, runId: String?, ts: Int64) -> Bool {
        Self.same(self.kind, kind) && Self.same(self.runId, runId) && self.ts == ts
    }

    static func text(_ value: JSONValue?) -> String? {
        if case .string(let text)? = value { return text }
        return nil
    }

    /// A whole number, or nil for another type or a fraction. `3.0` is 3.
    static func whole(_ value: JSONValue?) -> Int64? {
        if case .number(let number)? = value { return Int64(exactly: number) }
        return nil
    }

    /// Equal by their UTF-8 bytes. `==` takes two forms of one letter as equal.
    public static func same(_ one: String?, _ other: String?) -> Bool {
        switch (one, other) {
        case (nil, nil): true
        case (let one?, let other?): one.utf8.elementsEqual(other.utf8)
        default: false
        }
    }
}
