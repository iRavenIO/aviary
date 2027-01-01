import AviaryConfig
import AviaryKit
import AviaryStorage
import AviaryTelemetry
import AviaryWorkspace
import Foundation
import Synchronization
import Testing

@testable import AviaryGateway
@testable import AviaryRuns
@testable import aviaryd

// The rule an answer adds is exactly the request's target
// a `once` rule goes after 600 s on the clock and not after the run's end, `project`
// writes one rule, and only the two refusals of the host rules raise a request.

/// A clock that moves only when the test moves it.
private final class FakeClock: TelemetryClock, Sendable {
    private struct Sleeper {
        var id: Int
        var due: Duration
        var continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now: Duration = .zero
        var next = 0
        var sleepers: [Sleeper] = []
    }

    private let state = Mutex(State())

    func now() -> Duration { state.withLock { $0.now } }

    var sleeping: Int { state.withLock { $0.sleepers.count } }

    func sleep(for duration: Duration) async throws {
        let id = state.withLock { s -> Int in
            s.next += 1
            return s.next
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                let ready = state.withLock { s -> Bool in
                    if Task.isCancelled { return false }
                    s.sleepers.append(
                        Sleeper(id: id, due: s.now + duration, continuation: continuation))
                    return true
                }
                if !ready { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let gone = state.withLock { s -> Sleeper? in
                guard let index = s.sleepers.firstIndex(where: { $0.id == id }) else { return nil }
                return s.sleepers.remove(at: index)
            }
            gone?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due = state.withLock { s -> [Sleeper] in
            s.now += duration
            let due = s.sleepers.filter { $0.due <= s.now }
            s.sleepers.removeAll { $0.due <= s.now }
            return due
        }
        for sleeper in due { sleeper.continuation.resume() }
    }

    /// Whether a task sleeps that wakes `duration` from now. A count of the sleepers says less: the timer that expires
    /// requests sleeps on this clock too.
    func sleeps(for duration: Duration) -> Bool {
        state.withLock { s in s.sleepers.contains { $0.due == s.now + duration } }
    }

    /// Waits, without a wall-clock limit, for such a task.
    func waitForSleeper(of duration: Duration) async {
        while !sleeps(for: duration) { await Task.yield() }
    }
}

/// The paths of `allowRule` and `removeRule`, recorded.
private final class FakeRules: AccessRuleActing, Sendable {
    enum Call: Equatable {
        case addForRun(GatewayRule)
        case add(GatewayRule, ConfigRule)
        case remove(String)
    }

    private let calls = Mutex<[Call]>([])
    var all: [Call] { calls.withLock { $0 } }
    /// The rules taken out because their time was over.
    let expired = Mutex<[String]>([])
    func removeExpired(ruleId: String, run: Run) async throws(AviaryError) -> RemoveRuleReply {
        expired.withLock { $0.append(ruleId) }
        return try await remove(ruleId: ruleId, run: run)
    }
    /// When true, adding a rule fails as a failed push to the gateway would.
    let failAdds = Mutex(false)
    /// The number of removals that fail before one works.
    let failRemovals = Mutex(0)
    /// Called while a rule is being added, before the add returns.
    let onAdd = Mutex<(@Sendable () -> Void)?>(nil)

    func addForRun(_ rule: GatewayRule, run: Run) async throws(AviaryError) {
        onAdd.withLock { $0 }?()
        if failAdds.withLock({ $0 }) {
            throw AviaryError(.internal, message: "the gateway did not take the rule")
        }
        calls.withLock { $0.append(.addForRun(rule)) }
    }

    func add(_ rule: GatewayRule, written: ConfigRule, run: Run) async throws(AviaryError)
        -> AllowRuleReply
    {
        calls.withLock { $0.append(.add(rule, written)) }
        return AllowRuleReply(runId: run.id.rawValue, ruleId: rule.id, file: "/p/aviary.yaml")
    }

    func remove(ruleId: String, run: Run) async throws(AviaryError) -> RemoveRuleReply {
        let fail = failRemovals.withLock { left -> Bool in
            guard left > 0 else { return false }
            left -= 1
            return true
        }
        if fail { throw AviaryError(.internal, message: "the gateway did not answer") }
        calls.withLock { $0.append(.remove(ruleId)) }
        return RemoveRuleReply(runId: run.id.rawValue, ruleId: ruleId, file: nil)
    }
}

private final class Collected<T: Sendable>: Sendable {
    private let items = Mutex<[T]>([])
    func append(_ item: T) { items.withLock { $0.append(item) } }
    var all: [T] { items.withLock { $0 } }
}

private let runID = RunID(ulid: ULID(value: 7))

private func liveRun(deny: [String] = [], access: RecordJSON? = nil) -> Run {
    var root: [String: RecordJSON] = [
        "run": .object(["network": .object(["deny": .array(deny.map { .string($0) })])])
    ]
    if let access { root["access"] = access }
    let config: RecordJSON = .object(root)
    return FakeReader.run(runID, state: .running, effectiveConfig: config)
}

private let forbidden = ForbiddenFolders(
    homeFolder: "/Users/test", configRoot: "/Users/test/.aviary",
    dataFolder: "/Users/test/Library/Application Support/Aviary")

private struct World {
    let clock = FakeClock()
    let rules = FakeRules()
    let events = Collected<Event>()
    let lines = Collected<String>()
    /// One item per read of the run's facts (the database read of the live daemon).
    let reads = Collected<Int>()
    let access: LiveAccessRequests

    /// Where a project answer to a path request is kept, for a test to read.
    let pathsFolder = NSTemporaryDirectory() + "aviary-w4-" + UUID().uuidString
    let paths: ProjectAllowedPaths
    /// The folders a Desktop run's Always answer kept.
    let always = Collected<String>()

    init(
        deny: [String] = [], mode: NetworkMode = .allowlist, running: Bool = true,
        direct: Bool = false, desktopRoots: [String]? = nil, alwaysFails: Bool = false,
        policy: PolicyDocument? = nil, accessLists: RecordJSON? = nil, nobody: Bool = false,
        waker: AppWaker = AppWaker(appContents: nil)
    ) {
        let kept = always
        let hooks = DesktopAccessHooks()
        hooks.set(
            roots: { _ in desktopRoots },
            always: { (_, folder) async throws(AviaryError) in
                if alwaysFails { throw AviaryError(.shareRefused, message: "list is full") }
                kept.append(folder)
            })
        var built = liveRun(deny: deny, access: accessLists)
        if direct || desktopRoots != nil { built.filesystemMode = .direct }
        if nobody { built.stats = .object(["start": .object(["nobody": .bool(true)])]) }
        let run = built
        let folder = pathsFolder
        let paths = ProjectAllowedPaths(fileFor: { folder + "/" + $0 + "/allowed-paths.json" })
        self.paths = paths
        let (events, lines, reads) = (events, lines, reads)
        access = LiveAccessRequests(
            rules: rules,
            facts: { id in
                reads.append(1)
                guard running, id == run.id else { return nil }
                return (
                    run,
                    AccessRule.facts(
                        run: run, mode: mode, forbidden: forbidden, paths: paths,
                        desktopRoots: await hooks.roots(of: id), policy: policy)
                )
            },
            events: AccessEvents(
                store: { events.append($0) }, line: { lines.append($0) }),
            clock: clock, waker: waker, paths: paths, desktopHooks: hooks)
    }

    var steps: [String] {
        events.all.compactMap { AccessRequestEvent(event: $0) }.map {
            $0.step.rawValue + ($0.answer.map { ":" + $0.rawValue } ?? "")
        }
    }

    /// Whether a request is open and its `raised` event is written. The event follows a moment after the request is in
    /// the book, and an answer given in between would be written first.
    var isAsking: Bool {
        let raised = events.all.compactMap { AccessRequestEvent(event: $0) }
            .filter { $0.step == .raised }.map(\.requestId)
        return access.book.open(run: runID.rawValue).contains { raised.contains($0.id) }
    }

    func raise(_ host: String, port: Int? = nil) async -> AccessRequest? {
        if case .open(let request)? = await access.raiseRefused(run: runID, host: host, port: port)
        {
            return request
        }
        return nil
    }
}

@Suite struct AccessAnswerTests {
    // MARK: The SSH key

    private static let question = SSHSignQuestion(
        target: "me@example.com", reason: "github.com (SHA256:a)", fingerprint: "SHA256:a",
        host: "github.com")

    @Test func aGuestsFrameNeverAsksForTheKey() async {
        let world = World()
        let ended = Collected<AccessAnswer>()
        let asking = Task {
            ended.append(
                await world.access.answerForAgent(
                    run: runID,
                    GuestAccessRequest(id: "g", kind: .ssh, target: "key", port: 0, reason: "r")))
        }
        // A request that opened would wait for the person: see it, rather than hang.
        while ended.all.isEmpty, !world.isAsking {
            await Task.yield()
        }
        #expect(ended.all == [.deny])
        #expect(world.access.book.open(run: runID.rawValue).isEmpty)
        asking.cancel()
        #expect(world.events.all.isEmpty)
    }

    @Test(arguments: [AccessAnswer.once, .session, .deny])
    func theRelaysQuestionAddsNoRuleAndLogsNoComment(answer: AccessAnswer) async throws {
        let world = World()
        async let verdict = world.access.askSSH(run: runID, Self.question)
        while world.access.book.open(run: runID.rawValue).isEmpty { await Task.yield() }
        let request = try #require(world.access.book.open(run: runID.rawValue).first)
        while world.steps.isEmpty { await Task.yield() }
        _ = try await world.access.answer(run: runID, id: request.id, answer: answer)
        let expected: SSHSignVerdict =
            answer == .once ? .once : answer == .session ? .session : .denied
        #expect(await verdict == expected)
        #expect(world.rules.all.isEmpty)
        #expect(world.steps == ["raised", "answered:" + answer.rawValue])
        #expect(!world.lines.all.joined().contains("me@example.com"))
        let records = world.events.all.compactMap { AccessRequestEvent(event: $0) }
        #expect(records.map(\.target) == ["SHA256:a", "SHA256:a"])
        #expect(!world.events.all.map(\.summary).joined().contains("me@example.com"))
    }

    @Test(arguments: AccessAnswer.allCases)
    func theQuestionAboutAKeyIsInTheRecordWithItsName(answer: AccessAnswer) async throws {
        let world = World()
        let question = GatewayKeyQuestion(
            ts: 1, id: 1, slot: "github", host: "api.github.com", method: "GET", path: "/user")
        async let given = world.access.askKey(run: runID, label: "GitHub", question)
        while world.access.book.open(run: runID.rawValue).isEmpty { await Task.yield() }
        let request = try #require(world.access.book.open(run: runID.rawValue).first)
        #expect(request.target == "GitHub" && request.reason == "api.github.com GET /user")
        while world.steps.isEmpty { await Task.yield() }
        _ = try await world.access.answer(run: runID, id: request.id, answer: answer)
        #expect(await given == answer)
        #expect(world.rules.all.isEmpty)
        #expect(world.steps == ["raised", "answered:" + answer.rawValue])
        let records = world.events.all.compactMap { AccessRequestEvent(event: $0) }
        #expect(
            records.map(\.target) == ["GitHub for api.github.com", "GitHub for api.github.com"])
    }

    @Test func theFirstUseOfAKeyIsAnEventOfTheRun() async throws {
        let world = World()
        await world.access.usedKey(
            run: runID, label: "GitHub", GatewayKeyUse(ts: 1, slot: "github", host: "github.com"))
        #expect(world.events.all.map(\.summary) == ["Key GitHub was used for github.com"])
    }

    @Test func aSignatureIsAnEventOfTheRun() async throws {
        let world = World()
        await world.access.signedSSH(
            run: runID,
            SSHSigned(host: "github.com", fingerprint: "SHA256:a", session: true, count: 3))
        let event = try #require(world.events.all.first)
        #expect(event.summary == "SSH key SHA256:a signed in to github.com (session), 3 times")
        #expect(AccessRequestEvent(event: event) == nil)
    }

    @Test func aCancelledQuestionIsTakenBack() async {
        let world = World()
        let task = Task { await world.access.askSSH(run: runID, Self.question) }
        while world.steps.isEmpty { await Task.yield() }
        task.cancel()
        #expect(await task.value == .unanswered)
        #expect(world.access.book.open(run: runID.rawValue).isEmpty)
        #expect(world.steps == ["raised", "expired"])
    }

    @Test(arguments: [NetworkMode.blocked, .agentMcp])
    func aModeWithoutSSHAsksAndSignsNothing(mode: NetworkMode) async {
        let world = World(mode: mode)
        #expect(await world.access.askSSH(run: runID, Self.question) == .unanswered)
        #expect(await world.access.maySignSSH(run: runID) == false)
        #expect(world.steps.isEmpty)
    }

    @Test func aRunThatIsNotRunningMaySignNothing() async {
        #expect(await World(running: false).access.maySignSSH(run: runID) == false)
        #expect(await World().access.maySignSSH(run: runID))
    }

    // MARK: The whole rule

    @Test(arguments: [AccessAnswer.once, .session, .project])
    func eachAnswerAddsExactlyTheRuleOfTheRequest(answer: AccessAnswer) async throws {
        let world = World()
        let request = try #require(await world.raise("api.example.com"))
        let answered = try await world.access.answer(run: runID, id: request.id, answer: answer)
        #expect(answered?.id == request.id)

        let calls = world.rules.all
        try #require(calls.count == 1)
        let id: String
        switch calls[0] {
        case .addForRun(let rule): id = rule.id
        case .add(let rule, _): id = rule.id
        case .remove:
            Issue.record("no removal at once")
            return
        }
        #expect(id.hasPrefix("access-") && id.count == 19 && id == id.lowercased())
        let gateway = GatewayRule(id: id, host: "api.example.com", port: 443)
        let written = ConfigRule(host: "api.example.com", id: id, port: 443, protocol: .http)
        if answer == .project {
            #expect(calls == [.add(gateway, written)])
        } else {
            #expect(calls == [.addForRun(gateway)])
        }
        #expect(world.steps == ["raised", "answered:\(answer.rawValue)"])
        #expect(world.lines.all.count == 3)
    }

    @Test func theSeenPortIsKeptAndNothingElseIsAdded() async throws {
        let world = World()
        let request = try #require(await world.raise("plain.example.com", port: 8080))
        _ = try await world.access.answer(run: runID, id: request.id, answer: .session)
        guard case .addForRun(let rule)? = world.rules.all.first else {
            Issue.record("no rule")
            return
        }
        #expect(rule == GatewayRule(id: rule.id, host: "plain.example.com", port: 8080))
        #expect(rule.paths.isEmpty && rule.methods.isEmpty && rule.credential == nil)
        #expect(!rule.websocket && rule.schema == nil && rule.networkProtocol == "http")
    }

    @Test func aDenyAddsNothingAndTheTargetIsNotAskedAgain() async throws {
        let world = World()
        let request = try #require(await world.raise("api.example.com"))
        _ = try await world.access.answer(run: runID, id: request.id, answer: .deny)
        #expect(world.rules.all.isEmpty)
        #expect(await world.raise("api.example.com") == nil)
        #expect(world.steps == ["raised", "answered:deny"])
    }

    /// Security negative test: a target that holds a pattern, a path, a port, a credential or
    /// an address gives no rule, even if it reached an answer without the book's checks.
    @Test(arguments: [
        "*.example.com", "*", "example.com/admin", "example.com:8443", "user@example.com",
        "Example.com", "example.com.", ".example.com", "a..b.com", "10.0.0.1", "localhost",
        "exa mple.com", "",
    ])
    func aTargetThatIsNotOnePlainHostNeverWidens(target: String) {
        let request = AccessRequest(
            id: "r1", runId: runID.rawValue, kind: .host, target: target, source: .gateway,
            raisedAt: 1)
        #expect(throws: AviaryError.self) { try AccessRule.rule(for: request, id: "access-1") }
    }

    @Test func aFolderRequestAddsNoNetworkRule() {
        let request = AccessRequest(
            id: "r1", runId: runID.rawValue, kind: .folder, target: "/Users/test/src",
            source: .agent, raisedAt: 1)
        #expect(throws: AviaryError.self) { try AccessRule.rule(for: request, id: "access-1") }
    }

    @Test(arguments: ["*.example.com", "example.com/path", "*"])
    func aRecordedHostWithAPatternOrPathRaisesNothing(host: String) async {
        let world = World()
        let raised = await world.access.raiseRefused(run: runID, host: host, port: 443)
        guard case .refused? = raised else {
            Issue.record("raised \(String(describing: raised))")
            return
        }
        #expect(await world.access.open(run: nil).isEmpty)
        #expect(world.events.all.isEmpty)
    }

    // MARK: Once: removal after 600 s

    @Test func aOnceRuleIsRemovedAfterTenMinutesOnTheClock() async throws {
        let world = World()
        let request = try #require(await world.raise("api.example.com"))
        _ = try await world.access.answer(run: runID, id: request.id, answer: .once)
        guard case .addForRun(let rule)? = world.rules.all.first else {
            Issue.record("no rule")
            return
        }
        let removal = try #require(
            world.access.answers.removal(run: runID.rawValue, ruleId: rule.id))
        await world.clock.waitForSleeper(of: AccessRule.onceLimit)
        world.clock.advance(by: .seconds(599))
        #expect(world.rules.all.count == 1)
        world.clock.advance(by: .seconds(1))
        await removal.value
        #expect(world.rules.all == [.addForRun(rule), .remove(rule.id)])
        #expect(world.access.answers.removal(run: runID.rawValue, ruleId: rule.id) == nil)
        // Its time was over; no person took it out.
        #expect(world.rules.expired.withLock { $0 } == [rule.id])
    }

