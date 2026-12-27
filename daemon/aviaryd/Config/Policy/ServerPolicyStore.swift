import AviaryKit
import Foundation
import Synchronization

/// Where the mark of the server policies is kept: the Keychain in the daemon.
public protocol ServerPolicyMarkStore: Sendable {
    /// Nil when there is none. A store that cannot answer throws, never nil.
    func read() throws -> Data?
    func write(_ data: Data) throws
    /// The name of the item, for the person who has to remove it by hand.
    var service: String { get }
}

/// The server's part of the policy, as a run start meets it.
public enum ServerPolicyLayer: Sendable, Equatable {
    /// Nobody is signed in.
    case none
    case unreadable(path: String, reason: String)
    case active(ActivePolicy, address: String)
}

/// The layer and who is signed in, read in one step.
public struct ServerPolicyRead: Sendable {
    public let layer: ServerPolicyLayer
    /// The address signed in to, or nil when nobody is or it cannot be told.
    public let signedIn: String?
}

public protocol ServerPolicyReading: Sendable {
    /// The layer for the server in force at `address`. A sign-in to another one is forgotten
    /// first; nil, when the server cannot be told, forgets nothing.
    func read(following address: String?) -> ServerPolicyRead
}

/// What the store knows, for the app.
public struct ServerPolicyStatus: Sendable, Equatable {
    public var address: String?
    public var id: String?
    public var version: Int?
    public var fetchedAt: EpochMicroseconds?
    public var lastRefusal: String?
    /// The document in force cannot be read, so no run starts.
    public var unreadable: Bool
    /// The server answered that it holds no policy. Without `id`: none ever was taken from it.
    public var offersNone: Bool = false
    /// The server in force changed, so the daemon forgot the sign-in: the app has to sign out.
    public var needsSignOut: Bool = false
    public var lastFailure: ServerFetchFailureRecord?
}

/// The server's document in the daemon's own state folder (ADR 0015): `<sha384>.yaml` holds the
/// exact bytes, `state.json` the address, the time of the fetch and the last refusal. The mark in
/// the Keychain says which bytes count; the files alone decide nothing.
///
/// Order of the writes: the bytes, then the mark, then the state. A crash before the mark leaves
/// the old state. A crash after it leaves the new document with the old time of the fetch, which
/// the next fetch repairs.
public final class ServerPolicyStore: ServerPolicyReading {
    struct State: Codable, Sendable, Equatable {
        var address: String?
        var fetchedAt: EpochMicroseconds?
        var lastRefusal: String?
        /// The server says it holds no policy, while one taken from it before stays in force.
        var noLongerOffered: Bool?
        /// The address that was forgotten because another server is in force.
        var forgotten: String?
        var failure: ServerFetchFailureRecord?
    }

    public let folder: String
    private let marks: any ServerPolicyMarkStore
    /// The mark once it was read. Only this store writes it.
    private let cache = Mutex<ServerPolicyMark??>(nil)

    public init(folder: String, marks: any ServerPolicyMarkStore) {
        self.folder = folder
        self.marks = marks
    }

    private var statePath: String { folder + "/state.json" }

    func documentPath(_ sha384: String) -> String { "\(folder)/\(sha384).yaml" }

    private func readMark(_ cached: inout ServerPolicyMark??) throws -> ServerPolicyMark? {
        if let cached { return cached }
        let mark = try marks.read().map {
            try JSONDecoder().decode(ServerPolicyMark.self, from: $0)
        }
        cached = .some(mark)
        return mark
    }

    private func readState() -> State {
        guard let data = FileManager.default.contents(atPath: statePath),
            let state = try? JSONDecoder().decode(State.self, from: data)
        else { return State() }
        return state
    }

    // MARK: Reading

    public func layer() -> ServerPolicyLayer {
        cache.withLock { layer(&$0) }
    }

    public func read(following address: String?) -> ServerPolicyRead {
        cache.withLock { cached in
            let layer = follow(address, &cached)
            return ServerPolicyRead(layer: layer, signedIn: (try? readMark(&cached))?.inForce)
        }
    }

