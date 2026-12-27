import Foundation

/// A JSON value for the columns stored as JSON (attrs, blobs, stats, manifest ...).
public enum RecordJSON: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([RecordJSON])
    case object([String: RecordJSON])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let v = try? c.decode(Bool.self) {
            self = .bool(v)
        } else if let v = try? c.decode(Int64.self) {
            self = .int(v)
        } else if let v = try? c.decode(Double.self) {
            self = .double(v)
        } else if let v = try? c.decode(String.self) {
            self = .string(v)
        } else if let v = try? c.decode([RecordJSON].self) {
            self = .array(v)
        } else {
            self = .object(try c.decode([String: RecordJSON].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
}

///
public enum EventKind: String, Sendable, Codable, CaseIterable {
    case system, user, context, assistant, tool, process, file, net, dns, blocked
    case checkpoint, apply, gap, alert, lifecycle
    /// A step of a suggestion: host only, read with `AdvisorStep(event:)`.
    case advisor
    /// A step of the agent browser: host only, read with `BrowserStep(event:)`.
    case browser
    /// Records that were not stored: host only. The store refuses a
    /// `loss` event whose attributes are not exactly those of `LossEvent`.
    case loss
}

public enum EventSource: String, Sendable, Codable, CaseIterable {
    case hostGateway = "host.gateway"
    case hostShare = "host.share"
    case hostVM = "host.vm"
    case hostMonitor = "host.monitor"
    case guestSensor = "guest.sensor"
    case guestTerminal = "guest.terminal"
    case agentHook = "agent.hook"
    case agentOTel = "agent.otel"
}

/// Who observed a fact. `guestRoot` is deferred in v1 but kept in the model.
public enum Trust: String, Sendable, Codable, CaseIterable {
    case host
    case guest
    case guestRoot = "guest-root"
    case agent
}

public enum EventStatus: String, Sendable, Codable, CaseIterable {
    case ok, error, blocked, running
}

/// One row of the events table (key: runId, id).
public struct Event: Sendable, Equatable, Codable {
    /// A summary is up to 200 characters, counted here as Unicode scalars.
    public static let maxSummaryScalars = 200

    /// Truncates to at most `maxSummaryScalars` Unicode scalars, never more.
    public static func truncatedSummary(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: text.unicodeScalars.prefix(maxSummaryScalars))
        return String(scalars)
    }

    public var runId: RunID
    public var id: Int
    /// Microseconds since the epoch, UTC.
    public var ts: EpochMicroseconds
    public var endTs: EpochMicroseconds?
    public var kind: EventKind
    public var source: EventSource
    public var trust: Trust
    public var parentId: Int?
    public var toolUseId: String?
    /// Up to 200 Unicode scalars (the unit SQLite `length()` counts, so the table CHECK and
    /// Swift agree). Build it with `truncatedSummary(_:)`.
    public var summary: String
    public var status: EventStatus
    public var attrs: RecordJSON?
    public var blobs: RecordJSON?
    public var prevHash: String?
    public var hash: String?
    /// Who caused the event. It has no column: it stands in the record only,
    /// and a row is read with it from there.
    public var actor: EventActor?

    public init(
        runId: RunID, id: Int, ts: EpochMicroseconds, endTs: EpochMicroseconds? = nil,
        kind: EventKind,
        source: EventSource, trust: Trust, parentId: Int? = nil, toolUseId: String? = nil,
        summary: String, status: EventStatus, attrs: RecordJSON? = nil,
        blobs: RecordJSON? = nil, prevHash: String? = nil, hash: String? = nil,
        actor: EventActor? = nil
    ) {
        self.actor = actor
        self.runId = runId
        self.id = id
        self.ts = ts
        self.endTs = endTs
        self.kind = kind
        self.source = source
        self.trust = trust
        self.parentId = parentId
        self.toolUseId = toolUseId
        self.summary = summary
        self.status = status
        self.attrs = attrs
        self.blobs = blobs
        self.prevHash = prevHash
        self.hash = hash
    }
}
