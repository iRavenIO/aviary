import AviaryConfig
import AviaryGateway
import AviaryKit
import AviaryRuns
import AviaryTelemetry
import AviaryWorkspace
import Foundation
import Synchronization

// The daemon raises access requests from the gateway's refusals and
// acts on the person's answers. The file lives beside the daemon service, not beside the request
// book, because an answer acts through the service's paths of `allowRule` and `removeRule`.

/// The paths an answer acts through. `LiveAllowRules` meets it.
protocol AccessRuleActing: Sendable {
    /// The path of `allowRule` for this run only: the rule is pushed to the run's gateway and an
    /// event written; the project file is not touched.
    func addForRun(_ rule: GatewayRule, run: Run) async throws(AviaryError)
    /// The path of `allowRule`: the rule goes to `run.network.allow` of the run's project file
    /// and to the run's gateway.
    func add(_ rule: GatewayRule, written: ConfigRule, run: Run) async throws(AviaryError)
        -> AllowRuleReply
    /// The path of `removeRule`.
    func remove(ruleId: String, run: Run) async throws(AviaryError) -> RemoveRuleReply
    /// The same for a `once` rule whose time is over: no person removes it.
    func removeExpired(ruleId: String, run: Run) async throws(AviaryError) -> RemoveRuleReply
}

extension AccessRuleActing {
    func removeExpired(ruleId: String, run: Run) async throws(AviaryError) -> RemoveRuleReply {
        try await remove(ruleId: ruleId, run: run)
    }
}

/// The rule an answer adds and the facts a run's requests are judged by.
enum AccessRule {
    /// A `once` rule is taken out again after this time.
    static let onceLimit: Duration = .seconds(600)
    /// The tries to take a `once` rule out, and the wait between two tries.
    static let removeTries = 3
    static let removeRetryDelay: Duration = .seconds(10)
    /// The start of the id of every rule an answer adds.
    static let idPrefix = "access-"

    /// The error of an answer the dialog does not offer for `request` (`project` for
    /// root, and `once` for a cut root command).
    static func notOffered(_ answer: AccessAnswer, for request: AccessRequest) -> AviaryError {
        AviaryError(
            .invalidState,
            message:
                "A \(request.kind.rawValue) request can't be answered \(answer.rawValue). Answer "
                + request.answers.map(\.rawValue).joined(separator: ", ") + ".")
    }

    /// A new rule id: `access-` and 12 lowercase hex digits.
    static func newID() -> String {
        let hex = UUID().uuidString.lowercased().filter(\.isHexDigit)
        return idPrefix + String(hex.prefix(12))
    }

    /// The rule for `request`: exactly its host, the port it was seen on or 443, every
    /// path and method, no credential, no schema, never a pattern. The rule goes through the
    /// checks of `allowRule` (`AllowRules.gatewayRule`). A request that is not for a host or
    /// a port, or a target that is not one plain host name, gives no rule.
    ///
    /// A gateway rule has no scheme; protocol `http` covers HTTP and HTTPS
    /// alike. The scheme is held by the port: 443 for HTTPS, the port seen for a plain request.
    static func rule(for request: AccessRequest, id: String) throws(AviaryError) -> (
        written: ConfigRule, gateway: GatewayRule
    ) {
        guard request.kind == .host || request.kind == .port else {
            throw AviaryError(.invalidState, message: "A folder request adds no network rule.")
        }
        let host = request.target
        guard !host.isEmpty, host == host.lowercased(),
            host.unicodeScalars.allSatisfy({
                ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "."
            }),
            !host.hasPrefix("."), !host.hasSuffix("."), !host.contains("..")
        else {
            throw AviaryError(
                .invalidState, message: "The request's host is not one plain host name.")
        }
        let port = request.port ?? 443
        guard (1...65_535).contains(port) else {
            throw AviaryError(.invalidState, message: "The request's port is not 1 to 65535.")
        }
        let written = ConfigRule(host: host, id: id, port: port, protocol: .http)
        let gateway = try AllowRules.gatewayRule(written)
        // The checks above already hold these; they stay so that no later change of the rule's
        // defaults can widen what an answer allows.
        guard gateway.host == host, gateway.port == port, gateway.credential == nil,
            gateway.schema == nil, gateway.paths.isEmpty, gateway.methods.isEmpty,
            !gateway.websocket
        else {
            throw AviaryError(.internal, message: "The access rule is not exactly the request.")
        }
        return (written, gateway)
    }