    /// `docs/record-contract.md`, section 5: the program asks and the person answers. An answer that no
    /// person gave is Aviary's, and an expired request names nobody.
    @Test func theEventsNameWhoAskedAndWhoAnswered() async throws {
        let world = World()
        let request = try #require(await world.raise("api.example.com"))
        while world.steps.isEmpty { await Task.yield() }
        _ = try await world.access.answer(run: runID, id: request.id, answer: .deny)
        #expect(world.events.all.map(\.actor) == [.macProgram, .macUser])

        let events = Collected<Event>()
        let writer = AccessEvents(store: { events.append($0) }, line: { _ in })
        await writer.writeNobody(request)
        await writer.write(request, .expired)
        #expect(events.all.map(\.actor) == [.macProgram, .macSystem, nil])
    }

    @Test func theRunsEndCancelsTheRemoval() async throws {
        let world = World()
        let request = try #require(await world.raise("api.example.com"))
        _ = try await world.access.answer(run: runID, id: request.id, answer: .once)
        guard case .addForRun(let rule)? = world.rules.all.first else {
            Issue.record("no rule")
            return
        }
        let removal = try #require(
            world.access.answers.removal(run: runID.rawValue, ruleId: rule.id))
        await world.clock.waitForSleeper(of: AccessRule.onceLimit)
        await world.access.runEnded(runID)
        await removal.value
        world.clock.advance(by: .seconds(601))
        #expect(world.rules.all == [.addForRun(rule)])
    }

    @Test func aSessionRuleIsNeverRemoved() async throws {
        let world = World()
        let request = try #require(await world.raise("api.example.com"))
        _ = try await world.access.answer(run: runID, id: request.id, answer: .session)
        guard case .addForRun(let rule)? = world.rules.all.first else {
            Issue.record("no rule")
            return
        }
        #expect(world.access.answers.removal(run: runID.rawValue, ruleId: rule.id) == nil)
        world.clock.advance(by: .seconds(601))
        #expect(world.rules.all == [.addForRun(rule)])
    }

    // MARK: Project

    @Test func projectWritesExactlyOneHost() async throws {
        let world = World()
        let first = try #require(await world.raise("api.example.com"))
        _ = try #require(await world.raise("other.example.com"))
        _ = try await world.access.answer(run: runID, id: first.id, answer: .project)
        let written = world.rules.all.compactMap { call -> ConfigRule? in
            if case .add(_, let rule) = call { return rule }
            return nil
        }
        #expect(written.count == 1)
        #expect(written.first?.host == "api.example.com")
        #expect(world.rules.all.count == 1)
        #expect(await world.access.open(run: runID).map(\.target) == ["other.example.com"])
    }

    // MARK: Raise, blocked requests and the run's state

    @Test(arguments: ["example.com", "api.example.com", "deep.api.example.com"])
    func aDenyListedHostRaisesNothing(host: String) async {
        let world = World(deny: ["example.com"])
        let raised = await world.access.raiseRefused(run: runID, host: host, port: 443)
        guard case .refused? = raised else {
            Issue.record("raised \(String(describing: raised))")
            return
        }
        #expect(await world.access.open(run: nil).isEmpty)
        #expect(world.events.all.isEmpty)
    }

    @Test func aWildcardDenyEntryRefusesNamesBelowItOnly() async {
        let world = World(deny: ["*.example.com"])
        #expect(await world.raise("api.example.com") == nil)
        #expect(await world.raise("example.com") != nil)
        #expect(await world.raise("badexample.com") != nil)
    }

    @Test func aBlockedModeOrARunThatIsNotRunningRaisesNothing() async {
        #expect(await World(mode: .blocked).raise("api.example.com") == nil)
        let stopped = World(running: false)
        #expect(
            await stopped.access.raiseRefused(run: runID, host: "api.example.com", port: 443) == nil
        )
        #expect(stopped.events.all.isEmpty)
    }

    @Test func anAnswerOnAStoppedRunAddsNoRule() async throws {
        let world = World(running: false)
        let answered = try await world.access.answer(run: runID, id: "x", answer: .once)
        #expect(answered == nil)
        #expect(world.rules.all.isEmpty)
    }

    @Test func theRunsEndExpiresItsOpenRequests() async throws {
        let world = World()
        _ = try #require(await world.raise("api.example.com"))
        await world.access.runEnded(runID)
        #expect(await world.access.open(run: nil).isEmpty)
        #expect(world.steps == ["raised", "expired"])
    }

    // MARK:: the gate in front of the gateway's refusals

    /// Security negative test: a flood of short connections to refused names starts at most
    /// `maxRaisedPerWindow` tasks and reads per run and window, and the same name only once.
    @Test func aFloodOfRefusalsIsGatedBeforeAnyTaskOrRead() async {
        let world = World()
        var passed = 0
        for index in 0..<2_000 {
            if world.access.offerRefused(run: runID, host: "x\(index).example.com", port: 443) {
                passed += 1
            }
            if world.access.offerRefused(run: runID, host: "same.example.com", port: 443) {
                passed += 1
            }
        }
        #expect(passed == AccessRequests.maxRaisedPerWindow)
        while world.reads.all.count < passed || !world.steps.contains("dropped") {
            await Task.yield()
        }
        #expect(world.reads.all.count == passed)
        #expect(world.steps.filter { $0 == "dropped" }.count == 1)
        // The window slides: a minute later a new name passes again, an ended run never.
        world.clock.advance(by: AccessRequests.raiseWindow)
        #expect(world.access.offerRefused(run: runID, host: "new.example.com", port: 443))
        await world.access.runEnded(runID)
        world.clock.advance(by: AccessRequests.raiseWindow)
        #expect(!world.access.offerRefused(run: runID, host: "later.example.com", port: 443))
    }

    // MARK:: the agent's answer follows the rule

    /// Security negative test: the agent's waiter is still waiting while the rule is added.
    @Test func theAgentLearnsAllowedOnlyAfterTheRuleIsAdded() async throws {
        let world = World()
        let access = world.access
        let task = Task {
            await access.askForAgent(run: runID, AgentAccessRequestTests.asked("api.example.com"))
        }
        while !world.isAsking { await Task.yield() }
        let request = try #require(await access.open(run: runID).first)
        while !access.book.hasWaiter(run: runID.rawValue, id: request.id) { await Task.yield() }
        let waitingDuringAdd = Collected<Bool>()
        world.rules.onAdd.withLock {
            $0 = {
                waitingDuringAdd.append(access.book.hasWaiter(run: runID.rawValue, id: request.id))
            }
        }
        _ = try await access.answer(run: runID, id: request.id, answer: .session)
        #expect(waitingDuringAdd.all == [true])
        #expect(await task.value == true)
    }

    /// Security negative test: a rule that could not be added answers the agent `denied` and
    /// writes the event of a deny.
    @Test func aFailedRuleGivesTheAgentDenyAndAnEvent() async throws {
        let world = World()
        world.rules.failAdds.withLock { $0 = true }
        let access = world.access
        let task = Task {
            await access.askForAgent(run: runID, AgentAccessRequestTests.asked("api.example.com"))
        }
        while !world.isAsking { await Task.yield() }
        let request = try #require(await access.open(run: runID).first)
        await #expect(throws: AviaryError.self) {
            _ = try await access.answer(run: runID, id: request.id, answer: .session)
        }
        #expect(await task.value == false)
        #expect(world.steps == ["raised", "answered:deny"])
        #expect(await access.open(run: runID).isEmpty)
    }

    /// Security negative test: an answer that adds nothing (a folder today) is a deny.
    @Test func aFolderAnswerThatAddsNothingIsDenied() async throws {
        let world = World()
        let access = world.access
        let task = Task {
            await access.askForAgent(
                run: runID, AgentAccessRequestTests.asked("/Users/test/src", kind: .folder))
        }
        while !world.isAsking { await Task.yield() }
        let request = try #require(await access.open(run: runID).first)
        await #expect(throws: AviaryError.self) {
            _ = try await access.answer(run: runID, id: request.id, answer: .session)
        }
        #expect(await task.value == false)
        #expect(world.rules.all.isEmpty)
        #expect(world.steps == ["raised", "answered:deny"])
    }

    /// A refusal recorded before the rule reached the gateway, and the agent asking again,
    /// raise no second dialog right after `allowed`.
    @Test func aRetryRightAfterAllowedRaisesNoSecondDialog() async throws {
        let world = World()
        let request = try #require(await world.raise("api.example.com", port: 443))
        _ = try await world.access.answer(run: runID, id: request.id, answer: .session)
        #expect(await world.raise("api.example.com", port: 443) == nil)
        #expect(await world.raise("api.example.com") == nil)
        let access = world.access
        let answered = Collected<Bool>()
        let ask = Task {
            let allowed = await access.askForAgent(
                run: runID, AgentAccessRequestTests.asked("api.example.com"))
            answered.append(allowed)
        }
        while answered.all.isEmpty, !world.isAsking { await Task.yield() }
        #expect(await access.open(run: runID).isEmpty)
        // A dialog that was raised anyway is ended, so the test fails instead of waiting.
        if answered.all.isEmpty { await access.runEnded(runID) }
        await ask.value
        #expect(answered.all == [true])
        #expect(world.rules.all.count == 1)
        #expect(world.steps == ["raised", "answered:session"])
    }

    // MARK:: the removal of a once rule

    @Test func aOnceRemovalThatFailsIsTriedAgain() async throws {
        let world = World()
        world.rules.failRemovals.withLock { $0 = 1 }
        let request = try #require(await world.raise("api.example.com"))
        _ = try await world.access.answer(run: runID, id: request.id, answer: .once)
        guard case .addForRun(let rule)? = world.rules.all.first else {
            Issue.record("no rule")
            return
        }
        let removal = try #require(
            world.access.answers.removal(run: runID.rawValue, ruleId: rule.id))
        await world.clock.waitForSleeper(of: AccessRule.onceLimit)
        world.clock.advance(by: AccessRule.onceLimit)
        // Without a retry the removal ends here; with one, it sleeps until the next try.
        let ended = Collected<Bool>()
        Task {
            await removal.value
            ended.append(true)
        }
        while !world.clock.sleeps(for: AccessRule.removeRetryDelay), ended.all.isEmpty {
            await Task.yield()
        }
        #expect(world.clock.sleeping == 1)
        #expect(world.rules.all == [.addForRun(rule)])
        world.clock.advance(by: AccessRule.removeRetryDelay)
        await removal.value
        #expect(world.rules.all == [.addForRun(rule), .remove(rule.id)])
    }

    @Test func anAnswerAppliedAfterTheRunsEndSchedulesNoRemoval() async throws {
        let world = World()
        let request = try #require(await world.raise("api.example.com"))
        world.access.answers.runEnded(runID.rawValue)
        _ = try await world.access.answer(run: runID, id: request.id, answer: .once)
        guard case .addForRun(let rule)? = world.rules.all.first else {
            Issue.record("no rule")
            return
        }
        #expect(world.access.answers.removal(run: runID.rawValue, ruleId: rule.id) == nil)
        world.clock.advance(by: .seconds(601))
        #expect(world.rules.all == [.addForRun(rule)])
    }

    @Test func overTheBoundOneDropEventIsWritten() async {
        let world = World()
        for index in 0..<(AccessRequests.maxOpenPerRun + 5) {
            _ = await world.raise("h\(index).example.com")
        }
        #expect(world.steps.filter { $0 == "dropped" }.count == 1)
        #expect(world.steps.filter { $0 == "raised" }.count == AccessRequests.maxOpenPerRun)
    }

    // MARK: The record sink: which records raise

    private final class SinkFixture: Sendable {
        let home: URL
        let database: AviaryDatabase
        let sink: RecordSink
        let calls = Collected<String>()

        init() throws {
            home = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-access-sink-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            database = try AviaryDatabase(folder: DataFolder.open(home: home))
            sink = RecordSink(database: database, log: { _ in })
            let calls = calls
            sink.setRefusedHost { run, host, port, plain in
                calls.append(
                    "\(run.rawValue == runID.rawValue)|\(host)|\(port.map(String.init) ?? "-")|\(plain)"
                )
            }
            sink.bind(vm: "vm-1", run: runID)
        }

        func remove() async {
            await sink.unbind(vm: "vm-1")
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }

        func send(_ helper: GatewayHelper, _ message: GatewayRecordMessage) {
            sink.receive(vm: "vm-1", record: GatewayRecord(helper: helper, message: message))
        }
    }

    private static func connection(
        _ id: UInt64, protocol networkProtocol: String, name: String = "api.example.com",
        port: Int = 443, status: String = "completed", reason: String = ""
    ) -> GatewayConnection {
        GatewayConnection(
            id: id, startTs: 1, endTs: 2, networkProtocol: networkProtocol, visibility: "blocked",
            name: name, address: "198.18.0.5", port: port, sni: "", alpn: "", bytesUp: 0,
            bytesDown: 0, packetsUp: 0, packetsDown: 0, status: status, ruleId: "",
            reason: reason)
    }

    private static func exchange(
        connection: UInt64, host: String = "api.example.com", decision: String = "blocked",
        reason: String = "no rule matches"
    ) -> GatewayExchange {
        GatewayExchange(
            id: 1, connectionId: connection, ts: 1, method: "GET", host: host, path: "/x",
            status: 403, bytesUp: 0, bytesDown: 0, durationMs: 1, ruleId: "",
            decision: decision, reason: reason)
    }

    @Test func aBlockedRequestRaisesWithThePortAndSchemeOfItsConnection() async throws {
        let f = try SinkFixture()
        f.send(.proxy, .exchange(Self.exchange(connection: 5)))
        #expect(f.calls.all.isEmpty)
        f.send(.proxy, .connection(Self.connection(5, protocol: "https")))
        f.send(.proxy, .exchange(Self.exchange(connection: 6, host: "plain.example.com")))
        f.send(.proxy, .connection(Self.connection(6, protocol: "http", port: 80)))
        await f.remove()
        #expect(
            f.calls.all == ["true|api.example.com|443|false", "true|plain.example.com|80|true"])
    }

    @Test func aRefusedNameRaisesWithoutAPort() async throws {
        let f = try SinkFixture()
        f.send(
            .netstack,
            .connection(
                Self.connection(
                    1, protocol: "dns", port: 53, status: "refused",
                    reason: "name refused by the host rules")))
        await f.remove()
        #expect(f.calls.all == ["true|api.example.com|-|false"])
    }

    /// An SSH stream refused for the missing rule asks for port 22, and the
    /// rule of the answer has that port and no limit.
    @Test func aRefusedSSHStreamRaisesPort22() async throws {
        #expect(RecordSink.sshNoRuleReason == "ssh refused: no rule matches")
        let f = try SinkFixture()
        f.send(
            .proxy,
            .connection(
                Self.connection(
                    1, protocol: "ssh", name: "git.example.com", port: 22, status: "blocked",
                    reason: "ssh refused: no rule matches")))
        await f.remove()
        #expect(f.calls.all == ["true|git.example.com|22|false"])

        let request = AccessRequest(
            id: "r", runId: "run", kind: .host, target: "git.example.com", port: 22,
            source: .gateway, raisedAt: 1)
        let rule = try AccessRule.rule(for: request, id: "access-1").gateway
        #expect(rule.port == 22 && rule.methods.isEmpty && rule.paths.isEmpty)
        #expect(rule.networkProtocol == "http" && !rule.websocket)
        #expect(rule.maxRequestBytes == GatewayRule.defaultMaxRequestBytes)
        // The bytes `gateway/internal/proxy` decodes in its test of this rule.
        let frame = String(
            decoding: try GatewayWire.frame(.allowRule(rule)).bytes.dropFirst(4), as: UTF8.self)
        #expect(
            frame.contains(
                #""rule":{"id":"access-1","protocol":"http","host":"git.example.com","port":22,"#
                    + #""maxRequestBytes":1048576}"#), "\(frame)")
    }

    /// Security negative test: no other refused SSH stream asks.
    @Test func otherRefusedSSHStreamsRaiseNothing() async throws {
        let f = try SinkFixture()
        let reason = "ssh refused: no rule matches"
        for (helper, status, port, name, why) in [
            (GatewayHelper.proxy, "blocked", 22, "a.example", "ssh refused: the mode is blocked"),
            (.proxy, "blocked", 22, "b.example", "ssh refused: always-blocked by run.network.deny"),
            (.proxy, "reset", 22, "c.example", reason),
            (.proxy, "blocked", 23, "d.example", reason),
            (.proxy, "blocked", 22, "", reason),
            (.injector, "blocked", 22, "e.example", reason),
            (.netstack, "blocked", 22, "f.example", reason),
        ] {
            f.send(
                helper,
                .connection(
                    Self.connection(
                        1, protocol: "ssh", name: name, port: port, status: status, reason: why)))
        }
        await f.remove()
        #expect(f.calls.all == [])
    }

    /// Security negative test: no other record raises a request.
    @Test func recordsOfOtherReasonsRaiseNothing() async throws {
        let f = try SinkFixture()
        // A request blocked for another reason, and an allowed one.
        f.send(
            .proxy,
            .exchange(Self.exchange(connection: 1, reason: "always-blocked by run.network.deny")))
        f.send(.proxy, .connection(Self.connection(1, protocol: "https")))
        f.send(.proxy, .exchange(Self.exchange(connection: 2, decision: "allowed", reason: "")))
        f.send(.proxy, .connection(Self.connection(2, protocol: "https")))
        // "no rule matches" from a helper other than the proxy.
        f.send(.injector, .exchange(Self.exchange(connection: 3)))
        f.send(.injector, .connection(Self.connection(3, protocol: "https")))
        // A refused name for another reason, a name refused by the proxy's helper, an empty name.
        f.send(
            .netstack,
            .connection(
                Self.connection(
                    4, protocol: "dns", status: "refused", reason: "blocked by the network mode")))
        f.send(
            .proxy,
            .connection(
                Self.connection(
                    5, protocol: "dns", status: "refused",
                    reason: "name refused by the host rules")))
        f.send(
            .netstack,
            .connection(
                Self.connection(
                    6, protocol: "dns", name: "", status: "refused",
                    reason: "name refused by the host rules")))
        // A blocked TCP stream with the same reason text is not a DNS refusal.
        f.send(
            .netstack,
            .connection(
                Self.connection(
                    7, protocol: "tcp", status: "refused", reason: "name refused by the host rules"
                )))
        await f.remove()
        #expect(f.calls.all.isEmpty)
    }

    @Test func anUnboundVMRaisesNothing() async throws {
        let f = try SinkFixture()
        await f.sink.unbind(vm: "vm-1")
        f.send(.proxy, .exchange(Self.exchange(connection: 5)))
        f.send(.proxy, .connection(Self.connection(5, protocol: "https")))
        await f.remove()
        #expect(f.calls.all.isEmpty)
    }
}

