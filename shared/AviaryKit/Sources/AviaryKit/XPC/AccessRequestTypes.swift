import Foundation

// Stage C of the next version plan: the agent asks, the person answers. These are the types of
// an access request and of the two XPC calls `accessRequests` and `answerAccessRequest`.

/// What an access request asks for.
public enum AccessRequestKind: String, Codable, Sendable, Equatable, CaseIterable {
    case host
    case port
    case folder
}

/// Who raised the request: the gateway saw a refused name or request, or the agent asked in words.
public enum AccessRequestSource: String, Codable, Sendable, Equatable, CaseIterable {
    case gateway
    case agent
}

/// The person's answer. `deny` is also what an expired request becomes.
public enum AccessAnswer: String, Codable, Sendable, Equatable, CaseIterable {
    case once
    case session
    case project
    case deny
}

/// One open request of a run (rules R-C1 to R-C7).
public struct AccessRequest: Codable, Sendable, Equatable {
    /// The longest reason, in bytes of UTF-8 (R-C2).
    public static let maxReasonBytes = 500

    /// A UUID string.
    public var id: String
    public var runId: String
    public var kind: AccessRequestKind
    /// For `gateway` the name the gateway saw; for `agent` a name checked like a host rule.
    public var target: String
    public var port: Int?
    /// The agent's text, already cleaned with `cleanReason`.
    public var reason: String?
    public var source: AccessRequestSource
    /// Microseconds since the epoch.
    public var raisedAt: EpochMicroseconds

    public init(
        id: String, runId: String, kind: AccessRequestKind, target: String, port: Int? = nil,
        reason: String? = nil, source: AccessRequestSource, raisedAt: EpochMicroseconds
    ) {
        self.id = id
        self.runId = runId
        self.kind = kind
        self.target = target
        self.port = port
        self.reason = reason
        self.source = source
        self.raisedAt = raisedAt
    }

    /// R-C2: control characters and line breaks become spaces, the text is trimmed and cut to
    /// `maxReasonBytes` bytes without splitting a character. Nil when nothing is left.
    public static func cleanReason(_ text: String?) -> String? {
        guard let text else { return nil }
        var out = String.UnicodeScalarView()
        var bytes = 0
        for scalar in text.unicodeScalars {
            let isControl =
                scalar.properties.generalCategory == .control
                || scalar.properties.generalCategory == .lineSeparator
                || scalar.properties.generalCategory == .paragraphSeparator
            let kept: Unicode.Scalar = isControl ? " " : scalar
            let width = String(kept).utf8.count
            if bytes + width > maxReasonBytes { break }
            out.append(kept)
            bytes += width
        }
        let cleaned = String(out).trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// The same for raw bytes from the guest: invalid UTF-8 becomes U+FFFD before cleaning.
    public static func cleanReason(utf8 bytes: [UInt8]) -> String? {
        cleanReason(String(decoding: bytes, as: UTF8.self))
    }
}

/// `accessRequests(request:reply:)`: the open requests of one run, or of all runs when `runId`
/// is nil. The reply is `[AccessRequest]`.
public struct AccessRequestsRequest: Codable, Sendable, Equatable {
    public var runId: String?

    public init(runId: String? = nil) {
        self.runId = runId
    }
}

/// `answerAccessRequest(request:reply:)`: the run, the request and the answer. The reply is the
/// request that was answered, or nil when it was no longer open.
public struct AnswerAccessRequestRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var id: String
    public var answer: AccessAnswer

    public init(runId: String, id: String, answer: AccessAnswer) {
        self.runId = runId
        self.id = id
        self.answer = answer
    }
}