    /// The facts of `run` for the request book. The deny list is the run's frozen
    /// `run.network.deny`, read as the gateway reads it (an exact entry also refuses the names
    /// under it; an entry the gateway can't read refuses every host). A host that the checks
    /// of `allowRule` refuse (an address, `localhost`) is refused too: no answer could allow it.
    ///
    /// A blocked country or address is a property of an address, not of a
    /// name, and the daemon does not resolve names. The gateway's firewall still refuses such
    /// an address after any answer, so an answer never lifts that block.
    static func facts(
        run: Run, mode: NetworkMode, forbidden: ForbiddenFolders,
        paths: ProjectAllowedPaths? = nil, desktopRoots: [String]? = nil,
        policy: PolicyDocument? = nil
    ) -> RunPolicyFacts {
        let deny = denyList(of: run.effectiveConfig)
        var facts = RunPolicyFacts(
            mode: mode, forbidden: forbidden,
            // Only a Direct mount run has protected paths to ask for.
            protectedPaths: run.filesystemMode == .direct
                ? ProjectAllowedPaths.sent(
                    all: RunCoordinator.directProtectedPaths,
                    allowed: paths?.allowed(project: run.projectId) ?? [])
                : nil,
            desktopRoots: desktopRoots,
            isDenied: { host, _ in
                let name = host.lowercased()
                if (try? AllowRules.gatewayRule(ConfigRule(host: name, id: "probe"))) == nil {
                    return true
                }
                return deny.contains { denies($0, name) }
            })
        // The run's folded `access.kinds` and
        // `access.answers` (the person's Global value, the policy's `defaults` and `force`)
        // and the policy's `allow` narrow the kinds and the answers; nil allows all.
        let effective = run.effectiveConfig
        facts.policyLabel = policy?.label
        let kinds = Set(
            AccessRequestKind.allCases.filter {
                PolicyGate.allowsAccessKind($0, effective: effective, under: policy)
            })
        facts.allowedKinds = kinds.count == AccessRequestKind.allCases.count ? nil : kinds
        facts.hasNobody = HeadlessRun.hasNobody(run)
        facts.allowedAnswers = PolicyGate.allowedAnswers(effective: effective, under: policy)
        return facts
    }

    /// `run.network.deny` of a stored configuration.
    static func denyList(of config: RecordJSON?) -> [String] {
        guard case .object(let root)? = config, case .object(let run)? = root["run"],
            case .object(let network)? = run["network"], case .array(let items)? = network["deny"]
        else { return [] }
        return items.compactMap {
            if case .string(let text) = $0 { return text }
            return nil
        }
    }

    /// The meaning of one deny entry (the gateway's `matchDeny`): `*.b` refuses every name under
    /// `b`; an exact `b` refuses `b` and every name under it. An entry that is not a host name
    /// refuses every host, as the gateway then blocks every request.
    static func denies(_ entry: String, _ host: String) -> Bool {
        var base = entry.lowercased()
        let wildcard = base.hasPrefix("*.")
        if wildcard { base.removeFirst(2) }
        guard (try? AllowRules.gatewayRule(ConfigRule(host: base, id: "probe"))) != nil else {
            return true
        }
        if !wildcard, host == base { return true }
        return host.count > base.count + 1 && host.hasSuffix("." + base)
    }
}

/// Acts on the person's answer to an access request and writes its event.
///
/// - `once`: the rule for this run, taken out again after `AccessRule.onceLimit` by the path of
///   `removeRule`; the run's end cancels the removal (the rule ends with the run's gateway).
/// - `session`: the rule for this run.
/// - `project`: the rule through the path of `allowRule`, which writes exactly this one rule to
///   `run.network.allow` of the project file and pushes it to the run's gateway.
/// - `deny`: nothing; the request book has marked the target.
final class AccessAnswers: Sendable {
    private let rules: any AccessRuleActing
    private let clock: any TelemetryClock
    private let events: AccessEvents
    /// The pending removals of `once` rules, by run and rule id, and the runs that ended, so
    /// that an answer applied after the end schedules nothing.
    private let removals = Mutex(Removals())

    private struct Removals {
        var tasks: [String: [String: Task<Void, Never>]] = [:]
        var ended: [String] = []
        var endedSet: Set<String> = []
    }

    /// Where a `project` answer to a path request is kept.
    private let paths: ProjectAllowedPaths?
    /// Where the Always answer to a Desktop folder request is kept.
    private let desktopHooks: DesktopAccessHooks?

