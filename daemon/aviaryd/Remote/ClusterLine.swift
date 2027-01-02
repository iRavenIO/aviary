import AviaryKit
import Foundation
import Synchronization

/// What a run wants a signature for. The helper checked all of it, but for the name of a server while `hostChecked` is not set:
/// that one is the word of the place.
public struct ClusterSignQuestion: Codable, Sendable, Equatable {
    public var question: UInt64
    public var key: String
    public var git: Bool
    public var user: String?
    public var host: String?
    public var hostKey: String?
    public var hostChecked: Bool
    public var hostElsewhere: Bool
    public var onceOnly: Bool

    enum CodingKeys: String, CodingKey {
        case question, key, git, user, host
        case hostKey = "host_key"
        case hostChecked = "host_checked"
        case hostElsewhere = "host_elsewhere"
        case onceOnly = "once_only"
    }
}

/// The sign-in of this Mac for one call of a run to its model.
public struct ClusterSignIn: Sendable {
    public var token: String
    public var account: String?

    public init(token: String, account: String? = nil) {
        self.token = token
        self.account = account
    }
}

/// What the line of a run needs of this Mac. Each answer that is nil is no answer, and nothing is done.
public protocol ClusterLineParts: Sendable {
    /// What the person's own list of servers says: `same`, `other`, `elsewhere` or `unknown`.
    func known(host: String, key: Data) async -> String?
    /// Shows the question. A task that is cancelled takes the dialog away.
    func ask(run: ClusterRun, _ question: ClusterSignQuestion) async -> AccessAnswer?
    /// One message for the SSH agent of the person. `key` is the only key that may sign.
    func agent(_ message: Data, key: Data) async -> Data?
    /// The sign-in with this agent, slot and choice, read anew. Nil when it ran out.
    func signIn(agent: String, slot: String, choice: String) async -> ClusterSignIn?
}

/// What a line is taken up with. `resources` is the folder of the app with the definitions of the agents.
public struct ClusterLineHold: Sendable {
    var kept: Data
    var run: ClusterRun
    var resources: String
}

/// The line of one run, held until its task is cancelled or the line is over for good.
struct ClusterLine: Sendable {
    /// The members of what is kept that this side reads. The helper made them.
    private struct Kept: Decodable {
        struct Model: Decodable { var agent, slot, choice: String }
        var signWith: Data?
        var model: Model?

        enum CodingKeys: String, CodingKey {
            case model
            case signWith = "sign_with"
        }
    }
    private struct Hold: Encodable, Sendable {
        var kept: RawJSON
        var run, requestDigest: String
        var resources: String?

        enum CodingKeys: String, CodingKey {
            case kept, run, resources
            case requestDigest = "request_digest"
        }
    }
    private struct Up: Decodable { var up: Bool }
    private struct Host: Decodable {
        var question: UInt64
        var host: String
        var key: Data
    }
    private struct Agent: Decodable {
        var question: UInt64
        var message: Data
    }
    private struct Number: Decodable { var question: UInt64 }
    private struct Reply: Encodable, Sendable {
        var question: UInt64
        var known, answer, token, account: String?
        var data: Data?
        var over, failed: Bool?
    }

    /// The questions of this line that have no answer yet.
    private final class Open: Sendable {
        let tasks = Mutex<[UInt64: Task<Void, Never>]>([:])
        /// The signatures that the person allowed and that are not made yet. The agent is asked for no other.
        let allowed = Mutex(0)
    }

    let hold: ClusterLineHold
    let parts: any ClusterLineParts
    let stands: @Sendable (Bool) -> Void
    let folder: @Sendable (LiveFolderStatus) -> Void