    private func follow(
        _ address: String?, _ cached: inout ServerPolicyMark??
    ) -> ServerPolicyLayer {
        if let address, let mark = try? readMark(&cached), let old = mark.inForce,
            old != address
        {
            do {
                var changed = mark
                changed.inForce = nil
                try writeMark(changed, &cached)
                try prepareFolder()
                try write(JSONEncoder().encode(State(forgotten: old)), to: statePath)
            } catch {
                return .unreadable(
                    path: folder,
                    reason: "the server in force changed and \(old) could not be forgotten. "
                        + "Start Aviary again.")
            }
        }
        return layer(&cached)
    }

    public func signedInAddress() -> String? {
        cache.withLock { (try? readMark(&$0))?.inForce }
    }

    private func layer(_ cached: inout ServerPolicyMark??) -> ServerPolicyLayer {
        let mark: ServerPolicyMark?
        do {
            mark = try readMark(&cached)
        } catch {
            // Never "nobody signed in": whether somebody is cannot be told.
            return .unreadable(
                path: folder,
                reason: "its mark in the Keychain cannot be read, so signing in again or out "
                    + "does not help. To remove it by hand: security delete-generic-password "
                    + "-s \(marks.service) -a mark (this forgets which versions were taken).")
        }
        guard let mark, let address = mark.inForce else { return .none }
        guard let taken = mark.servers[address] else {
            if mark.without?.contains(address) == true { return .none }
            if let failure = readState().failure {
                return .unreadable(
                    path: folder,
                    reason: "no policy was fetched from \(address): " + Self.words(failure.reason))
            }
            return .unreadable(path: folder, reason: "no valid document was taken from \(address)")
        }
        let path = documentPath(taken.sha384)
        guard let bytes = FileManager.default.contents(atPath: path) else {
            return .unreadable(path: path, reason: "the kept document is missing")
        }
        guard PolicySource.sha384Hex(bytes) == taken.sha384 else {
            return .unreadable(path: path, reason: "the kept document was changed")
        }
        guard case .active(var active) = PolicySource.parse(bytes, path: path, source: .server)
        else {
            return .unreadable(path: path, reason: "the kept document is not valid")
        }
        let state = readState()
        if state.address == address { active.fetchedAt = state.fetchedAt }
        return .active(active, address: address)
    }

    public func status() -> ServerPolicyStatus {
        cache.withLock { cached in
            let layer = layer(&cached)
            let state = readState()
            var status = ServerPolicyStatus(
                address: (try? readMark(&cached))?.inForce, lastRefusal: state.lastRefusal,
                unreadable: false)
            status.needsSignOut = state.forgotten != nil
            status.lastFailure = state.failure
            if let address = status.address {
                status.offersNone =
                    state.noLongerOffered == true
                    || (try? readMark(&cached))?.without?.contains(address) == true
            }
            switch layer {
            case .none: break
            case .unreadable: status.unreadable = true
            case .active(let active, _):
                status.id = active.document.id
                status.version = active.document.version
                status.fetchedAt = active.fetchedAt
            }
            return status
        }
    }

    // MARK: Changing