/// The agent's own request (`accessRequest` from the guest) through the
/// live book. The answer the guest gets is true only for once, session and project.
@Suite struct AgentAccessRequestTests {
    static func asked(
        _ target: String, kind: AccessRequestKind = .host, port: Int = 0,
        reason: String = "need the docs"
    ) -> GuestAccessRequest {
        GuestAccessRequest(id: "guest-1", kind: kind, target: target, port: port, reason: reason)
    }

    /// Starts the ask, waits until the book holds it open, and returns the task and request.
    private func open(_ world: World, _ asked: GuestAccessRequest) async throws
        -> (Task<Bool, Never>, AccessRequest)
    {
        let access = world.access
        let task = Task { await access.askForAgent(run: runID, asked) }
        while !world.isAsking { await Task.yield() }
        let request = try #require(await access.open(run: runID).first)
        return (task, request)
    }

    @Test(arguments: [AccessAnswer.once, .session, .project])
    func anAgentRequestIsAllowedAfterTheAnswer(_ answer: AccessAnswer) async throws {
        let world = World()
        let (task, request) = try await open(world, Self.asked("API.example.com", port: 8443))
        #expect(request.source == .agent)
        #expect(request.target == "api.example.com" && request.port == 8443)
        #expect(request.reason == "need the docs")
        // The book's id is made by the host, never the guest's.
        #expect(request.id != "guest-1")
        _ = try await world.access.answer(run: runID, id: request.id, answer: answer)
        #expect(await task.value == true)
        #expect(world.steps == ["raised", "answered:\(answer.rawValue)"])
    }