    init(
        rules: any AccessRuleActing, clock: any TelemetryClock, events: AccessEvents,
        paths: ProjectAllowedPaths? = nil, desktopHooks: DesktopAccessHooks? = nil
    ) {
        self.paths = paths
        self.desktopHooks = desktopHooks
        self.rules = rules
        self.clock = clock
        self.events = events
    }

    /// Acts on `answer` to `request` of `run` and writes the answer's event. Returns the id of
    /// the rule it added, nil for `deny`. The event holds what took effect: the
    /// answer once its rule is added, `deny` when no rule could be added; the log line and the
    /// error then say why.
    @discardableResult
    func apply(_ request: AccessRequest, _ answer: AccessAnswer, run: Run?)
        async throws(AviaryError) -> String?
    {
        do {
            let id = try await act(request, answer, run: run)
            await events.write(request, .answered, answer: answer, by: .macUser)
            return id
        } catch {
            await events.write(request, .answered, answer: .deny, by: .macUser)
            throw error
        }
    }

    private func act(_ request: AccessRequest, _ answer: AccessAnswer, run: Run?)
        async throws(AviaryError) -> String?
    {
        guard answer != .deny else { return nil }
        // An answer the request does not offer (the kind's answers, narrowed by
        // the policy's `access.answers`) is refused for every kind.
        guard request.answers.contains(answer) else {
            throw AccessRule.notOffered(answer, for: request)
        }
        guard let run, run.id.rawValue == request.runId else {
            throw AviaryError(
                .invalidState,
                message: "The run \(request.runId) is not Running, so nothing was allowed.")
        }
        if request.kind == .ssh {
            // The relay signs once the answer is in; no gateway rule.
            events.line("run \(request.runId) access \(answer.rawValue): an SSH signature")
            return nil
        }
        if request.kind == .key {
            // The gateway gets the answer from `askKey`; no rule.
            events.line("run \(request.runId) access \(answer.rawValue): a stored key")
            return nil
        }
        if request.kind == .root {
            // Root is about the VM only. No gateway rule; the guest acts on the grant.
            guard request.answers.contains(answer) else {
                throw AccessRule.notOffered(answer, for: request)
            }
            events.line("run \(request.runId) access \(answer.rawValue): root in the VM")
            return nil
        }
        if request.kind == .path {
            // No gateway rule. `session` holds for this run only, in
            // the guest; `project` also keeps the path for the project's next Direct runs.
            guard request.answers.contains(answer) else {
                throw AccessRule.notOffered(answer, for: request)
            }
            if answer == .project, request.target.hasPrefix("/") {
                // The third answer of a Desktop folder is Always; the
                // per-project list is not used.
                guard let desktopHooks else {
                    throw AviaryError(.invalidState, message: "No place keeps Desktop folders.")
                }
                try await desktopHooks.always(run: run.id, folder: request.target)
            } else if answer == .project {
                guard let paths else {
                    throw AviaryError(.invalidState, message: "No place keeps allowed paths.")
                }
                try paths.allow(path: request.target, project: run.projectId)
            }
            events.line("run \(request.runId) access \(answer.rawValue): path \(request.target)")
            return nil
        }
        let id = AccessRule.newID()
        let rule = try AccessRule.rule(for: request, id: id)
        do {
            switch answer {
            case .once:
                try await rules.addForRun(rule.gateway, run: run)
                scheduleRemoval(ruleId: id, run: run)
            case .session:
                try await rules.addForRun(rule.gateway, run: run)
            case .project:
                _ = try await rules.add(rule.gateway, written: rule.written, run: run)
            case .deny:
                return nil
            }
        } catch {
            events.line(
                "run \(request.runId) access \(answer.rawValue) for \(request.target) failed: \(error.message)"
            )
            throw error
        }
        events.line(
            "run \(request.runId) access \(answer.rawValue): rule \(id) for \(request.target) port \(rule.gateway.port ?? 443)"
        )
        return id
    }

    /// The run stopped: its pending removals are cancelled.
    func runEnded(_ run: String) {
        let tasks = removals.withLock { all in
            if all.endedSet.insert(run).inserted {
                all.ended.append(run)
                if all.ended.count > AccessRequests.maxEndedRuns {
                    all.endedSet.remove(all.ended.removeFirst())
                }
            }
            return all.tasks.removeValue(forKey: run)
        }
        for task in (tasks ?? [:]).values { task.cancel() }
    }

