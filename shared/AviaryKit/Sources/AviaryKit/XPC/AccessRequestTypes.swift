import Foundation

// The agent asks, the person answers. These are the types of
// an access request and of the two XPC calls `accessRequests` and `answerAccessRequest`.

/// What an access request asks for.
public enum AccessRequestKind: String, Codable, Sendable, Equatable, CaseIterable {
    case host
    case port
    case folder
    /// Root in the run's VM, for one command. The target is always `rootTarget`; the
    /// reason is the command text. It is about the VM only, so no project answer is offered.
    case root
    /// The Mac's SSH key for one signing. The target is the key's comment (cleaned, at
    /// most `AccessRequest.maxSSHTargetBytes` bytes); the reason is the host the VM is connected
    /// to on port 22. It is about this run only, so no project answer is offered.
    case ssh
    /// A write to a protected path of a Direct mount run.
    /// The target is the path relative to the project root, checked by
    /// `AccessRequest.isValidPathTarget`. A single write cannot be told apart from the next one,
    /// so no `once` answer is offered.
    case path
    /// A stored key of the person for a server. The target is the key's name; the reason is the
    /// host, the method and the path of the request that waits, with a space between them.
    case key

    /// The answers the person may give to a request of this kind, in the order the dialog
    /// shows them. A root or ssh request has no `project` answer; a path
    /// request has no `once` answer.
    public var answers: [AccessAnswer] {
        switch self {
        case .root, .ssh: [.deny, .once, .session]
        case .path: [.deny, .session, .project]
        case .key: [.deny, .session, .once, .project]
        case .host, .port, .folder: [.deny, .once, .session, .project]
        }
    }
}

extension AccessRequestKind {
    /// An answer "once" is for one use, and the next use is a question of its own.
    public var asksForEachUse: Bool { self == .ssh || self == .key }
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
    /// The target of every `root` request.
    public static let rootTarget = "root"
    /// The longest target of an `ssh` request, in bytes of UTF-8.
    public static let maxSSHTargetBytes = 256
    /// The longest name of a stored key.
    public static let maxKeyTargetBytes = 256
    /// The longest target of a `path` request, in bytes of UTF-8.
    public static let maxPathTargetBytes = 1_024

    /// True when `target` is a valid target of a `path` request: a relative path, not empty, at
    /// most `maxPathTargetBytes` bytes of UTF-8, with no leading `/`, no empty, `.` or `..`
    /// component and no C0, C1 or DEL control (U+0000 included). The same rule as the guest's
    /// `cleanRelativePath`.
    public static func isValidPathTarget(_ target: String) -> Bool {
        let length = target.utf8.count
        return length > 0 && length <= maxPathTargetBytes
            && WireCheck.allowed(target, .cleanRelativePath)
    }

    /// True when `target` is a valid folder target of a Desktop run's `path` request: an absolute clean path of at most `maxPathTargetBytes` bytes. Only the daemon
    /// decides whether the run may use it.
    public static func isValidDesktopFolderTarget(_ target: String) -> Bool {
        let length = target.utf8.count
        return length > 1 && length <= maxPathTargetBytes
            && WireCheck.allowed(target, .cleanAbsolutePath)
    }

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
    /// Set only for `root` when the guest found that the command runs a shell or interpreter, or
    /// names a path the agent can change. Nil when not set, so an
    /// older reply decodes. Read it through `givesFullRoot`.
    public var fullRoot: Bool?
    /// The answers a policy's `access.answers` allows, set by the daemon when the
    /// request is raised. Nil when every answer is allowed, so an older reply decodes. `deny`
    /// is always offered whatever this holds.
    public var policyAnswers: [AccessAnswer]?

    public init(
        id: String, runId: String, kind: AccessRequestKind, target: String, port: Int? = nil,
        reason: String? = nil, source: AccessRequestSource, raisedAt: EpochMicroseconds,
        fullRoot: Bool? = nil
    ) {
        self.id = id
        self.runId = runId
        self.kind = kind
        self.target = target
        self.port = port
        self.reason = reason
        self.source = source
        self.raisedAt = raisedAt
        self.fullRoot = fullRoot
    }

    /// True when allowing this `root` request even once gives the agent full root.
    public var givesFullRoot: Bool { kind == .root && fullRoot == true }

    /// The end of a reason that had to be cut. The guest adds the same mark
    /// when it cuts, so a cut command is never shown as if it were whole.
    public static let cutMark = " (cut)"

    /// R-C2: control characters and line breaks become spaces, format characters (bidi
    /// controls, zero-width characters) become a visible escape such as `\u{202E}` so the text
    /// cannot be shown in another order than it was sent, and the text is
    /// trimmed. A text over `maxReasonBytes` bytes is cut without splitting a character or an
    /// escape and ends with `cutMark`. Nil when nothing is left.
    public static func cleanReason(_ text: String?) -> String? {
        guard let text else { return nil }
        var pieces: [String] = []
        var total = 0
        for scalar in text.unicodeScalars {
            let piece: String
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator:
                piece = " "
            case .format:
                piece = "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}"
            default:
                piece = String(scalar)
            }
            pieces.append(piece)
            total += piece.utf8.count
        }
        var cleaned: String
        if total <= maxReasonBytes {
            cleaned = pieces.joined()
        } else {
            var out = ""
            var bytes = 0
            for piece in pieces {
                let width = piece.utf8.count
                if bytes + width > maxReasonBytes - cutMark.utf8.count { break }
                out += piece
                bytes += width
            }
            cleaned = out + cutMark
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// True when the reason was cut (it ends with `cutMark`). For a `root` request the reason is
    /// the command the guest rendered, which never ends with the bare mark, so the command is not
    /// whole and must not be allowed once.
    public var reasonIsCut: Bool { reason?.hasSuffix(Self.cutMark) ?? false }

    /// The answers the dialog offers for this request: the answers of its kind, without `once`
    /// for a root command that was cut, since the person did not see all of it.
    /// A policy's `access.answers` leaves out the answers it does not allow; `deny` always stays.
    public var answers: [AccessAnswer] {
        let offered =
            kind == .root && reasonIsCut ? kind.answers.filter { $0 != .once } : kind.answers
        guard let allowed = policyAnswers else { return offered }
        return offered.filter { $0 == .deny || allowed.contains($0) }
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