    @Test func theReasonIsCleaned() async throws {
        let world = World()
        let (task, request) = try await open(world, Self.asked("a.example.com", reason: "  x  "))
        #expect(request.reason == AccessRequest.cleanReason("  x  "))
        _ = try await world.access.answer(run: runID, id: request.id, answer: .deny)
        _ = await task.value
    }

    // MARK: Negative tests

    /// Security negative test: a deny answers false and adds no rule.
    @Test func anAgentRequestIsDeniedAfterDeny() async throws {
        let world = World()
        let (task, request) = try await open(world, Self.asked("api.example.com"))
        _ = try await world.access.answer(run: runID, id: request.id, answer: .deny)
        #expect(await task.value == false)
        #expect(world.rules.all.isEmpty)
        // The target is not asked again in this run.
        #expect(await world.access.askForAgent(run: runID, Self.asked("api.example.com")) == false)
        #expect(await world.access.open(run: runID).isEmpty)
    }

    /// Security negative test: no answer in 120 seconds on the clock is a deny.
    @Test func anAgentRequestIsDeniedOnExpiry() async throws {
        let world = World()
        let (task, _) = try await open(world, Self.asked("api.example.com"))
        await world.clock.waitForSleeper(of: AccessRequests.answerLimit)
        world.clock.advance(by: .seconds(119))
        await Task.yield()
        #expect(await world.access.open(run: runID).count == 1)
        world.clock.advance(by: .seconds(1))
        #expect(await task.value == false)
        #expect(world.rules.all.isEmpty)
        while !world.steps.contains("expired") { await Task.yield() }
    }