    /// The pending removal of `ruleId` of `run`. For tests.
    func removal(run: String, ruleId: String) -> Task<Void, Never>? {
        removals.withLock { $0.tasks[run]?[ruleId] }
    }

    /// True while the removal of `ruleId` of `run` is still pending: a run's end that came
    /// first has removed the entry and cancelled the task.
    private func isPending(_ run: String, _ ruleId: String) -> Bool {
        removals.withLock { $0.tasks[run]?[ruleId] != nil }
    }

    private func forget(_ run: String, _ ruleId: String) {
        removals.withLock { all in
            all.tasks[run]?[ruleId] = nil
            if all.tasks[run]?.isEmpty == true { all.tasks[run] = nil }
        }
    }

    private func scheduleRemoval(ruleId: String, run: Run) {
        let key = run.id.rawValue
        // The task is made and stored under the lock, so it always finds its own entry. A run
        // that already ended has no gateway left, so nothing is scheduled.
        removals.withLock { all in
            guard !all.endedSet.contains(key) else { return }
            all.tasks[key, default: [:]][ruleId] = Task { [self] in
                do { try await clock.sleep(for: AccessRule.onceLimit) } catch { return }
                var why = ""
                for attempt in 1...AccessRule.removeTries {
                    if attempt > 1 {
                        do { try await clock.sleep(for: AccessRule.removeRetryDelay) } catch {
                            return
                        }
                    }
                    guard isPending(key, ruleId), !Task.isCancelled else { return }
                    do throws(AviaryError) {
                        _ = try await rules.removeExpired(ruleId: ruleId, run: run)
                        forget(key, ruleId)
                        events.line("run \(key) access once: rule \(ruleId) removed after 600 s")
                        return
                    } catch {
                        why = error.message
                        events.line(
                            "run \(key) access once: rule \(ruleId) not removed, try \(attempt): \(why)"
                        )
                    }
                }
                forget(key, ruleId)
                events.line(
                    "run \(key) access once: rule \(ruleId) stays until the run ends: \(why)")
            }
        }
    }
}

/// Writes the access event to the run's events and a line of category `access`.
struct AccessEvents: Sendable {
    /// Stores one event; the store gives it its id.
    var store: @Sendable (Event) async -> Void
    /// One line of category `access`.
    var line: @Sendable (String) -> Void

    static let logger = AviaryLog.logger("access")

    /// Lines go to the system log under the category `access`.
    static let systemLine: @Sendable (String) -> Void = { text in
        logger.notice("\(text, privacy: .public)")
    }

    /// The event of signatures made with the person's SSH key: host, key fingerprint, the
    /// answer that allowed it and how many it stands for.
    func write(_ signed: SSHSigned, run: RunID) async {
        let answer = signed.session ? "session" : "once"
        let text =
            "SSH key \(signed.fingerprint) signed in to \(signed.host) (\(answer))"
            + (signed.count > 1 ? ", \(signed.count) times" : "")
        await store(
            Event(
                runId: run, id: 0, ts: Date().epochMicroseconds, kind: .system,
                source: .hostMonitor, trust: .host, summary: Event.truncatedSummary(text),
                status: .ok,
                attrs: .object([
                    "note": .string("ssh-signature"), "host": .string(signed.host),
                    "key": .string(signed.fingerprint), "answer": .string(answer),
                    "count": .string(String(signed.count)),
                ])))
        line("run \(run.rawValue) \(text)")
    }

    func write(_ use: GatewayKeyUse, label: String, run: RunID) async {
        let text = "Key \(label) was used for \(use.host)"
        await store(
            Event(
                runId: run, id: 0, ts: Date().epochMicroseconds, kind: .system,
                source: .hostMonitor, trust: .host, summary: Event.truncatedSummary(text),
                status: .ok,
                attrs: .object([
                    "note": .string("key-use"), "host": .string(use.host), "key": .string(label),
                ])))
        line("run \(run.rawValue) \(text)")
    }

    /// The fingerprint in the reason of an ssh request, which the relay builds as
    /// `<host> (SHA256:...)`. A host name holds no parenthesis.
    static func fingerprint(inReason reason: String?) -> String {
        guard let reason, let open = reason.range(of: "(SHA256:"),
            let close = reason[open.upperBound...].firstIndex(of: ")")
        else { return "SSH key" }
        return "SHA256:" + reason[open.upperBound..<close]
    }