    /// Ends with the error that ended the line.
    func serve(_ connection: RemoteConnection) async throws {
        let kept = try JSONDecoder().decode(Kept.self, from: hold.kept)
        let events = AsyncStream<RemoteMessage>.makeStream()
        let request = Mutex<UInt64>(0)
        let body = Hold(
            kept: RawJSON(hold.kept), run: hold.run.id, requestDigest: hold.run.requestDigest,
            resources: kept.model == nil ? nil : hold.resources)
        defer { stands(false) }
        async let answer = connection.request(
            "line", body, events: events.continuation, timeout: nil,
            started: { id in request.withLock { $0 = id } })
        await withTaskGroup(of: Void.self) { group in
            let open = Open()
            for await message in events.stream {
                let id = request.withLock { $0 }
                let decoder = JSONDecoder()
                switch message.type {
                case "line":
                    if let up = try? decoder.decode(Up.self, from: message.body) { stands(up.up) }
                case "folder":
                    if let status = try? decoder.decode(LiveFolderStatus.self, from: message.body) {
                        folder(status)
                    }
                case "question-over":
                    if let over = try? decoder.decode(Number.self, from: message.body) {
                        open.tasks.withLock { $0.removeValue(forKey: over.question) }?.cancel()
                    }
                case "ask-host", "ask-sign", "ask-agent", "ask-sign-in":
                    guard
                        let number = try? decoder.decode(Number.self, from: message.body).question,
                        open.tasks.withLock({ $0[number] == nil && $0.count < 64 })
                    else { break }
                    let task = Task {
                        var reply = Reply(question: number)
                        await self.answer(message, kept, open, &reply)
                        if !Task.isCancelled { try? connection.tell("reply", id: id, reply) }
                    }
                    open.tasks.withLock { $0[number] = task }
                    group.addTask {
                        await task.value
                        open.tasks.withLock { $0[number] = nil }
                    }
                default: break
                }
                connection.took(message, id: id)
            }
            for task in open.tasks.withLock({ Array($0.values) }) { task.cancel() }
        }
        _ = try await answer
    }

    private func answer(
        _ message: RemoteMessage, _ kept: Kept, _ open: Open, _ reply: inout Reply
    ) async {
        let decoder = JSONDecoder()
        reply.failed = true
        switch message.type {
        case "ask-host":
            guard let asked = try? decoder.decode(Host.self, from: message.body),
                let known = await parts.known(host: asked.host, key: asked.key)
            else { return }
            reply.known = known
        case "ask-sign":
            guard let asked = try? decoder.decode(ClusterSignQuestion.self, from: message.body),
                let said = await parts.ask(run: hold.run, asked), !Task.isCancelled,
                said != .project, !(asked.onceOnly && said == .session)
            else { return }
            reply.answer = said.rawValue
            if said == .once { open.allowed.withLock { $0 += 1 } }
            if said == .session { open.allowed.withLock { $0 = .max } }
        case "ask-agent":
            guard let key = kept.signWith,
                let asked = try? decoder.decode(Agent.self, from: message.body),
                open.allowed.withLock({ left in
                    guard left > 0 else { return false }
                    if left != .max { left -= 1 }
                    return true
                }), let data = await parts.agent(asked.message, key: key)
            else { return }
            reply.data = data
        case "ask-sign-in":
            guard let model = kept.model else { return }
            if let signIn = await parts.signIn(
                agent: model.agent, slot: model.slot, choice: model.choice)
            {
                reply.token = signIn.token
                reply.account = signIn.account
            } else {
                reply.over = true
            }
        default: return
        }
        reply.failed = nil
    }
}

/// JSON that is sent as it is.
struct RawJSON: Encodable, Sendable {
    enum Value: Codable {
        case null
        case bool(Bool)
        case int(Int64)
        case double(Double)
        case text(String)
        case list([Value])
        case object([String: Value])

        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            if value.decodeNil() {
                self = .null
            } else if let it = try? value.decode(Bool.self) {
                self = .bool(it)
            } else if let it = try? value.decode(Int64.self) {
                self = .int(it)
            } else if let it = try? value.decode(Double.self) {
                self = .double(it)
            } else if let it = try? value.decode(String.self) {
                self = .text(it)
            } else if let it = try? value.decode([Value].self) {
                self = .list(it)
            } else {
                self = .object(try value.decode([String: Value].self))
            }
        }

        func encode(to encoder: any Encoder) throws {
            var value = encoder.singleValueContainer()
            switch self {
            case .null: try value.encodeNil()
            case .bool(let it): try value.encode(it)
            case .int(let it): try value.encode(it)
            case .double(let it): try value.encode(it)
            case .text(let it): try value.encode(it)
            case .list(let it): try value.encode(it)
            case .object(let it): try value.encode(it)
            }
        }
    }
    private let data: Data
    init(_ data: Data) { self.data = data }
    func encode(to encoder: any Encoder) throws {
        try JSONDecoder().decode(Value.self, from: data).encode(to: encoder)
    }
}
