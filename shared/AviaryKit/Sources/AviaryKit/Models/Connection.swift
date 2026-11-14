import Foundation

// Spec is silent: the value list of `protocol` is not given in 13.10, so it stays text.
// Visibility has its four values in 10.5, status its five in 10.10, pidTrust is a `Trust`.

/// Spec 10.10: status (completed, reset, refused, blocked, timed out).
public enum ConnectionStatus: String, Sendable, Codable, CaseIterable {
    case completed, reset, refused, blocked
    // Spec is silent: the raw spelling of "timed out"; the hyphen follows `metadata-only`.
    case timedOut = "timed-out"
}

/// Spec 10.5: how much of a flow was recorded.
public enum Visibility: String, Sendable, Codable, CaseIterable {
    case inspected
    case metadataOnly = "metadata-only"
    case blocked
    case dropped
}

/// Spec 13.10, table `connections` (key: runId, id).
public struct Connection: Sendable, Equatable, Codable {
    public var runId: RunID
    public var id: Int
    public var startTs: EpochMicroseconds
    public var endTs: EpochMicroseconds?
    public var `protocol`: String
    public var visibility: Visibility
    public var name: String?
    public var address: String?
    public var port: Int?
    public var sni: String?
    public var alpn: String?
    public var bytesUp: Int64
    public var bytesDown: Int64
    public var packetsUp: Int64
    public var packetsDown: Int64
    public var status: ConnectionStatus
    public var ruleId: String?
    public var reason: String?
    public var pid: Int?
    /// Trust class of the process attribution (spec 10.10, best effort).
    public var pidTrust: Trust?

    public init(
        runId: RunID, id: Int, startTs: EpochMicroseconds, endTs: EpochMicroseconds? = nil,
        protocol: String,
        visibility: Visibility, name: String? = nil, address: String? = nil, port: Int? = nil,
        sni: String? = nil, alpn: String? = nil, bytesUp: Int64 = 0, bytesDown: Int64 = 0,
        packetsUp: Int64 = 0, packetsDown: Int64 = 0, status: ConnectionStatus,
        ruleId: String? = nil,
        reason: String? = nil, pid: Int? = nil, pidTrust: Trust? = nil
    ) {
        self.runId = runId
        self.id = id
        self.startTs = startTs
        self.endTs = endTs
        self.protocol = `protocol`
        self.visibility = visibility
        self.name = name
        self.address = address
        self.port = port
        self.sni = sni
        self.alpn = alpn
        self.bytesUp = bytesUp
        self.bytesDown = bytesDown
        self.packetsUp = packetsUp
        self.packetsDown = packetsDown
        self.status = status
        self.ruleId = ruleId
        self.reason = reason
        self.pid = pid
        self.pidTrust = pidTrust
    }
}
