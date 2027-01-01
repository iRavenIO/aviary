import AviaryKit
import Foundation

/// A question of av-injector: may the key of `slot` go into a request to `host`? The request
/// waits. `method` and `path` are those of the first request; the path has no query.
public struct GatewayKeyQuestion: Sendable, Equatable {
    public static let maxPathBytes = 256

    public var ts: Int64 = 0
    public var id: UInt64 = 0
    public var slot = ""
    public var host = ""
    public var method = ""
    public var path = ""

    public init(
        ts: Int64 = 0, id: UInt64 = 0, slot: String = "", host: String = "", method: String = "",
        path: String = ""
    ) {
        self.ts = ts
        self.id = id
        self.slot = slot
        self.host = host
        self.method = method
        self.path = path
    }
}

/// The answer to a key question.
public enum GatewayKeyAnswer: String, Sendable, Equatable {
    /// The requests that wait for this question use the key.
    case once
    /// This run uses the key on this host from now on.
    case run
    /// The key is refused on this host for the rest of the run.
    case refuse
}

/// The key of `slot` went into a request to `host` for the first time in the run.
public struct GatewayKeyUse: Sendable, Equatable {
    public var ts: Int64 = 0
    public var slot = ""
    public var host = ""

    public init(ts: Int64 = 0, slot: String = "", host: String = "") {
        self.ts = ts
        self.slot = slot
        self.host = host
    }
}

extension RecordDecode {
    static func keyUse(_ r: inout StrictJSON) throws(GatewayWireError) -> GatewayKeyUse {
        var use = GatewayKeyUse()
        var seen = Set<String>()
        var first = true
        try r.openObject("$.body")
        while let key = try r.nextKey("$.body", first: &first, seen: &seen) {
            let path = "$.body.\(key)"
            switch key {
            case "ts": use.ts = try r.int(path)
            case "slot": use.slot = try r.string(path)
            case "host": use.host = try r.string(path)
            default: throw GatewayWireError(.schema, "$.body: unknown field")
            }
        }
        for name in ["ts", "slot", "host"] where !seen.contains(name) {
            throw GatewayWireError(.schema, "$.body: missing field \(name)")
        }
        try Check.identifier("slot", use.slot, required: true)
        try Check.host("host", use.host, required: true)
        return use
    }

    static func keyQuestion(
        _ r: inout StrictJSON
    ) throws(GatewayWireError) -> GatewayKeyQuestion {
        var question = GatewayKeyQuestion()
        var seen = Set<String>()
        var first = true
        try r.openObject("$.body")
        while let key = try r.nextKey("$.body", first: &first, seen: &seen) {
            let path = "$.body.\(key)"
            switch key {
            case "ts": question.ts = try r.int(path)
            case "id": question.id = try r.uint(path)
            case "slot": question.slot = try r.string(path)
            case "host": question.host = try r.string(path)
            case "method": question.method = try r.string(path)
            case "path": question.path = try r.string(path)
            default: throw GatewayWireError(.schema, "$.body: unknown field")
            }
        }
        for name in ["ts", "id", "slot", "host", "method", "path"] where !seen.contains(name) {
            throw GatewayWireError(.schema, "$.body: missing field \(name)")
        }
        guard question.id != 0 else { throw Check.invalid("id", "zero") }
        try Check.count("id", question.id)
        try Check.identifier("slot", question.slot, required: true)
        try Check.host("host", question.host, required: true)
        guard visible(question.method, most: 32) else {
            throw Check.invalid("method", "not a method")
        }
        guard visible(question.path, most: GatewayKeyQuestion.maxPathBytes) else {
            throw Check.invalid("path", "not a path")
        }
        return question
    }

    private static func visible(_ text: String, most: Int) -> Bool {
        (1...most).contains(text.utf8.count) && text.utf8.allSatisfy { $0 > 0x20 && $0 < 0x7F }
    }
}
