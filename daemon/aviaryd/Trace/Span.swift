import AviaryKit
import Foundation

/// One attribute of a span.
public struct Attribute: Sendable, Equatable, Encodable {
    public enum Value: Sendable, Equatable {
        case text(String)
        case count(Int64)
    }
    public var key: String
    public var value: Value

    static func text(_ key: String, _ value: String) -> Attribute {
        .init(key: key, value: .text(value))
    }
    static func count(_ key: String, _ value: Int64) -> Attribute {
        .init(key: key, value: .count(value))
    }

    private enum Keys: String, CodingKey { case key, value }
    private enum Kinds: String, CodingKey { case stringValue, intValue }

    public func encode(to encoder: any Encoder) throws {
        var all = encoder.container(keyedBy: Keys.self)
        try all.encode(key, forKey: .key)
        var one = all.nestedContainer(keyedBy: Kinds.self, forKey: .value)
        switch value {
        case .text(let text): try one.encode(text, forKey: .stringValue)
        // The JSON form of OTLP writes a number of 64 bits as text.
        case .count(let count): try one.encode(String(count), forKey: .intValue)
        }
    }
}

/// One span in the JSON form of OTLP.
public struct Span: Sendable, Equatable, Encodable {
    public var traceId: String
    public var spanId: String
    public var parentSpanId: String?
    public var name: String
    public var from: EpochMicroseconds
    public var to: EpochMicroseconds
    public var failed: Bool
    public var attributes: [Attribute]

    private enum Keys: String, CodingKey {
        case traceId, spanId, parentSpanId, name, kind, startTimeUnixNano, endTimeUnixNano,
            attributes, status
    }
    private struct Status: Encodable { var code: Int }

    public func encode(to encoder: any Encoder) throws {
        var all = encoder.container(keyedBy: Keys.self)
        try all.encode(traceId, forKey: .traceId)
        try all.encode(spanId, forKey: .spanId)
        try all.encodeIfPresent(parentSpanId, forKey: .parentSpanId)
        try all.encode(name, forKey: .name)
        try all.encode(1, forKey: .kind)
        // Microseconds with three zeros: no number is made that could be too large.
        try all.encode("\(max(from, 0))000", forKey: .startTimeUnixNano)
        try all.encode("\(max(to, 0))000", forKey: .endTimeUnixNano)
        try all.encode(attributes, forKey: .attributes)
        try all.encode(Status(code: failed ? 2 : 1), forKey: .status)
    }
}

/// The body of one request with spans of one run.
public struct SpanBatch: Encodable, Sendable {
    /// What Saga takes in one request.
    public static let mostSpans = 512

    private struct Resource: Encodable { var attributes: [Attribute] }
    private struct Scope: Encodable { var name = "aviary" }
    private struct ScopeSpans: Encodable {
        var scope = Scope()
        var spans: [Span]
    }
    private struct ResourceSpans: Encodable {
        var resource: Resource
        var scopeSpans: [ScopeSpans]
    }
    private enum Keys: String, CodingKey { case resourceSpans }

    public var run: TraceRun
    public var spans: [Span]

    public init(run: TraceRun, spans: [Span]) {
        self.run = run
        self.spans = spans
    }

    public func encode(to encoder: any Encoder) throws {
        var all = encoder.container(keyedBy: Keys.self)
        try all.encode(
            [
                ResourceSpans(
                    resource: Resource(attributes: [
                        .text("service.name", "aviary"), .text("service.version", run.version),
                    ]), scopeSpans: [ScopeSpans(spans: spans)])
            ], forKey: .resourceSpans)
    }
}