    /// Judges `bytes` of the server at `address` and keeps them when they are taken. A take with
    /// nothing in force signs in, also when it is refused: then the last good document of that
    /// server holds, and without one no run starts.
    /// `bytes` nil: the server answered that it holds none. That signs in; what was taken from
    /// it before stays in force, since rules are withdrawn by a higher version with fewer.
    public func take(address text: String, bytes: Data?, fetchedAt: EpochMicroseconds)
        throws(AviaryError) -> ServerPolicyVerdict
    {
        guard let address = ServerPolicyJudge.address(text) else {
            throw AviaryError(
                .configInvalid, message: "The address of a server must be an https address.")
        }
        do {
            return try cache.withLock { cached in
                var mark = try readMark(&cached) ?? ServerPolicyMark()
                var state = readState()
                try prepareFolder()
                let verdict =
                    bytes.map {
                        ServerPolicyJudge.judge(
                            mark: mark, address: address, bytes: $0,
                            file: folder + "/server-policy.yaml")
                    } ?? .noPolicy
                switch verdict {
                case .noPolicy:
                    mark.inForce = address
                    let held = mark.servers[address] != nil
                    if !held { mark.without = (mark.without ?? []).union([address]) }
                    try writeMark(mark, &cached)
                    state = State(
                        address: address,
                        fetchedAt: state.address == address ? state.fetchedAt : nil,
                        noLongerOffered: held)
                case .taken(let taken), .unchanged(let taken):
                    guard let bytes else { break }
                    try write(bytes, to: documentPath(taken.sha384))
                    mark.servers[address] = taken
                    mark.without?.remove(address)
                    mark.inForce = address
                    try writeMark(mark, &cached)
                    state = State(address: address, fetchedAt: fetchedAt, lastRefusal: nil)
                case .refused(let reason, let diagnostics):
                    // A server that sends a document has a policy: without one that was taken,
                    // it no longer counts as a server with none.
                    let none =
                        mark.servers[address] == nil && mark.without?.contains(address) == true
                    if none { mark.without?.remove(address) }
                    if none || mark.inForce == nil {
                        if mark.inForce == nil { state.forgotten = nil }
                        mark.inForce = mark.inForce ?? address
                        try writeMark(mark, &cached)
                    }
                    state.failure = nil
                    let first = diagnostics.first.map {
                        " (\($0.keyPath): \($0.problem), line \($0.line))"
                    }
                    state.lastRefusal = "From \(address): \(reason)\(first ?? "")"
                }
                try write(JSONEncoder().encode(state), to: statePath)
                prune(keeping: mark)
                return verdict
            }
        } catch {
            throw AviaryError(
                .internal, message: "The server's policy could not be kept: \(error)")
        }
    }

    /// The fetch from `address` failed. Somebody is signed in to it: a document taken before
    /// holds, and without one nothing new starts, unless the server said "none" and the failure
    /// says nothing about that.
    public func reportFailure(
        address text: String, reason: ServerFetchFailure, at: EpochMicroseconds
    ) throws(AviaryError) {
        guard let address = ServerPolicyJudge.address(text) else {
            throw AviaryError(
                .configInvalid, message: "The address of a server must be an https address.")
        }
        do {
            try cache.withLock { cached in
                var mark = try readMark(&cached) ?? ServerPolicyMark()
                var state = readState()
                if state.address != address { state = State(address: address) }
                state.forgotten = nil
                state.failure = ServerFetchFailureRecord(reason: reason, at: at)
                try prepareFolder()
                try write(JSONEncoder().encode(state), to: statePath)
                mark.inForce = address
                // These show that the server has a policy, withholds it, or cannot say whether it
                // has one: an earlier "none" no longer counts. No network and a fault of the
                // server say nothing.
                if [.tooLarge, .refusedByServer, .noDocuments].contains(reason) {
                    mark.without?.remove(address)
                }
                try writeMark(mark, &cached)
            }
        } catch {
            throw AviaryError(.internal, message: "The failure could not be kept: \(error)")
        }
    }

    private static func words(_ failure: ServerFetchFailure) -> String {
        switch failure {
        case .notReachable:
            "the server cannot be reached. Check the network, then open Aviary to try again."
        case .refusedByServer:
            "the server refused your account. Ask your administrator."
        case .serverFault:
            "the server answered with a fault. Try again later, or ask your administrator."
        case .tooLarge:
            "the policy is larger than 1 MiB. Ask your administrator to make it smaller."
        case .noDocuments:
            "this server cannot hand out its rules yet. It needs Odin 0.6.0. Sign out to work without "
                + "the account, unless your administrator requires it."
        }
    }

    /// Sign-out. The marks and the documents they name stay.
    public func forget() throws(AviaryError) {
        do {
            try cache.withLock { cached in
                if var mark = try readMark(&cached), mark.inForce != nil {
                    mark.inForce = nil
                    try writeMark(mark, &cached)
                }
                try? FileManager.default.removeItem(atPath: statePath)
            }
        } catch {
            throw AviaryError(
                .internal, message: "The server's policy could not be forgotten: \(error)")
        }
    }

    private func writeMark(_ mark: ServerPolicyMark, _ cached: inout ServerPolicyMark??) throws {
        cached = nil
        try marks.write(JSONEncoder().encode(mark))
        cached = .some(mark)
    }