    /// Security negative test: a deny-listed host is answered false at once, never shown.
    @Test(arguments: ["example.com", "api.example.com"])
    func aDenyListedHostIsDeniedWithoutADialog(host: String) async {
        let world = World(deny: ["example.com"])
        #expect(await world.access.askForAgent(run: runID, Self.asked(host)) == false)
        #expect(await world.access.open(run: runID).isEmpty)
        #expect(world.steps.isEmpty)
    }

    /// Security negative test: a target that is not one plain host, the reserved name, a
    /// forbidden folder, the blocked mode and a run that is not Running are all denied unasked.
    @Test func whatMayNeverBeAskedIsDeniedUnasked() async {
        for (world, asked) in [
            (World(), Self.asked("*.example.com")),
            (World(), Self.asked("example.com/path")),
            (World(), Self.asked("mac.aviary.internal")),
            (World(), Self.asked("/Users/test/.aviary", kind: .folder)),
            (World(mode: .blocked), Self.asked("api.example.com")),
            (World(running: false), Self.asked("api.example.com")),
        ] {
            #expect(await world.access.askForAgent(run: runID, asked) == false, "\(asked.target)")
            #expect(await world.access.open(run: runID).isEmpty)
            #expect(world.steps.isEmpty)
        }
    }
}

/// Root in the run's VM on request, through the agent's `sudo` front.
@Suite struct RootAccessRequestTests {
    static let root = GuestAccessRequest(
        id: "guest-r", kind: .root, target: "root", port: 0, reason: "apt-get install -y jq")

