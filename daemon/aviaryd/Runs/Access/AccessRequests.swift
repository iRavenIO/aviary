import AviaryKit
import AviaryTelemetry
import AviaryWorkspace
import Foundation
import Synchronization

/// What the request book needs to know about a run to judge a request. The caller builds it from the run's configuration; the book
/// itself reads neither the network nor the disk.
public struct RunPolicyFacts: Sendable {
    /// The run's network mode. In `blocked` no request is askable.
    public var mode: NetworkMode
    /// True when the deny list, a blocked country or a blocked address of the run already
    /// refuses this host. The port is nil when the request names none.
    public var isDenied: @Sendable (_ host: String, _ port: Int?) -> Bool
    /// True when a host named by the agent passes the check of a host rule of the
    /// configuration. The default is `AccessRequests.isAskableHost`.
    public var isAskableHost: @Sendable (_ host: String) -> Bool
    /// The folders a share must not be, contain or lie in.
    public var forbidden: ForbiddenFolders
    /// The protected paths of a Direct mount run; nil for any other
    /// run, which may not ask for a path.
    public var protectedPaths: [String]?
    /// The roots of the Desktop run; nil for any other run, which may
    /// not ask for an absolute folder.
    public var desktopRoots: [String]?
    /// The kinds the run's policy allows (`access.kinds`); nil allows every kind.
    public var allowedKinds: Set<AccessRequestKind>? = nil
    /// The answers the run's policy allows (`access.answers`); nil allows every answer. `deny`
    /// is always offered.
    public var allowedAnswers: [AccessAnswer]? = nil
    /// The run's policy as a refusal names it, such as "the policy acme (version 3)".
    public var policyLabel: String? = nil
    /// True for a run with nobody there: a request that would wait for the
    /// person is denied at once.
    public var hasNobody = false

    public init(
        mode: NetworkMode, forbidden: ForbiddenFolders, protectedPaths: [String]? = nil,
        desktopRoots: [String]? = nil,
        isDenied: @escaping @Sendable (_ host: String, _ port: Int?) -> Bool,
        isAskableHost: @escaping @Sendable (_ host: String) -> Bool = AccessRequests.isAskableHost
    ) {
        self.mode = mode
        self.forbidden = forbidden
        self.protectedPaths = protectedPaths
        self.desktopRoots = desktopRoots
        self.isDenied = isDenied
        self.isAskableHost = isAskableHost
    }
}

/// The open access requests of every run, kept in memory.
///
/// `raise` judges a request; an open request ends by `answer`, by `expire` after
/// `answerLimit`, or by `end` when the run stops. The book writes no event and no log
/// line: each function returns what happened, and the caller turns it into an
/// `AccessRequestEvent`. Requests that end without a caller in the loop, by the book's
/// own expiry timer, are handed to `onExpire`.
public final class AccessRequests: Sendable {
    /// What `raise` did.
    public enum Raised: Sendable, Equatable {
        /// A new open request, to show to the person.
        case open(AccessRequest)
        /// The run already has an open request for this target: this one.
        case already(AccessRequest)
        /// Never askable: answered `deny` at once and never shown.
        case refused(String)
        /// Over a bound: dropped, with one event.
        case dropped
        /// The agent asked for exactly a target the person allowed in the last `allowQuiet`:
        /// the rule is in place, so no dialog is raised again.
        case allowed(String)
        /// A `root` request of a run whose person answered `session` to root before:
        /// allowed at once, with no dialog. The request is the cleaned one, for its event.
        case granted(AccessRequest)
        /// The run has nobody to ask: denied at once, never open and never
        /// shown. The request is the cleaned one, for its two events.
        case nobody(AccessRequest)
    }

    /// An open request ends as `deny` after this time without an answer.
    public static let answerLimit: Duration = .seconds(120)
    /// The limit this book uses: `answerLimit`, or the configured one.
    private let waitLimit: Duration
    /// The most open requests of one run.
    public static let maxOpenPerRun = 20
    /// The most requests one run may raise in `raiseWindow`.
    public static let maxRaisedPerWindow = 30
    /// The window of `maxRaisedPerWindow`, sliding.
    public static let raiseWindow: Duration = .seconds(60)
    /// The answers of the agent's requests kept for a `wait` that comes late, per run.
    static let maxSettledPerRun = 20
    /// The longest request id, in bytes.
    static let maxIdBytes = 128
    /// After an answer added its rule, a refusal of that target is not raised again for this
    /// long: records of connections made before the rule reached the gateway come late.
    public static let allowQuiet: Duration = .seconds(30)
    /// The ended runs the book remembers, so that a raise racing the run's end opens nothing.
    public static let maxEndedRuns = 1_024

