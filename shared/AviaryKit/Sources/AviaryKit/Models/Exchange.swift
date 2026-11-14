import Foundation

/// Spec 13.10, table `exchanges` (key: runId, id): one HTTP request and response.
public struct Exchange: Sendable, Equatable, Codable {
    public var runId: RunID
    public var id: Int
    public var connectionId: Int
    public var ts: EpochMicroseconds
    public var method: String
    public var host: String
    public var path: String
    public var status: Int?
    public var bytesUp: Int64
    public var bytesDown: Int64
    public var durationMs: Int?
    public var ruleId: String?
    public var blocked: Bool
    public var reason: String?
    public var requestBlob: String?
    public var responseBlob: String?
    public var timings: RecordJSON?
    public var tls: RecordJSON?

    public init(
        runId: RunID, id: Int, connectionId: Int, ts: EpochMicroseconds, method: String,
        host: String,
        path: String, status: Int? = nil, bytesUp: Int64 = 0, bytesDown: Int64 = 0,
        durationMs: Int? = nil, ruleId: String? = nil, blocked: Bool = false,
        reason: String? = nil, requestBlob: String? = nil, responseBlob: String? = nil,
        timings: RecordJSON? = nil, tls: RecordJSON? = nil
    ) {
        self.runId = runId
        self.id = id
        self.connectionId = connectionId
        self.ts = ts
        self.method = method
        self.host = host
        self.path = path
        self.status = status
        self.bytesUp = bytesUp
        self.bytesDown = bytesDown
        self.durationMs = durationMs
        self.ruleId = ruleId
        self.blocked = blocked
        self.reason = reason
        self.requestBlob = requestBlob
        self.responseBlob = responseBlob
        self.timings = timings
        self.tls = tls
    }
}