    private func open(_ world: World, _ asked: GuestAccessRequest = root) async throws
        -> (Task<AccessAnswer, Never>, AccessRequest)
    {
        let access = world.access
        let task = Task { await access.answerForAgent(run: runID, asked) }
        while !world.isAsking { await Task.yield() }
        let request = try #require(await access.open(run: runID).first)
        return (task, request)
    }

    /// Once and session tell the agent allowed with their own answer and add no gateway rule.
    @Test(arguments: [AccessAnswer.once, .session])
    func aRootAnswerAddsNoRule(_ answer: AccessAnswer) async throws {
        let world = World()
        let (task, request) = try await open(world)
        #expect(request.kind == .root && request.target == "root")
        #expect(request.reason == "apt-get install -y jq")
        _ = try await world.access.answer(run: runID, id: request.id, answer: answer)
        #expect(await task.value == answer)
        #expect(world.rules.all.isEmpty)
        #expect(world.steps == ["raised", "answered:\(answer.rawValue)"])
    }

    /// The guest's full root flag reaches the open request, so the
    /// dialog can warn; a plain command has none.
    @Test func theFullRootFlagReachesTheRequest() async throws {
        let world = World()
        var asked = Self.root
        asked.reason = "/usr/bin/bash build.sh"
        asked.fullRoot = true
        let (task, request) = try await open(world, asked)
        #expect(request.givesFullRoot)
        _ = try await world.access.answer(run: runID, id: request.id, answer: .deny)
        #expect(await task.value == .deny)
        let other = World()
        let (plainTask, plain) = try await open(other)
        #expect(plain.fullRoot == nil)
        _ = try await other.access.answer(run: runID, id: plain.id, answer: .deny)
        #expect(await plainTask.value == .deny)
    }

    /// Security negative test: a cut root command can't be answered once; the
    /// request stays open for a valid answer.
    @Test func onceIsRefusedForACutCommand() async throws {
        let world = World()
        var asked = Self.root
        asked.reason = "/bin/echo " + String(repeating: "x", count: 480) + AccessRequest.cutMark
        let (task, request) = try await open(world, asked)
        #expect(request.reasonIsCut)
        await #expect(throws: AviaryError.self) {
            _ = try await world.access.answer(run: runID, id: request.id, answer: .once)
        }
        #expect(await world.access.open(run: runID).map(\.id) == [request.id])
        _ = try await world.access.answer(run: runID, id: request.id, answer: .deny)
        #expect(await task.value == .deny)
    }

    /// Security negative test: `project` is refused for root, adds nothing, and the request
    /// stays open for a valid answer.
    @Test func projectIsRefusedForRoot() async throws {
        let world = World()
        let (task, request) = try await open(world)
        await #expect(throws: AviaryError.self) {
            _ = try await world.access.answer(run: runID, id: request.id, answer: .project)
        }
        #expect(world.rules.all.isEmpty)
        #expect(await world.access.open(run: runID).map(\.id) == [request.id])
        #expect(world.steps == ["raised"])
        _ = try await world.access.answer(run: runID, id: request.id, answer: .deny)
        #expect(await task.value == .deny)
    }

    /// Security negative test: the answers path itself refuses `project` for root too.
    @Test func theAnswersPathRefusesProjectForRoot() async throws {
        let world = World()
        let request = AccessRequest(
            id: "x", runId: runID.rawValue, kind: .root, target: "root",
            reason: "id", source: .agent, raisedAt: 0)
        await #expect(throws: AviaryError.self) {
            try await world.access.answers.apply(request, .project, run: liveRun())
        }
        #expect(world.rules.all.isEmpty)
    }

    /// A session answer gives root for the rest of the run: the next root request is answered
    /// session at once, with no dialog, and still writes an `answered` event.
    @Test func aSessionGrantAnswersLaterRootRequestsWithoutADialog() async throws {
        let world = World()
        let (task, request) = try await open(world)
        _ = try await world.access.answer(run: runID, id: request.id, answer: .session)
        #expect(await task.value == .session)
        var later = Self.root
        later.id = "guest-r2"
        later.reason = "systemctl restart nginx"
        #expect(await world.access.answerForAgent(run: runID, later) == .session)
        #expect(await world.access.open(run: runID).isEmpty)
        #expect(world.steps == ["raised", "answered:session", "answered:session"])
        #expect(world.rules.all.isEmpty)
    }

    /// Security negative test: after a deny, root is denied at once for the rest of the run.
    @Test func aDeniedRootIsRemembered() async throws {
        let world = World()
        let (task, request) = try await open(world)
        _ = try await world.access.answer(run: runID, id: request.id, answer: .deny)
        #expect(await task.value == .deny)
        #expect(await world.access.answerForAgent(run: runID, Self.root) == .deny)
        #expect(await world.access.open(run: runID).isEmpty)
        #expect(world.steps == ["raised", "answered:deny"])
    }

    /// Root is askable in a run whose network is blocked.
    @Test func rootIsAskableWhenTheNetworkIsBlocked() async throws {
        let world = World(mode: .blocked)
        let (task, request) = try await open(world)
        _ = try await world.access.answer(run: runID, id: request.id, answer: .once)
        #expect(await task.value == .once)
    }
}

/// A protected path of a Direct mount run, on request.
@Suite struct PathAccessRequestTests {
    static let ask = GuestAccessRequest(
        id: "guest-p", kind: .path, target: ".envrc", port: 0, reason: "set a variable")

    private func open(_ world: World, _ asked: GuestAccessRequest = ask) async throws
        -> (Task<AccessAnswer, Never>, AccessRequest)
    {
        let access = world.access
        let task = Task { await access.answerForAgent(run: runID, asked) }
        while !world.isAsking { await Task.yield() }
        let request = try #require(await access.open(run: runID).first)
        return (task, request)
    }

    /// Seen in a real run: the list without a run id must show a path request too.
    @Test func aPathRequestIsListedWithoutARunId() async throws {
        let world = World(direct: true)
        var asked = Self.ask
        asked.target = ".vscode/tasks.json"
        let (task, request) = try await open(world, asked)
        let all = await world.access.open(run: nil)
        #expect(all.map(\.id) == [request.id])
        let data = try XPCEnvelope.encode(all)
        let back = try XPCEnvelope.decode([AccessRequest].self, from: data)
        #expect(back.first?.kind == .path && back.first?.target == ".vscode")
        _ = try await world.access.answer(run: runID, id: request.id, answer: .deny)
        #expect(await task.value == .deny)
    }

    @Test func aPathRequestFromAnIsolatedRunIsDeniedUnasked() async {
        let world = World()
        #expect(await world.access.answerForAgent(run: runID, Self.ask) == .deny)
        #expect(await world.access.open(run: runID).isEmpty)
    }

    @Test(arguments: ["src/main.swift", "../.envrc", "/etc/passwd"])
    func aTargetThatIsNotProtectedOrNotValidIsDeniedUnasked(_ target: String) async {
        let world = World(direct: true)
        var asked = Self.ask
        asked.target = target
        #expect(await world.access.answerForAgent(run: runID, asked) == .deny)
        #expect(await world.access.open(run: runID).isEmpty)
    }

    @Test func aSessionAnswerReachesTheAgentAndKeepsNothing() async throws {
        let world = World(direct: true)
        let (task, request) = try await open(world)
        #expect(request.kind == .path && request.target == ".envrc")
        _ = try await world.access.answer(run: runID, id: request.id, answer: .session)
        #expect(await task.value == .session)
        #expect(world.rules.all.isEmpty)
        #expect(world.paths.allowed(project: "web-app-91c2e0").isEmpty)
        #expect(world.steps == ["raised", "answered:session"])
    }

    @Test func aProjectAnswerStoresThePathForTheProject() async throws {
        let world = World(direct: true)
        let (task, request) = try await open(world)
        _ = try await world.access.answer(run: runID, id: request.id, answer: .project)
        #expect(await task.value == .project)
        #expect(world.paths.allowed(project: "web-app-91c2e0") == [".envrc"])
        #expect(world.rules.all.isEmpty)
        #expect(world.steps == ["raised", "answered:project"])
    }

    @Test func aDenyKeepsNothingAndIsRemembered() async throws {
        let world = World(direct: true)
        let (task, request) = try await open(world)
        _ = try await world.access.answer(run: runID, id: request.id, answer: .deny)
        #expect(await task.value == .deny)
        #expect(world.paths.allowed(project: "web-app-91c2e0").isEmpty)
        #expect(await world.access.answerForAgent(run: runID, Self.ask) == .deny)
    }