    private struct Entry: Sendable {
        var request: AccessRequest
        var openedAt: Duration
        /// The target, without the port for a host or port request.
        var key: String
        /// The person answered; the daemon is adding the rule (`take`, `finish`).
        var deciding = false
    }

    private struct Book {
        var open: [Entry] = []
        var raisedAt: [Duration] = []
        var denied: Set<String> = []
        var settled: [(id: String, answer: AccessAnswer)] = []
        /// The targets whose rule was added in the last `allowQuiet`, by `key` and `exactKey`.
        var allowed: [(key: String, exact: String, at: Duration)] = []
        /// The person answered `session` to a root request: root holds until the run ends.
        var rootGranted = false
    }

    private struct WaiterKey: Hashable {
        var run: String
        var id: String
    }

    private struct State {
        var books: [String: Book] = [:]
        var waiters: [WaiterKey: CheckedContinuation<AccessAnswer, Never>] = [:]
        var sweeping = false
        var sweeper: Task<Void, Never>?
        /// The runs `end` forgot, oldest first, at most `maxEndedRuns`.
        var ended: [String] = []
        var endedSet: Set<String> = []
    }

    private let clock: any TelemetryClock
    private let onExpire: @Sendable ([AccessRequest]) -> Void
    private let state = Mutex(State())

    /// - Parameters:
    ///   - clock: the clock of the expiry and the raise window. A test passes its own.
    ///   - onExpire: called with the requests the book's own timer ended.
    ///   - answerLimit: how long an open request waits for the person; the default is
    ///     `AccessRequests.answerLimit`, and the daemon passes `access.answerTimeoutSeconds`.
    public init(
        clock: any TelemetryClock,
        answerLimit: Duration = AccessRequests.answerLimit,
        onExpire: @escaping @Sendable ([AccessRequest]) -> Void = { _ in }
    ) {
        self.clock = clock
        self.waitLimit = answerLimit
        self.onExpire = onExpire
    }

    deinit {
        state.withLock { $0.sweeper }?.cancel()
    }

    // MARK: Raise

    /// Judges `request` and opens it when it may be asked. The reason is
    /// cleaned and a host is lowercased; the request returned is the one kept.
    public func raise(_ request: AccessRequest, policy: RunPolicyFacts) -> Raised {
        // A signature is asked only by the daemon's relay (`raiseSSH`), never by a
        // guest's frame or the gateway.
        if request.kind == .ssh { return .refused("only the daemon's relay asks for the key") }
        if request.kind == .key { return .refused("only the gateway asks for a stored key") }
        return open(request, keyedBy: nil, policy: policy)
    }

    /// The question of av-injector about a key of the person. The book keys it by the slot and
    /// the host, and no earlier "once" answers it.
    public func raiseKey(
        _ request: AccessRequest, slot: String, host: String, policy: RunPolicyFacts
    ) -> Raised {
        guard request.kind == .key, request.source == .gateway else {
            return .refused("not a request of the gateway")
        }
        return open(request, keyedBy: "key|\(slot)|\(host)", policy: policy)
    }

    /// The question of the daemon's SSH relay. The book keys it by the key's
    /// fingerprint and the host, never by the target, and no earlier answer settles it.
    public func raiseSSH(
        _ request: AccessRequest, fingerprint: String, host: String, policy: RunPolicyFacts
    ) -> Raised {
        guard request.kind == .ssh, request.source == .agent else {
            return .refused("not a request of the SSH relay")
        }
        if policy.mode == .agentMcp { return .refused("the run's network mode is agent-mcp") }
        return open(request, keyedBy: Self.sshKey(fingerprint, host), policy: policy)
    }

    private static func sshKey(_ fingerprint: String, _ host: String) -> String {
        "ssh|\(fingerprint)|\(host)"
    }

    /// True when the person answered `deny` to this key for this host.
    public func isDenied(run: String, fingerprint: String, host: String) -> Bool {
        let key = Self.sshKey(fingerprint, host)
        return state.withLock { $0.books[run]?.denied.contains(key) ?? false }
    }