    private func prepareFolder() throws {
        try FileManager.default.createDirectory(
            atPath: folder, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
    }

    private func write(_ data: Data, to path: String) throws {
        let temporary = path + ".new"
        try? FileManager.default.removeItem(atPath: temporary)
        guard
            FileManager.default.createFile(
                atPath: temporary, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: temporary))
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard rename(temporary, path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    private func prune(keeping mark: ServerPolicyMark) {
        let kept = Set(mark.servers.values.map { $0.sha384 + ".yaml" })
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        for name in names where name.hasSuffix(".yaml") && !kept.contains(name) {
            try? FileManager.default.removeItem(atPath: "\(folder)/\(name)")
        }
    }
}

// MARK: The rules as lines

extension PolicyDocument {
    /// What the policy forces, limits and defaults, one line for each key.
    public var ruleLines: [String] {
        func text(_ node: ConfigNode) -> String {
            if let value = node.bool { return String(value) }
            if let value = node.int { return String(value) }
            if let value = node.double { return String(value) }
            if let value = node.string { return value }
            if let items = node.sequence {
                return "[" + items.map(text).joined(separator: ", ") + "]"
            }
            let members = (node.entries ?? []).map { "\($0.key): \(text($0.value))" }
            return "{" + members.joined(separator: ", ") + "}"
        }
        func leaves(_ node: ConfigNode, _ path: String) -> [(String, String)] {
            guard let entries = node.entries else { return [(path, text(node))] }
            return entries.flatMap {
                leaves($0.value, path.isEmpty ? $0.key : path + "." + $0.key)
            }
        }
        func lines(_ word: String, _ tree: ConfigNode) -> [String] {
            (tree.entries ?? []).isEmpty
                ? [] : leaves(tree, "").map { "\(word) \($0.0): \($0.1)" }
        }
        return lines("force", force) + allow.map { "allow \($0.key): \($0.summary)" }
            + lines("default", defaults)
    }
}

// MARK: The server's policy with the one of this Mac

extension PolicySource {
    /// The policy state of the server's layer and of this Mac's file together (ADR 0014). With
    /// nobody signed in it is the Mac's own state.
    static func combine(server: ServerPolicyLayer, own: PolicyState) -> PolicyState {
        switch server {
        case .none:
            return own
        case .unreadable(let path, let reason):
            return .refused(
                path: path,
                message: "No new run can start: the server's policy cannot be read, " + reason
                    + (reason.hasSuffix(".") ? "" : ". Sign in again, or sign out."),
                notices: own.notices)
        case .active(let active, let address):
            let other: ActivePolicy
            switch own {
            case .none(let notices):
                var alone = ActivePolicy(
                    document: active.document, source: .server, path: active.path,
                    sha384: active.sha384, notices: active.notices + notices)
                alone.fetchedAt = active.fetchedAt
                return .active(alone)
            case .invalid, .refused:
                return own
            case .active(let found):
                other = found
            }
            let serverName = "the server \(address)"
            let ownName = other.source == .system ? "this Mac's system policy" : "your own policy"
            let merged: MergedPolicy
            do throws(PolicyMergeRefusal) {
                merged = try PolicyMerge.merge([
                    PolicyLayer(source: serverName, state: .active(active)),
                    // The person's own file comes in as one the client sent (rule 3): it
                    // never puts the server's document away. The system file may.
                    PolicyLayer(
                        source: ownName, state: .active(other), sent: other.source != .system),
                ])
            } catch {
                return .refused(
                    path: other.path, message: "No new run can start: \(error.message).",
                    notices: own.notices)
            }
            guard let document = merged.document, let first = merged.layers.first else {
                return own
            }
            let primary = first.source == serverName ? active : other
            var result = ActivePolicy(
                document: document, source: primary.source, path: primary.path,
                sha384: primary.sha384,
                notices: active.notices + other.notices
                    + (merged.layers.count > 1 ? merged.warnings : []))
            result.fetchedAt = primary.fetchedAt
            if merged.layers.count > 1 {
                result.documents = merged.layers.map { name in
                    let from = name.source == serverName ? active : other
                    return PolicyPart(
                        source: from.source, id: name.id, version: name.version,
                        sha384: name.sha384, fetchedAt: from.fetchedAt)
                }
            }
            return .active(result)
        }
    }
}