    @Test func onceIsNotOfferedForAPath() async throws {
        let world = World(direct: true)
        let (task, request) = try await open(world)
        await #expect(throws: AviaryError.self) {
            _ = try await world.access.answer(run: runID, id: request.id, answer: .once)
        }
        _ = try await world.access.answer(run: runID, id: request.id, answer: .deny)
        #expect(await task.value == .deny)
    }

    /// The fixed paths can never be stored, and a stored list never hides them.
    @Test func aFixedPathIsNeverStored() {
        let world = World(direct: true)
        for fixed in ProjectAllowedPaths.fixedPaths {
            #expect(throws: AviaryError.self) {
                try world.paths.allow(path: fixed, project: "web-app-91c2e0")
            }
        }
        #expect(world.paths.allowed(project: "web-app-91c2e0").isEmpty)
    }
}

/// The Desktop run asks to change files in an absolute folder.
@Suite struct DesktopFolderAccessTests {
    static let roots = ["/Users/test/Sites", "/Users/test/Notes"]
    static let folder = "/Users/test/Sites/app"
    static let ask = GuestAccessRequest(
        id: "guest-d", kind: .path, target: folder, port: 0,
        reason: "Claude Desktop wants to change files in \(folder)")

    private func open(_ world: World, _ asked: GuestAccessRequest = ask) async throws
        -> (Task<AccessAnswer, Never>, AccessRequest)
    {
        let access = world.access
        let task = Task { await access.answerForAgent(run: runID, asked) }
        while !world.isAsking { await Task.yield() }
        let request = try #require(await access.open(run: runID).first)
        return (task, request)
    }

    @Test func theRequestOffersDenySessionAndAlways() async throws {
        let world = World(desktopRoots: Self.roots)
        let (task, request) = try await open(world)
        #expect(request.kind == .path && request.target == Self.folder)
        #expect(request.answers == [.deny, .session, .project])
        _ = try await world.access.answer(run: runID, id: request.id, answer: .deny)
        #expect(await task.value == .deny)
    }

    @Test func denyKeepsNothing() async throws {
        let world = World(desktopRoots: Self.roots)
        let (task, request) = try await open(world)
        _ = try await world.access.answer(run: runID, id: request.id, answer: .deny)
        #expect(await task.value == .deny)
        #expect(world.always.all.isEmpty)
        #expect(world.steps == ["raised", "answered:deny"])
        // Asked again in the same run: remembered as denied.
        #expect(await world.access.answerForAgent(run: runID, Self.ask) == .deny)
    }

    @Test func thisSessionKeepsNothing() async throws {
        let world = World(desktopRoots: Self.roots)
        let (task, request) = try await open(world)
        _ = try await world.access.answer(run: runID, id: request.id, answer: .session)
        #expect(await task.value == .session)
        #expect(world.always.all.isEmpty)
        #expect(world.paths.allowed(project: "web-app-91c2e0").isEmpty)
        #expect(world.rules.all.isEmpty)
    }

    /// The third button stores the folder for Desktop, not in the per-project list of allowed paths.
    @Test func alwaysKeepsTheFolderForTheDesktopRun() async throws {
        let world = World(desktopRoots: Self.roots)
        let (task, request) = try await open(world)
        _ = try await world.access.answer(run: runID, id: request.id, answer: .project)
        #expect(await task.value == .project)
        #expect(world.always.all == [Self.folder])
        #expect(world.paths.allowed(project: "web-app-91c2e0").isEmpty)
        #expect(world.rules.all.isEmpty)
        #expect(world.steps == ["raised", "answered:project"])
    }

    @Test func onceIsNotOffered() async throws {
        let world = World(desktopRoots: Self.roots)
        let (task, request) = try await open(world)
        await #expect(throws: AviaryError.self) {
            _ = try await world.access.answer(run: runID, id: request.id, answer: .once)
        }
        _ = try await world.access.answer(run: runID, id: request.id, answer: .deny)
        #expect(await task.value == .deny)
    }

    /// Negative: a folder outside the roots never reaches the person.
    @Test(arguments: [
        "/etc", "/Users/test", "/Users/test/Sitesx/a", "/Users/test/Sites/../Other", "/",
    ])
    func aFolderOutsideTheRootsIsDeniedUnasked(_ target: String) async {
        let world = World(desktopRoots: Self.roots)
        var asked = Self.ask
        asked.target = target
        #expect(await world.access.answerForAgent(run: runID, asked) == .deny)
        #expect(await world.access.open(run: runID).isEmpty)
        #expect(world.always.all.isEmpty)
        #expect(world.lines.all.contains { $0.contains("access refused: path from agent") })
    }

    /// Negative: a run that is not the Desktop run may not ask for an absolute folder, even a
    /// Direct mount run.
    @Test func aRunThatIsNotTheDesktopRunIsDeniedUnasked() async {
        for world in [World(direct: true), World()] {
            #expect(await world.access.answerForAgent(run: runID, Self.ask) == .deny)
            #expect(await world.access.open(run: runID).isEmpty)
            #expect(world.always.all.isEmpty)
        }
    }

    /// A failed Always (the list is full, the folder is gone) is an error to the person and a
    /// deny to the guest; nothing is kept.
    @Test func aFailedAlwaysDeniesTheGuest() async throws {
        let world = World(desktopRoots: Self.roots, alwaysFails: true)
        let (task, request) = try await open(world)
        await #expect(throws: AviaryError.self) {
            _ = try await world.access.answer(run: runID, id: request.id, answer: .project)
        }
        #expect(await task.value == .deny)
        #expect(world.always.all.isEmpty)
    }
}

/// The run's policy narrows the kinds and the answers of its access
/// requests. A kind left out is denied at once with an event that names the policy; an answer
/// left out is not offered and is refused if sent. `deny` is always offered.
@Suite struct AccessPolicyTests {
    /// Security negative test: a kind the policy leaves out is denied at once, nothing is
    /// opened, and the event names the policy.
    @Test func aKindOffIsDeniedAtOnceWithAnEventNamingThePolicy() async throws {
        let policy = try featurePolicy("allow:\n  access.kinds: [folder]\n")
        let world = World(policy: policy)
        let raised = await world.access.raiseRefused(run: runID, host: "api.example.com", port: nil)
        guard case .refused(let why)? = raised else {
            Issue.record("the host request was not refused: \(String(describing: raised))")
            return
        }
        #expect(why.contains("acme") && why.contains("version 7"))
        #expect(await world.access.open(run: runID).isEmpty)
        let records = world.events.all.compactMap { AccessRequestEvent(event: $0) }
        #expect(records.map(\.step) == [.answered])
        #expect(records.first?.answer == .deny)
        #expect(records.first?.policy?.contains("acme") == true)
        #expect(world.rules.all.isEmpty)
    }

    /// The agent's own request of a kind that is off is refused without a dialog. (Raised, not
    /// asked through `answerForAgent`: without the check that call would wait for an answer.)
    @Test func theAgentsRequestOfAKindOffIsDenied() async throws {
        let policy = try featurePolicy("force:\n  access:\n    kinds: [host]\n")
        let world = World(
            policy: policy, accessLists: .object(["kinds": .array([.string("host")])]))
        let request = AccessRequest(
            id: "g1", runId: runID.rawValue, kind: .root, target: "root",
            reason: "apt-get install jq", source: .agent, raisedAt: 0)
        guard case .refused? = await world.access.raise(request) else {
            Issue.record("the root request was not refused")
            return
        }
        #expect(await world.access.open(run: runID).isEmpty)
        #expect(world.steps == ["answered:deny"])
    }