    func write(
        _ request: AccessRequest, _ step: AccessRequestEvent.Step, answer: AccessAnswer? = nil,
        policy: String? = nil, reason: String? = nil, by person: EventActor? = nil
    ) async {
        guard let run = RunID(rawValue: request.runId) else { return }
        // Record contract, section 5: the program asks; a person answers, or a rule of Aviary
        // does (a policy, a rule of the session, nobody there). The other steps name nobody.
        let actor: EventActor? =
            switch step {
            case .raised: .macProgram
            case .answered: person ?? .macSystem
            case .expired, .dropped: nil
            }
        // The target of an ssh request is the key's comment, which often holds an
        // e-mail address. The person sees it in the question; nothing stored or logged does.
        let stored =
            switch request.kind {
            case .ssh: Self.fingerprint(inReason: request.reason)
            case .key:
                // The server, which is the first word. The path of the request is not kept twice.
                request.target + " for "
                    + (request.reason?.split(separator: " ").first.map(String.init) ?? "")
            default: request.target
            }
        let record = AccessRequestEvent(
            requestId: request.id, kind: request.kind, target: stored,
            source: request.source, step: step, answer: answer, policy: policy,
            reason: reason)
        var event = record.event(runId: run, at: Date().epochMicroseconds)
        event.actor = actor
        await store(event)
        let port = request.port.map { " port \($0)" } ?? ""
        // The log names the reason of an ssh request: the host and the fingerprint.
        let target = request.kind == .ssh ? request.reason ?? "" : request.target
        line(
            "run \(request.runId) access \(step.rawValue)\(answer.map { " \($0.rawValue)" } ?? ""): "
                + "\(request.kind.rawValue) \(target)\(port) from \(request.source.rawValue)"
                + (reason.map { " (\($0))" } ?? "")
        )
    }

    /// The two rows of a request that nobody can answer.
    func writeNobody(_ request: AccessRequest) async {
        await write(request, .raised)
        await write(request, .answered, answer: .deny, reason: AccessRequestEvent.noAnswerer)
    }
}

/// The daemon's request book behind the XPC calls, with the raise from the
/// gateway's refusals and the acts of the answers. It takes `book` or `raise`
/// for the agent's own requests.
final class LiveAccessRequests: AccessRequestServing {
    /// The run and its facts, or nil when the run is not Running with a gateway.
    typealias Facts = @Sendable (RunID) async -> (run: Run, facts: RunPolicyFacts)?

    /// The one book of the daemon.
    let book: AccessRequests
    let answers: AccessAnswers
    private let facts: Facts
    private let events: AccessEvents
    private let clock: any TelemetryClock
    private let waker: AppWaker
    private let state = Mutex(State())

    private struct State {
        /// The runs that raised a request since they started, for `open(run: nil)`.
        var runs: Set<String> = []
        /// When each run last wrote a `dropped` event: one per raise window.
        var lastDrop: [String: Duration] = [:]
        /// The gate of the gateway's refusals, per run.
        var gates: [String: RefusedGate] = [:]
        /// The policy refusals of each run in the raise window: the
        /// kind and target of each, and when it last wrote its event.
        var sshRefusalLogged: Set<String> = []
        var policyRefusals: [String: [String: Duration]] = [:]
    }

    /// The hosts a run's refusals raised lately and when, kept in memory. The refusals of the
    /// gateway pass it before any task or database read is started.
    private struct RefusedGate {
        var seen: [String: Duration] = [:]
        var passed: [Duration] = []
    }

    init(
        rules: any AccessRuleActing, facts: @escaping Facts, events: AccessEvents,
        clock: any TelemetryClock = SuspendingTelemetryClock(),
        waker: AppWaker = AppWaker(appContents: nil), paths: ProjectAllowedPaths? = nil,
        desktopHooks: DesktopAccessHooks? = nil,
        answerLimit: Duration = AccessRequests.answerLimit
    ) {
        self.facts = facts
        self.events = events
        self.clock = clock
        self.waker = waker
        self.answers = AccessAnswers(
            rules: rules, clock: clock, events: events, paths: paths, desktopHooks: desktopHooks)
        self.book = AccessRequests(
            clock: clock, answerLimit: answerLimit,
            onExpire: { ended in
                Task { for request in ended { await events.write(request, .expired) } }
            })
    }

    func open(run: RunID?) async -> [AccessRequest] {
        waker.listed()
        if let run { return book.open(run: run.rawValue) }
        let runs = state.withLock { $0.runs }.sorted()
        return runs.flatMap { book.open(run: $0) }.sorted { $0.raisedAt < $1.raisedAt }
    }

