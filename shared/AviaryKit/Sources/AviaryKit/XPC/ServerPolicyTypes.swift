import Foundation

// The policy of a server (ADR 0015). The app fetches the document and hands the exact bytes to
// the daemon, which alone judges, keeps and applies it. Protocol 64.

/// The request of `takeServerPolicy`.
public struct TakeServerPolicyRequest: Codable, Sendable, Equatable {
    /// The `https` address of the server.
    public var server: String
    /// The document's exact bytes; nil: the server answered that it holds no policy.
    public var document: Data?
    public var fetchedAt: EpochMicroseconds

    public init(server: String, document: Data?, fetchedAt: EpochMicroseconds) {
        self.server = server
        self.document = document
        self.fetchedAt = fetchedAt
    }
}

/// Why the app could not fetch the server's policy. "The server has none" is not a failure: it
/// is a take without a document.
public enum ServerFetchFailure: String, Codable, Sendable, CaseIterable {
    case notReachable, refusedByServer, serverFault, tooLarge
    /// The server has no documents: it is older than Odin 0.6.0, or it is not Odin.
    case noDocuments

    /// A reason of a newer app counts as a refusal, the strictest one. A report that could not be read
    /// would leave the daemon thinking that nobody is signed in, and runs would start without rules.
    public init(from decoder: any Decoder) throws {
        let word = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: word) ?? .refusedByServer
    }
}

/// The request of `reportFetchFailure`.
public struct ReportFetchFailureRequest: Codable, Sendable, Equatable {
    /// The `https` address of the server.
    public var server: String
    public var reason: ServerFetchFailure
    public var at: EpochMicroseconds

    public init(server: String, reason: ServerFetchFailure, at: EpochMicroseconds) {
        self.server = server
        self.reason = reason
        self.at = at
    }
}

/// The last fetch that failed.
public struct ServerFetchFailureRecord: Codable, Sendable, Equatable {
    public var reason: ServerFetchFailure
    public var at: EpochMicroseconds

    public init(reason: ServerFetchFailure, at: EpochMicroseconds) {
        self.reason = reason
        self.at = at
    }
}

/// A document that takes part in the policy of a new run.
public struct PolicyDocumentEntry: Codable, Sendable, Equatable {
    /// `server`, `system` or `person`.
    public var source: String
    public var id: String
    public var version: Int
    public var sha384: String
    public var fetchedAt: EpochMicroseconds?

    public init(
        source: String, id: String, version: Int, sha384: String,
        fetchedAt: EpochMicroseconds? = nil
    ) {
        self.source = source
        self.id = id
        self.version = version
        self.sha384 = sha384
        self.fetchedAt = fetchedAt
    }
}

/// The reply of `takeServerPolicy`, `reportFetchFailure`, `forgetServerPolicy` and
/// `serverPolicy`.
public struct ServerPolicyReply: Codable, Sendable, Equatable {
    public enum Outcome: String, Codable, Sendable {
        case taken, unchanged, refused, noPolicy
    }

    /// The server in force; nil when nobody is signed in.
    public var server: String?
    /// The document in force.
    public var id: String?
    public var version: Int?
    public var fetchedAt: EpochMicroseconds?
    /// Why the last document was not taken.
    public var lastRefusal: String?
    /// The document in force cannot be read, so no run starts.
    public var unreadable: Bool
    /// What `takeServerPolicy` did with its document.
    public var outcome: Outcome?
    /// The server answered that it holds no policy. With `id`: the last one stays in force.
    public var offersNone: Bool
    /// The documents of the policy of a new run, strongest first.
    public var documents: [PolicyDocumentEntry]
    /// What those documents force, limit and default together, one line for each key.
    public var rules: [String]
    /// False when the daemon could not write down what it was told: the app tells it again.
    public var kept: Bool = true
    /// The last fetch that failed; nil after one that was taken.
    public var lastFailure: ServerFetchFailureRecord?
    /// A `managed.yaml` or `policy.yaml` that is ignored, and why.
    public var notices: [String] = []
    /// Why nothing new can start.
    public var refusal: String?
    /// The server in force; nil when it cannot be told.
    public var address: String?
    /// `managed`, `person` or `default`.
    public var addressSource: String?
    public var clientId: String?
    /// The administrator asks for a sign-in before anything starts.
    public var signInRequired: Bool = false
    /// The server in force changed and the daemon forgot the sign-in: the app signs out.
    public var needsSignOut: Bool = false

    public init(
        server: String? = nil, id: String? = nil, version: Int? = nil,
        fetchedAt: EpochMicroseconds? = nil, lastRefusal: String? = nil, unreadable: Bool = false,
        outcome: Outcome? = nil, offersNone: Bool = false,
        documents: [PolicyDocumentEntry] = [], rules: [String] = [], refusal: String? = nil
    ) {
        self.server = server
        self.id = id
        self.version = version
        self.fetchedAt = fetchedAt
        self.lastRefusal = lastRefusal
        self.unreadable = unreadable
        self.outcome = outcome
        self.offersNone = offersNone
        self.documents = documents
        self.rules = rules
        self.refusal = refusal
    }
}