    /// Security negative test: an answer the policy leaves out is not offered and is refused if
    /// sent; the request stays open and nothing is added. `deny` still works.
    @Test func anAnswerOffIsNotOfferedAndIsRefused() async throws {
        let policy = try featurePolicy("allow:\n  access.answers: [once]\n")
        let world = World(policy: policy)
        let request = try #require(await world.raise("api.example.com"))
        #expect(request.answers == [.deny, .once])
        for answer in [AccessAnswer.session, .project] {
            await #expect(throws: AviaryError.self) {
                try await world.access.answer(run: runID, id: request.id, answer: answer)
            }
        }
        #expect(world.rules.all.isEmpty)
        #expect(await world.access.open(run: runID).map(\.id) == [request.id])
        _ = try await world.access.answer(run: runID, id: request.id, answer: .deny)
        #expect(world.steps == ["raised", "answered:deny"])
    }

    /// Security negative test: a loop of refused requests writes one
    /// event per kind and target per raise window, and at most `maxRaisedPerWindow` per run, so
    /// the run log cannot grow without bound.
    @Test func policyRefusalsWriteABoundedNumberOfEvents() async throws {
        let policy = try featurePolicy("allow:\n  access.kinds: [folder]\n")
        let world = World(policy: policy)
        for _ in 0..<50 { _ = await world.raise("api.example.com") }
        #expect(world.steps == ["answered:deny"])
        for index in 0..<100 { _ = await world.raise("h\(index).example.com") }
        #expect(world.steps.count == AccessRequests.maxRaisedPerWindow)
        world.clock.advance(by: AccessRequests.raiseWindow)
        for _ in 0..<5 { _ = await world.raise("api.example.com") }
        #expect(world.steps.count == AccessRequests.maxRaisedPerWindow + 1)
    }

    /// Security negative test: the person's own `access.kinds` and
    /// `access.answers` in the run's configuration narrow its requests with no policy at all.
    @Test func thePersonsOwnAccessListsNarrowTheRun() async throws {
        let kinds = World(accessLists: .object(["kinds": .array([.string("folder")])]))
        let raised = await kinds.access.raiseRefused(run: runID, host: "api.example.com", port: nil)
        guard case .refused(let why)? = raised else {
            Issue.record("the host request was not refused: \(String(describing: raised))")
            return
        }
        #expect(why.contains("access.kinds"))
        #expect(await kinds.access.open(run: runID).isEmpty)
        #expect(kinds.steps == ["answered:deny"])

        let answers = World(accessLists: .object(["answers": .array([.string("once")])]))
        let request = try #require(await answers.raise("api.example.com"))
        #expect(request.answers == [.deny, .once])
        await #expect(throws: AviaryError.self) {
            try await answers.access.answer(run: runID, id: request.id, answer: .session)
        }
        #expect(answers.rules.all.isEmpty)
    }

    /// The apply step refuses an answer the request does not offer, whatever its kind.
    @Test func theApplyStepRefusesAnAnswerNotOffered() async throws {
        var request = AccessRequest(
            id: "r1", runId: runID.rawValue, kind: .host, target: "api.example.com",
            source: .agent, raisedAt: 0)
        request.policyAnswers = [.once]
        let world = World()
        await #expect(throws: AviaryError.self) {
            try await world.access.answers.apply(request, .project, run: liveRun())
        }
        #expect(world.rules.all.isEmpty)
    }

    /// With no policy every kind is raised and every answer offered, as before.
    @Test func withNoPolicyEveryKindAndAnswerIsAsBefore() async throws {
        let world = World()
        let request = try #require(await world.raise("api.example.com"))
        #expect(request.answers == [.deny, .once, .session, .project])
        #expect(request.policyAnswers == nil)
    }
}

/// In a run with nobody there every request is denied at once.
@Suite struct NobodyAccessRequestTests {
    private final class CountingOpener: AppOpening, Sendable {
        let count = Mutex(0)
        func openInBackground(appAt url: URL) { count.withLock { $0 += 1 } }
    }

    private static func waker(_ opener: CountingOpener) -> AppWaker {
        AppWaker(
            appContents: URL(fileURLWithPath: "/Applications/Test.app/Contents"), opener: opener,
            clock: FakeClock())
    }

    private static func asked(_ kind: AccessRequestKind) -> GuestAccessRequest {
        switch kind {
        case .host:
            GuestAccessRequest(id: "g", kind: kind, target: "a.example.com", port: 0, reason: "r")
        case .port:
            GuestAccessRequest(id: "g", kind: kind, target: "b.example.com", port: 22, reason: "r")
        case .folder:
            GuestAccessRequest(id: "g", kind: kind, target: "/Users/test/x", port: 0, reason: "r")
        case .path:
            GuestAccessRequest(id: "g", kind: kind, target: ".envrc", port: 0, reason: "r")
        case .root, .ssh, .key:
            GuestAccessRequest(id: "g", kind: kind, target: "root", port: 0, reason: "r")
        }
    }

    /// Asks for `kind` by the way its requests come. True when it was allowed.
    private static func ask(_ kind: AccessRequestKind, _ access: LiveAccessRequests) async -> Bool {
        if kind == .key {
            let question = GatewayKeyQuestion(
                ts: 1, id: 1, slot: "k", host: "a.example", method: "GET", path: "/")
            return await access.askKey(run: runID, label: "Key", question) != .deny
        }
        guard kind == .ssh else {
            return await access.answerForAgent(run: runID, asked(kind)) != .deny
        }
        let question = SSHSignQuestion(
            target: "me@example.com", reason: "github.com (SHA256:a)", fingerprint: "SHA256:a",
            host: "github.com")
        let verdict = await access.askSSH(run: runID, question)
        return verdict == .once || verdict == .session
    }

    /// Security negative test, one case per kind: denied with no answer and with the clock
    /// standing still, both rows written, nothing in the app's list, the app not opened.
    @Test(arguments: AccessRequestKind.allCases)
    func everyKindIsDeniedAtOnce(kind: AccessRequestKind) async throws {
        let opener = CountingOpener()
        let world = World(direct: true, nobody: true, waker: Self.waker(opener))
        #expect(!(await Self.ask(kind, world.access)))
        let records = world.events.all.compactMap { AccessRequestEvent(event: $0) }
        #expect(records.map(\.step) == [.raised, .answered])
        #expect(records.allSatisfy { $0.kind == kind })
        #expect(Set(records.map(\.requestId)).count == 1)
        #expect(records.map(\.answer) == [nil, .deny])
        #expect(records.map(\.reason) == [nil, "no-answerer"])
        #expect(world.events.all.last?.summary.contains("nobody can answer") == true)
        #expect(await world.access.open(run: runID).isEmpty)
        #expect(await world.access.open(run: nil).isEmpty)
        #expect(opener.count.withLock { $0 } == 0)
        #expect(world.rules.all.isEmpty)
        #expect(world.clock.sleeping == 0)
    }

    /// Security negative test: the same requests of a run with a terminal still wait, reach the
    /// list and the app, and take the person's answer.
    @Test(arguments: AccessRequestKind.allCases)
    func aRunWithATerminalStillAsks(kind: AccessRequestKind) async throws {
        let opener = CountingOpener()
        let world = World(direct: true, waker: Self.waker(opener))
        async let allowed = Self.ask(kind, world.access)
        while world.access.book.open(run: runID.rawValue).isEmpty { await Task.yield() }
        while world.events.all.isEmpty { await Task.yield() }
        let open = try #require(world.access.book.open(run: runID.rawValue).first)
        #expect(open.kind == kind)
        #expect(world.steps == ["raised"])
        // A folder can only be refused in this version, and a path takes no `once`.
        let answer: AccessAnswer =
            switch kind {
            case .folder: .deny
            case .path: .session
            case .host, .port, .root, .ssh, .key: .once
            }
        _ = try await world.access.answer(run: runID, id: open.id, answer: answer)
        #expect(await allowed == (answer != .deny))
        let records = world.events.all.compactMap { AccessRequestEvent(event: $0) }
        #expect(records.allSatisfy { $0.reason == nil })
        #expect(opener.count.withLock { $0 } == 1)
    }

    /// What the gateway refused is recorded and denied too, once per host.
    @Test func aRefusalOfTheGatewayIsDeniedOnce() async {
        let world = World(nobody: true)
        #expect(await world.raise("api.example.com") == nil)
        #expect(await world.raise("api.example.com") == nil)
        #expect(world.steps == ["raised", "answered:deny"])
    }

    /// A rule that refuses goes on refusing, with no request.
    @Test func aRefusingRuleStillRefuses() async {
        let world = World(deny: ["a.example.com"], nobody: true)
        #expect(!(await Self.ask(.host, world.access)))
        #expect(world.events.all.isEmpty)
        let blocked = World(mode: .blocked, nobody: true)
        #expect(!(await Self.ask(.host, blocked.access)))
        #expect(blocked.events.all.isEmpty)
    }
}