    /// Takes back the open request `id` of `run` that nobody answered, with no `denied` mark.
    /// Nil when it is not open or the person is answering it.
    public func withdraw(run: String, id: String) -> AccessRequest? {
        state.withLock { state -> AccessRequest? in
            guard var book = state.books[run],
                let index = book.open.firstIndex(where: { $0.request.id == id && !$0.deciding })
            else { return nil }
            let request = book.open.remove(at: index).request
            state.books[run] = book
            return request
        }
    }

    private func open(_ request: AccessRequest, keyedBy sshKey: String?, policy: RunPolicyFacts)
        -> Raised
    {
        var request = request
        if let refusal = Self.policyRefusal(request.kind, policy: policy) {
            return .refused(refusal)
        }
        if let refusal = Self.refusal(&request, policy: policy) { return .refused(refusal) }
        // The request carries the answers the policy allows, so the dialog offers
        // only those and an answer outside them is refused.
        request.policyAnswers = policy.allowedAnswers
        let key = sshKey ?? Self.key(request)
        let exact = Self.exactKey(request)
        let now = clock.now()
        let (raised, startSweeper) = state.withLock { state -> (Raised, Bool) in
            // A raise that read the run as Running before its end opens nothing.
            if state.endedSet.contains(request.runId) {
                return (.refused("the run has ended"), false)
            }
            var book = state.books[request.runId] ?? Book()
            defer { state.books[request.runId] = book }
            if book.denied.contains(key) {
                let why =
                    policy.hasNobody
                    ? "the run has nobody to ask, and this target was denied before"
                    : "the person refused this target earlier in this run"
                return (.refused(why), false)
            }
            if request.kind == .root, book.rootGranted { return (.granted(request), false) }
            book.allowed.removeAll { now - $0.at >= Self.allowQuiet }
            switch request.source {
            case .agent:
                // "allowed just now" never answers for a signature.
                if !request.kind.asksForEachUse, book.allowed.contains(where: { $0.exact == exact })
                {
                    return (.allowed("the person allowed this target just now"), false)
                }
            case .gateway:
                // A name refusal has no port: any rule just added for the host covers it.
                let recent = book.allowed.contains {
                    request.port == nil ? $0.key == key : $0.exact == exact
                }
                if recent { return (.refused("the person allowed this target just now"), false) }
            }
            if let entry = book.open.first(where: { $0.key == key }) {
                return (.already(entry.request), false)
            }
            if book.open.contains(where: { $0.request.id == request.id })
                || book.settled.contains(where: { $0.id == request.id })
            {
                return (.refused("the request id is already in use"), false)
            }
            if book.open.count >= Self.maxOpenPerRun { return (.dropped, false) }
            book.raisedAt.removeAll { now - $0 >= Self.raiseWindow }
            if book.raisedAt.count >= Self.maxRaisedPerWindow { return (.dropped, false) }
            book.raisedAt.append(now)
            // Every kind passes here, just before it would wait. It ends as
            // an expiry does: denied for the run, but a signature may be asked again.
            if policy.hasNobody {
                if request.kind != .ssh { book.denied.insert(key) }
                return (.nobody(request), false)
            }
            book.open.append(Entry(request: request, openedAt: now, key: key))
            let start = !state.sweeping
            state.sweeping = true
            return (.open(request), start)
        }
        if startSweeper { startSweeping() }
        return raised
    }

    /// Why the run's policy denies a request of `kind` at once (`access.kinds`),
    /// or nil when it allows the kind.
    public static func policyRefusal(_ kind: AccessRequestKind, policy: RunPolicyFacts)
        -> String?
    {
        guard let allowed = policy.allowedKinds, !allowed.contains(kind) else { return nil }
        let source = policy.policyLabel ?? "the settings (access.kinds)"
        return "\(source) does not allow \(kind.rawValue) requests"
    }