    func answer(run: RunID, id: String, answer: AccessAnswer) async throws(AviaryError)
        -> AccessRequest?
    {
        // An answer the dialog does not offer for the kind is refused, and the request
        // stays open for a valid answer.
        if let asked = book.open(run: run.rawValue).first(where: { $0.id == id }),
            !asked.answers.contains(answer)
        {
            throw AccessRule.notOffered(answer, for: asked)
        }
        // A rule needs a Running run; the request stays open when the run is not.
        var live: Run?
        if answer != .deny {
            guard let found = await facts(run) else {
                guard book.open(run: run.rawValue).contains(where: { $0.id == id }) else {
                    return nil
                }
                throw AviaryError(
                    .invalidState,
                    message: "The run \(run.rawValue) is not Running, so nothing can be allowed.")
            }
            live = found.run
        }
        guard let request = book.take(run: run.rawValue, id: id) else { return nil }
        // The agent's waiter learns the outcome only once the rule is in place, and
        // `deny` when no rule could be added.
        do {
            try await answers.apply(request, answer, run: live)
        } catch {
            book.finish(run: run.rawValue, id: id, answer: answer, outcome: .deny)
            throw error
        }
        book.finish(run: run.rawValue, id: id, answer: answer, outcome: answer)
        return request
    }

    /// Raises `request` and writes its event: `raised` for a new open request, `dropped` once
    /// per raise window over a bound. A request that may never be asked writes nothing; the
    /// gateway's own record already says that it was refused.
    @discardableResult
    func raise(_ request: AccessRequest) async -> AccessRequests.Raised? {
        guard let run = RunID(rawValue: request.runId), let found = await facts(run) else {
            return nil
        }
        // A kind the run's policy leaves out of `access.kinds` is denied at once,
        // with an event that names the policy. The book refuses it too.
        if let refusal = AccessRequests.policyRefusal(request.kind, policy: found.facts) {
            // One event per run, kind and target per raise window, and
            // at most `maxRaisedPerWindow` per run, so a loop cannot grow the run log.
            if firstPolicyRefusal(request) {
                await events.write(
                    request, .answered, answer: .deny,
                    policy: found.facts.policyLabel ?? "the settings")
            }
            return .refused(refusal)
        }
        let raised = book.raise(request, policy: found.facts)
        switch raised {
        case .open(let kept):
            state.withLock { _ = $0.runs.insert(kept.runId) }
            await events.write(kept, .raised)
            // The person must see it, so the app is opened when nobody is listing.
            waker.raised()
        case .dropped:
            if firstDrop(run: request.runId) { await events.write(request, .dropped) }
        case .granted(let kept):
            // Root for the rest of the run; still an event, with no dialog.
            await events.write(kept, .answered, answer: .session)
        case .nobody(let kept):
            // Not in `runs`, and the app is not woken: nothing waits for the person.
            await events.writeNobody(kept)
        case .already, .refused, .allowed:
            break
        }
        return raised
    }

    /// True when this is the first drop of `run` in the raise window: one event per window.
    private func firstDrop(run: String) -> Bool {
        let now = clock.now()
        return state.withLock { s -> Bool in
            if let last = s.lastDrop[run], now - last < AccessRequests.raiseWindow {
                return false
            }
            s.lastDrop[run] = now
            return true
        }
    }

    /// True when `request`'s policy refusal should write its event: the first for its kind and
    /// target in the raise window, and fewer than `maxRaisedPerWindow` in the window for its run.
    private func firstPolicyRefusal(_ request: AccessRequest) -> Bool {
        let now = clock.now()
        let window = AccessRequests.raiseWindow
        let key = request.kind.rawValue + "\u{0}" + request.target.lowercased()
        return state.withLock { s -> Bool in
            var seen = (s.policyRefusals[request.runId] ?? [:]).filter { now - $0.value < window }
            defer { s.policyRefusals[request.runId] = seen }
            if seen[key] != nil || seen.count >= AccessRequests.maxRaisedPerWindow { return false }
            seen[key] = now
            return true
        }
    }

    /// The handler of the record sink for a refusal of the host rules. It runs on
    /// the sink's path for every refused record, so it decides synchronously and in O(1) per
    /// record whether the refusal goes on to `raiseRefused`: not for an ended run, not for a
    /// host the run raised in the last `raiseWindow`, and not over `maxRaisedPerWindow` per
    /// run. Only a refusal that passes starts a task. True when it passed.
    @discardableResult
    func offerRefused(run: RunID, host: String, port: Int?) -> Bool {
        let name = host.lowercased()
        let id = run.rawValue
        guard !name.isEmpty, name.utf8.count <= 253, !book.hasEnded(run: id) else { return false }
        let now = clock.now()
        let window = AccessRequests.raiseWindow
        let (passed, over) = state.withLock { s -> (Bool, Bool) in
            var gate = s.gates[id] ?? RefusedGate()
            defer { s.gates[id] = gate }
            if let last = gate.seen[name], now - last < window { return (false, false) }
            gate.passed.removeAll { now - $0 >= window }
            if gate.passed.count >= AccessRequests.maxRaisedPerWindow { return (false, true) }
            gate.passed.append(now)
            // At most `maxRaisedPerWindow` names are younger than the window.
            gate.seen = gate.seen.filter { now - $0.value < window }
            gate.seen[name] = now
            return (true, false)
        }
        if passed {
            Task { await self.raiseRefused(run: run, host: name, port: port) }
        } else if over, firstDrop(run: id) {
            let request = AccessRequest(
                id: UUID().uuidString.lowercased(), runId: id, kind: .host, target: name,
                port: port, source: .gateway, raisedAt: Date().epochMicroseconds)
            let events = events
            Task { await events.write(request, .dropped) }
        }
        return passed
    }

    /// A name or request that the gateway refused by the host rules (`RecordSink`).
    @discardableResult
    func raiseRefused(run: RunID, host: String, port: Int?) async -> AccessRequests.Raised? {
        await raise(
            AccessRequest(
                id: UUID().uuidString.lowercased(), runId: run.rawValue, kind: .host,
                target: host, port: port, source: .gateway, raisedAt: Date().epochMicroseconds))
    }

    /// `answerForAgent`, true only when the person allowed it.
    func askForAgent(run: RunID, _ asked: GuestAccessRequest) async -> Bool {
        await answerForAgent(run: run, asked) != .deny
    }

    /// The agent's own request, from the guest's `accessRequest` frame. The book gets
    /// a request id made here, never the guest's: the guest's id only addresses the answer.
    /// The reason is cleaned and the target is checked by the book. The
    /// person's answer once, session or project; `session` for a target allowed a moment ago
    /// and for root granted for the session. A refusal, a drop, a deny, an expiry and
    /// a run that is not Running with a gateway are `deny`.
    func answerForAgent(run: RunID, _ asked: GuestAccessRequest) async -> AccessAnswer {
        let request = AccessRequest(
            id: UUID().uuidString.lowercased(), runId: run.rawValue, kind: asked.kind,
            target: asked.target, port: asked.port == 0 ? nil : asked.port,
            reason: AccessRequest.cleanReason(asked.reason), source: .agent,
            raisedAt: Date().epochMicroseconds,
            fullRoot: asked.kind == .root && asked.fullRoot ? true : nil)
        let id: String
        switch await raise(request) {
        case .open(let kept):
            id = kept.id
        case .already(let kept)
        where kept.source == .gateway && (kept.port ?? 443) == (request.port ?? 443):
            // The gateway raised the same host and port first; the agent waits for that answer.
            id = kept.id
        case .allowed, .granted:
            // The rule for exactly this target was added a moment ago and is in place, or the
            // person gave root for the session.
            return .session
        case .refused(let why):
            events.line(
                "run \(run.rawValue) access refused: \(request.kind.rawValue) from agent: \(why)")
            return .deny
        case .already, .dropped, .nobody, nil:
            // An agent request of the same target already waits for the person, the run is
            // over a bound or has nobody to ask, or it is not Running.
            return .deny
        }
        return await book.wait(run: run.rawValue, id: id)
    }