    /// Why `request` may never be asked, or nil. Cleans the request on the way.
    static func refusal(_ request: inout AccessRequest, policy: RunPolicyFacts) -> String? {
        // R-C3 is about the network and the Mac's folders; root is about the VM only,
        // and a path is about the project's files only.
        if policy.mode == .blocked, request.kind != .root, request.kind != .path {
            return "the run's network mode is blocked"
        }
        guard !request.runId.isEmpty, !request.id.isEmpty,
            request.id.utf8.count <= maxIdBytes,
            !request.id.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F })
        else { return "the request has no valid id" }
        request.reason = AccessRequest.cleanReason(request.reason)
        if let port = request.port, !(1...65_535).contains(port) {
            return "the port is not from 1 to 65535"
        }
        switch request.kind {
        case .host, .port:
            if request.kind == .port, request.port == nil { return "a port request names no port" }
            let host = request.target.lowercased()
            request.target = host
            let wellFormed: Bool
            switch request.source {
            case .gateway:
                // The name the gateway saw. It never holds a pattern.
                wellFormed = AllEventsRequest.isValidHost(host) && !host.contains("*")
            case .agent:
                wellFormed = !host.contains("*") && policy.isAskableHost(host)
            }
            guard wellFormed else { return "the host is not a valid host rule" }
            if isReserved(host) { return "the name \(HostMcpPlanner.loopbackName) is reserved" }
            if policy.isDenied(host, request.port) {
                return "the run's deny list or blocked places refuse this host"
            }
            return nil
        case .folder:
            guard request.source == .agent else { return "only the agent asks for a folder" }
            guard request.port == nil else { return "a folder request names no port" }
            guard let path = normalFolder(request.target) else {
                return "the folder is not a clean absolute path"
            }
            request.target = path
            return folderRefusal(path, forbidden: policy.forbidden)
        case .root:
            // Only the agent asks for root, the target is the fixed word, and the
            // reason is the command, which the person must see to judge it.
            guard request.source == .agent else { return "only the agent asks for root" }
            guard request.port == nil else { return "a root request names no port" }
            guard request.target.lowercased() == AccessRequest.rootTarget else {
                return "the target of a root request is \(AccessRequest.rootTarget)"
            }
            request.target = AccessRequest.rootTarget
            guard request.reason != nil else { return "a root request names no command" }
            return nil
        case .ssh:
            // The relay builds the target and the reason; `raiseSSH` alone gets here.
            guard request.port == nil else { return "an ssh request names no port" }
            guard !request.target.isEmpty,
                request.target.utf8.count <= AccessRequest.maxSSHTargetBytes, request.reason != nil
            else { return "the ssh request is not complete" }
            return nil
        case .key:
            guard request.port == nil, !request.target.isEmpty,
                request.target.utf8.count <= AccessRequest.maxKeyTargetBytes, request.reason != nil
            else { return "the key request is not complete" }
            return nil
        case .path:
            // The Desktop run asks to change files in an absolute folder,
            // and only inside one of its own roots. Any other run, and any folder outside the
            // roots, is refused (the refusal is logged once by the caller).
            if request.target.hasPrefix("/") {
                guard let roots = policy.desktopRoots else {
                    return "an absolute path request is only for the Desktop run"
                }
                guard request.source == .agent else { return "only the agent asks for a path" }
                guard request.port == nil else { return "a path request names no port" }
                guard AccessRequest.isValidDesktopFolderTarget(request.target),
                    AccessRequests.normalFolder(request.target) == request.target
                else {
                    return "the folder is not a clean absolute path"
                }
                guard roots.contains(where: { Self.isInside(request.target, $0) }) else {
                    return "the folder is not inside a folder the Desktop run shares"
                }
                return nil
            }
            // Only the agent of a Direct mount run, only for a path
            // the run protects.
            guard let protected = policy.protectedPaths else {
                return "a path request is only for a Direct mount run"
            }
            guard request.source == .agent else { return "only the agent asks for a path" }
            guard request.port == nil else { return "a path request names no port" }
            guard AccessRequest.isValidPathTarget(request.target) else {
                return "the path is not a clean relative path"
            }
            // The guest sends the entry; a target below an entry stands for the entry too
            // (whole components, never a string prefix), so a stale or other guest still asks
            // about the entry the person sees.
            if !protected.contains(request.target) {
                let parts = request.target.split(separator: "/")
                let entry =
                    protected
                    .filter { e in
                        let ep = e.split(separator: "/")
                        return ep.count < parts.count && Array(parts.prefix(ep.count)) == ep
                    }
                    .max { $0.count < $1.count }
                guard let entry else { return "the path is not one the run protects" }
                request.target = entry
            }
            return nil
        }
    }

    /// The check of a host named by the agent, as a host rule of the configuration: the
    /// schema's `hostPattern` form without a wildcard, not `localhost` or a name below it, and
    /// a last label that a resolver can't read as a number.
    public static func isAskableHost(_ host: String) -> Bool {
        guard !host.hasPrefix("*"), ProjectSettingLimits.isHostPatternForm(host) else {
            return false
        }
        let labels = host.lowercased().split(separator: ".")
        guard let last = labels.last, last != "localhost" else { return false }
        if last.hasPrefix("0x"), last.dropFirst(2).allSatisfy(\.isHexDigit) { return false }
        return !last.allSatisfy(\.isNumber)
    }

    /// True for the Mac's loopback name of the run, a name below it, or either with a final dot.
    static func isReserved(_ host: String) -> Bool {
        var name = host.lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        let reserved = HostMcpPlanner.loopbackName
        return name == reserved || name.hasSuffix("." + reserved)
    }

    /// True when `folder` is `root` or lies below it, by whole components.
    static func isInside(_ folder: String, _ root: String) -> Bool {
        folder == root || folder.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    /// `path` as `/a/b`, or nil when it is not absolute or holds an empty, `.` or `..` part or a
    /// control character.
    static func normalFolder(_ path: String) -> String? {
        guard path.hasPrefix("/"), path.utf8.count <= 4_096,
            !path.unicodeScalars.contains(where: {
                $0.value < 0x20 || $0.value == 0x7F
                    || $0.properties.generalCategory == .format
            })
        else { return nil }
        let parts = path.split(separator: "/")
        if parts.contains(where: { $0 == "." || $0 == ".." }) { return nil }
        return "/" + parts.joined(separator: "/")
    }

    /// Why a folder may never be asked for, by its text: it is, lies in or holds the
    /// configuration folder, the data folder, a system folder or a folder of sign-in data, or
    /// it is or holds the home folder. The share itself checks identities again (`ShareRoot`).
    /// Text is compared without case, as the Mac's disk does, and `/var`, `/etc` and `/tmp`
    /// are read as their `/private` places.
    static func folderRefusal(_ path: String, forbidden: ForbiddenFolders) -> String? {
        let target = comparable(path)
        let home = comparable(forbidden.homeFolder)
        if holds(target, home) { return "the folder is or holds the home folder" }
        var others: [(String, String)] = [
            (forbidden.configRoot, "the configuration folder"),
            (forbidden.dataFolder, "the data folder"),
        ]
        others += forbidden.systemFolders.map { ($0, "a system folder") }
        others += VolumeBuilder.credentialFolders.map {
            (forbidden.homeFolder + "/" + $0, "a folder of sign-in data")
        }
        for (folder, name) in others {
            let other = comparable(folder)
            if holds(target, other) || holds(other, target) {
                return "the folder is, lies in or holds \(name)"
            }
        }
        return nil
    }

    /// The text is put in canonical composed form first, as the Mac's disk ignores
    /// the difference. Swift's own comparison is canonical already; this keeps the check right
    /// if it ever moves to bytes.
    private static func comparable(_ path: String) -> String {
        var text = (normalFolder(path) ?? path).precomposedStringWithCanonicalMapping.lowercased()
        for alias in ["/var", "/etc", "/tmp"] where text == alias || text.hasPrefix(alias + "/") {
            text = "/private" + text
        }
        return text
    }

    /// True when `outer` is `inner` or one of its ancestors.
    private static func holds(_ outer: String, _ inner: String) -> Bool {
        outer == "/" || outer == inner || inner.hasPrefix(outer + "/")
    }

    /// The target under which a request is remembered: for a host or port request the host alone, so that a denied host is
    /// not asked again with another port or kind, and one host has one open request.
    private static func key(_ request: AccessRequest) -> String {
        switch request.kind {
        case .host, .port: "net|\(request.target)"
        case .folder: "folder|\(request.target)"
        case .root: "root"
        case .ssh: "ssh|\(request.target)"
        case .key: "key|\(request.target)"
        case .path: "path|\(request.target)"
        }
    }

    /// The target as the rule an answer adds: the host and the port, 443 when none was seen.
    private static func exactKey(_ request: AccessRequest) -> String {
        switch request.kind {
        case .host, .port: "net|\(request.target)|\(request.port ?? 443)"
        case .folder: "folder|\(request.target)"
        case .root: "root"
        case .ssh: "ssh|\(request.target)"
        case .key: "key|\(request.target)"
        case .path: "path|\(request.target)"
        }
    }

    // MARK: Read and answer

    /// The open requests of `run` that wait for the person, oldest first.
    public func open(run: String) -> [AccessRequest] {
        state.withLock { $0.books[run]?.open.filter { !$0.deciding }.map(\.request) ?? [] }
    }

    /// True when `end` forgot `run`.
    public func hasEnded(run: String) -> Bool {
        state.withLock { $0.endedSet.contains(run) }
    }

    /// Ends the open request `id` of `run` with `answer`; nil when it is not open. A `deny`
    /// marks the target so that it is not asked again in this run. The same as `take`
    /// and then `finish` with `answer` as the outcome.
    @discardableResult
    public func answer(run: String, id: String, _ answer: AccessAnswer) -> AccessRequest? {
        guard let request = take(run: run, id: id) else { return nil }
        finish(run: run, id: id, answer: answer, outcome: answer)
        return request
    }

    /// Starts the answer of the open request `id` of `run`: it leaves the list the
    /// person sees and can't be answered again, but it still holds its target, so a raise for
    /// it is `already` and a `wait` goes on waiting, until `finish`. Nil when it is not open.
    public func take(run: String, id: String) -> AccessRequest? {
        state.withLock { state -> AccessRequest? in
            guard var book = state.books[run],
                let index = book.open.firstIndex(where: { $0.request.id == id && !$0.deciding })
            else { return nil }
            book.open[index].deciding = true
            state.books[run] = book
            return book.open[index].request
        }
    }

    /// Ends the request `id` of `run` that `take` started. `answer` is the person's; `outcome`
    /// is what a waiter gets: the answer when its rule was added, `deny` when not. Only the
    /// person's `deny` marks the target denied; an added rule quiets the target for
    /// `allowQuiet`.
    public func finish(run: String, id: String, answer: AccessAnswer, outcome: AccessAnswer) {
        let now = clock.now()
        let waiter = state.withLock { state -> CheckedContinuation<AccessAnswer, Never>? in
            guard var book = state.books[run],
                let index = book.open.firstIndex(where: { $0.request.id == id && $0.deciding })
            else { return nil }
            let entry = book.open.remove(at: index)
            if answer == .deny { book.denied.insert(entry.key) }
            if entry.request.kind == .root {
                // `once` is this one command, so it quiets nothing; `session` gives
                // root until the run ends.
                if outcome == .session { book.rootGranted = true }
            } else if outcome != .deny, !entry.request.kind.asksForEachUse {
                book.allowed.removeAll { now - $0.at >= Self.allowQuiet }
                book.allowed.append((entry.key, Self.exactKey(entry.request), now))
            }
            let waiter = Self.settle(entry, outcome, book: &book, state: &state)
            state.books[run] = book
            return waiter
        }
        waiter?.resume(returning: outcome)
    }

    /// Waits for the answer to the agent's request `id` of `run`. It ends with `deny` after
    /// `answerLimit`, when the run ends, when the id is not known, and when the waiting
    /// task is cancelled.
    public func wait(run: String, id: String) async -> AccessAnswer {
        let key = WaiterKey(run: run, id: id)
        return await withTaskCancellationHandler {
            await withCheckedContinuation {
                (continuation: CheckedContinuation<AccessAnswer, Never>) in
                let (now, replaced) = state.withLock {
                    state -> (AccessAnswer?, CheckedContinuation<AccessAnswer, Never>?) in
                    if Task.isCancelled { return (.deny, nil) }
                    guard var book = state.books[run] else { return (.deny, nil) }
                    if let index = book.settled.firstIndex(where: { $0.id == id }) {
                        let answer = book.settled.remove(at: index).answer
                        state.books[run] = book
                        return (answer, nil)
                    }
                    guard book.open.contains(where: { $0.request.id == id }) else {
                        return (.deny, nil)
                    }
                    let old = state.waiters.updateValue(continuation, forKey: key)
                    return (nil, old)
                }
                replaced?.resume(returning: .deny)
                if let now { continuation.resume(returning: now) }
            }
        } onCancel: {
            state.withLock { $0.waiters.removeValue(forKey: key) }?.resume(returning: .deny)
        }
    }

    /// True while a `wait` for `id` of `run` is waiting. For tests.
    func hasWaiter(run: String, id: String) -> Bool {
        state.withLock { $0.waiters[WaiterKey(run: run, id: id)] != nil }
    }

    // MARK: End

    /// Ends every open request that has waited `answerLimit` or longer at `now` as `deny`
    /// and returns them.
    @discardableResult
    public func expire(now: Duration) -> [AccessRequest] {
        let (ended, waiters) = state.withLock {
            state -> ([AccessRequest], [CheckedContinuation<AccessAnswer, Never>]) in
            var ended: [AccessRequest] = []
            var waiters: [CheckedContinuation<AccessAnswer, Never>] = []
            for run in state.books.keys.sorted() {
                guard var book = state.books[run] else { continue }
                // A request the person answered waits for its rule, not for the person.
                let isDue = { (entry: Entry) in
                    !entry.deciding && now - entry.openedAt >= self.waitLimit
                }
                let due = book.open.filter(isDue)
                guard !due.isEmpty else { continue }
                book.open.removeAll(where: isDue)
                for entry in due {
                    // R-C5 ends it as denied; R-C4 then keeps it from being asked again. An
                    // expired signature question may be asked again.
                    if entry.request.kind != .ssh { book.denied.insert(entry.key) }
                    if let waiter = Self.settle(entry, .deny, book: &book, state: &state) {
                        waiters.append(waiter)
                    }
                    ended.append(entry.request)
                }
                state.books[run] = book
            }
            return (ended, waiters)
        }
        for waiter in waiters { waiter.resume(returning: .deny) }
        return ended
    }

    /// Forgets `run` when it stops: its open requests end as `deny` and are returned.
    @discardableResult
    public func end(run: String) -> [AccessRequest] {
        let (ended, waiters) = state.withLock {
            state -> ([AccessRequest], [CheckedContinuation<AccessAnswer, Never>]) in
            let book = state.books.removeValue(forKey: run)
            let keys = state.waiters.keys.filter { $0.run == run }
            let waiters = keys.compactMap { state.waiters.removeValue(forKey: $0) }
            if state.endedSet.insert(run).inserted {
                state.ended.append(run)
                if state.ended.count > Self.maxEndedRuns {
                    state.endedSet.remove(state.ended.removeFirst())
                }
            }
            // A request the person already answered has its event; it is not expired.
            let ended = book?.open.filter { !$0.deciding }.map(\.request) ?? []
            return (ended, waiters)
        }
        for waiter in waiters { waiter.resume(returning: .deny) }
        return ended
    }

    /// Records the end of `entry` with `answer` in `book` and returns its waiter, if any. The
    /// answer of an agent's request with no waiter yet is kept for a `wait` that comes late.
    private static func settle(
        _ entry: Entry, _ answer: AccessAnswer, book: inout Book, state: inout State
    ) -> CheckedContinuation<AccessAnswer, Never>? {
        let key = WaiterKey(run: entry.request.runId, id: entry.request.id)
        if let waiter = state.waiters.removeValue(forKey: key) { return waiter }
        if entry.request.source == .agent {
            book.settled.append((entry.request.id, answer))
            if book.settled.count > maxSettledPerRun { book.settled.removeFirst() }
        }
        return nil
    }

    // MARK: Expiry timer

    /// Runs the timer that expires requests while any is open. Started by `raise`.
    private func startSweeping() {
        let task = Task { [weak self, clock] in
            while true {
                guard let next = self?.nextDeadline() else { return }
                let left = next - clock.now()
                if left > .zero {
                    do { try await clock.sleep(for: left) } catch {
                        self?.state.withLock { $0.sweeping = false }
                        return
                    }
                }
                guard let self else { return }
                let ended = self.expire(now: clock.now())
                if !ended.isEmpty { self.onExpire(ended) }
            }
        }
        state.withLock { $0.sweeper = task }
    }

    /// The time the oldest open request expires; nil, and the timer stops, when none is open.
    private func nextDeadline() -> Duration? {
        state.withLock { state in
            let first = state.books.values.compactMap {
                $0.open.filter { !$0.deciding }.map(\.openedAt).min()
            }.min()
            guard let first else {
                state.sweeping = false
                return nil
            }
            return first + self.waitLimit
        }
    }
}