    /// The question before one signature, raised only by the daemon's relay. A task
    /// cancelled while it waits takes the question back.
    func askSSH(run: RunID, _ question: SSHSignQuestion) async -> SSHSignVerdict {
        let request = AccessRequest(
            id: UUID().uuidString.lowercased(), runId: run.rawValue, kind: .ssh,
            target: question.target, reason: question.reason, source: .agent,
            raisedAt: Date().epochMicroseconds)
        guard let found = await facts(run), !Task.isCancelled else { return .unanswered }
        if let refusal = AccessRequests.policyRefusal(.ssh, policy: found.facts) {
            // Once per run: the VM can repeat the request without end.
            if state.withLock({ $0.sshRefusalLogged.insert(run.rawValue).inserted }) {
                events.line("run \(run.rawValue) access refused: ssh: \(refusal)")
            }
            return .unanswered
        }
        let raised = book.raiseSSH(
            request, fingerprint: question.fingerprint, host: question.host,
            policy: found.facts)
        switch raised {
        case .open(let kept):
            state.withLock { _ = $0.runs.insert(kept.runId) }
            await events.write(kept, .raised)
            waker.raised()
        case .dropped:
            if firstDrop(run: request.runId) { await events.write(request, .dropped) }
            return .unanswered
        case .refused(let why):
            events.line("run \(run.rawValue) access refused: ssh: \(why)")
            return .unanswered
        case .nobody(let kept):
            await events.writeNobody(kept)
            return .unanswered
        case .already, .allowed, .granted:
            return .unanswered
        }
        let answer = await book.wait(run: run.rawValue, id: request.id)
        if Task.isCancelled {
            if let withdrawn = book.withdraw(run: run.rawValue, id: request.id) {
                await events.write(withdrawn, .expired)
            }
            return .unanswered
        }
        switch answer {
        case .once: return .once
        case .session: return .session
        case .project: return .unanswered
        case .deny:
            return book.isDenied(
                run: run.rawValue, fingerprint: question.fingerprint, host: question.host)
                ? .denied : .unanswered
        }
    }

    /// The run's event of signatures the relay passed to the VM.
    func signedSSH(run: RunID, _ signed: SSHSigned) async {
        await events.write(signed, run: run)
    }

    func usedKey(run: RunID, label: String, _ use: GatewayKeyUse) async {
        await events.write(use, label: label, run: run)
    }

    /// Asks the person about a key of theirs for one server. `label` is the key's name. Every
    /// outcome but an allowing answer refuses the key.
    func askKey(run: RunID, label: String, _ question: GatewayKeyQuestion) async -> AccessAnswer {
        let request = AccessRequest(
            id: UUID().uuidString.lowercased(), runId: run.rawValue, kind: .key, target: label,
            reason: "\(question.host) \(question.method) \(question.path)", source: .gateway,
            raisedAt: Date().epochMicroseconds)
        guard let found = await facts(run) else { return .deny }
        switch book.raiseKey(
            request, slot: question.slot, host: question.host, policy: found.facts)
        {
        case .open(let kept):
            state.withLock { _ = $0.runs.insert(kept.runId) }
            await events.write(kept, .raised)
            waker.raised()
        case .dropped:
            if firstDrop(run: request.runId) { await events.write(request, .dropped) }
            return .deny
        case .refused(let why):
            events.line("run \(run.rawValue) access refused: key: \(why)")
            return .deny
        case .nobody(let kept):
            await events.writeNobody(kept)
            return .deny
        case .already, .allowed, .granted:
            return .deny
        }
        return await book.wait(run: run.rawValue, id: request.id)
    }

    /// False when the run is not Running, or its network mode or policy refuses a
    /// signature now.
    func maySignSSH(run: RunID) async -> Bool {
        guard let found = await facts(run) else { return false }
        return found.facts.mode != .blocked && found.facts.mode != .agentMcp
            && AccessRequests.policyRefusal(.ssh, policy: found.facts) == nil
    }

    /// The run stopped: its open requests end as `deny` with their events, and its
    /// pending `once` removals are cancelled.
    func runEnded(_ run: RunID) async {
        answers.runEnded(run.rawValue)
        let ended = book.end(run: run.rawValue)
        state.withLock {
            $0.runs.remove(run.rawValue)
            $0.lastDrop[run.rawValue] = nil
            $0.gates[run.rawValue] = nil
            $0.policyRefusals[run.rawValue] = nil
            $0.sshRefusalLogged.remove(run.rawValue)
        }
        for request in ended { await events.write(request, .expired) }
    }
}

/// The run's end reaches the request book after the other clean-ups.
struct AccessEndAtRunEnd: RunCleaning {
    let inner: any RunCleaning
    let access: LiveAccessRequests

    func runEnded(run: RunID) async -> [String] {
        let lines = await inner.runEnded(run: run)
        await access.runEnded(run)
        return lines
    }

    func runEndedWithoutWork(run: RunID) async -> [String] {
        let lines = await inner.runEndedWithoutWork(run: run)
        await access.runEnded(run)
        return lines
    }
}
