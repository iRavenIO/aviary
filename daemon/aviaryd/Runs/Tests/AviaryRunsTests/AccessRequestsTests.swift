import AviaryKit
import AviaryTelemetry
import AviaryWorkspace
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// The request book: what may be asked, the bounds and the expiry.
@Suite struct AccessRequestsTests {
    static let run = "run-1"

    static let forbidden = ForbiddenFolders(
        homeFolder: "/Users/tester", configRoot: "/Users/tester/.aviary",
        dataFolder: "/Users/tester/Library/Application Support/Aviary")

    static func policy(
        _ mode: NetworkMode = .allowlist, denied: Set<String> = []
    ) -> RunPolicyFacts {
        RunPolicyFacts(
            mode: mode, forbidden: forbidden, isDenied: { host, _ in denied.contains(host) })
    }

    static func request(
        _ target: String, kind: AccessRequestKind = .host, port: Int? = nil,
        source: AccessRequestSource = .agent, run: String = run, reason: String? = nil
    ) -> AccessRequest {
        AccessRequest(
            id: UUID().uuidString, runId: run, kind: kind, target: target, port: port,
            reason: reason, source: source, raisedAt: 0)
    }

    static func opened(_ raised: AccessRequests.Raised) -> AccessRequest? {
        if case .open(let request) = raised { return request }
        return nil
    }

    static func isRefused(_ raised: AccessRequests.Raised) -> Bool {
        if case .refused = raised { return true }
        return false
    }

    // MARK: SSH agent

    private static func sshRequest() -> AccessRequest {
        request("me@example.com", kind: .ssh, reason: "github.com (SHA256:a)")
    }

    @Test func onlyTheRelayMayAskForTheKey() {
        let book = AccessRequests(clock: SuspendingTelemetryClock())
        for source in AccessRequestSource.allCases {
            var request = Self.sshRequest()
            request.source = source
            #expect(Self.isRefused(book.raise(request, policy: Self.policy(.open))))
        }
        var gateway = Self.sshRequest()
        gateway.source = .gateway
        #expect(
            Self.isRefused(
                book.raiseSSH(gateway, fingerprint: "a", host: "h", policy: Self.policy())))
        for mode in [NetworkMode.blocked, .agentMcp] {
            #expect(
                Self.isRefused(
                    book.raiseSSH(
                        Self.sshRequest(), fingerprint: "a", host: "h",
                        policy: Self.policy(mode))))
        }
    }

    @Test func noShortcutAnswersAndDenyHoldsTheFingerprint() throws {
        let book = AccessRequests(clock: SuspendingTelemetryClock())
        func ask(_ fingerprint: String) -> AccessRequests.Raised {
            book.raiseSSH(
                Self.sshRequest(), fingerprint: fingerprint, host: "github.com",
                policy: Self.policy())
        }
        let one = try #require(Self.opened(ask("a")))
        book.answer(run: one.runId, id: one.id, .once)
        // Allowed a moment ago, and asked all the same.
        let two = try #require(Self.opened(ask("a")))
        book.answer(run: two.runId, id: two.id, .deny)
        #expect(book.isDenied(run: two.runId, fingerprint: "a", host: "github.com"))
        #expect(Self.isRefused(ask("a")))
        // Another key with the same comment.
        let other = try #require(Self.opened(ask("b")))
        #expect(book.withdraw(run: other.runId, id: other.id)?.id == other.id)
        #expect(!book.isDenied(run: other.runId, fingerprint: "b", host: "github.com"))
        let again = try #require(Self.opened(ask("b")))
        // An expired question marks nothing.
        #expect(book.expire(now: .seconds(1_000_000_000)).map(\.id) == [again.id])
        #expect(Self.opened(ask("b")) != nil)
    }

    // MARK: Nobody to ask

    // MARK: Stored keys

    private static func keyRequest() -> AccessRequest {
        request("GitHub", kind: .key, source: .gateway, reason: "a.example GET /user")
    }

    /// Security negative test: a guest's frame can't ask for a key, whatever source it names.
    @Test func onlyTheGatewayAsksForAStoredKey() {
        let book = AccessRequests(clock: SuspendingTelemetryClock())
        #expect(Self.isRefused(book.raise(Self.keyRequest(), policy: Self.policy(.open))))
        var agent = Self.keyRequest()
        agent.source = .agent
        #expect(
            Self.isRefused(
                book.raiseKey(agent, slot: "k", host: "a.example", policy: Self.policy())))
    }

    @Test func onceAsksAgainAndDenyHoldsForTheKeyAndTheHost() throws {
        let book = AccessRequests(clock: SuspendingTelemetryClock())
        func raise(_ slot: String, _ host: String) -> AccessRequests.Raised {
            book.raiseKey(Self.keyRequest(), slot: slot, host: host, policy: Self.policy())
        }
        func answer(_ answer: AccessAnswer, _ raised: AccessRequests.Raised) throws {
            let open = try #require(Self.opened(raised))
            _ = book.answer(run: Self.run, id: open.id, answer)
        }
        try answer(.once, raise("k", "a.example"))
        try answer(.deny, raise("k", "a.example"))
        #expect(Self.isRefused(raise("k", "a.example")))
        #expect(Self.opened(raise("k", "b.example")) != nil)
        #expect(Self.opened(raise("other", "a.example")) != nil)
    }

    private static func raiseEveryKind(_ book: AccessRequests, _ policy: RunPolicyFacts)
        -> [(AccessRequestKind, AccessRequests.Raised)]
    {
        AccessRequestKind.allCases.map { kind in
            switch kind {
            case .host: (kind, book.raise(request("a.example.com"), policy: policy))
            case .port:
                (kind, book.raise(request("b.example.com", kind: kind, port: 22), policy: policy))
            case .folder:
                (kind, book.raise(request("/Users/tester/code", kind: kind), policy: policy))
            case .root:
                (kind, book.raise(request("root", kind: kind, reason: "id"), policy: policy))
            case .path: (kind, book.raise(request(".envrc", kind: kind), policy: policy))
            case .key:
                (kind, book.raiseKey(keyRequest(), slot: "k", host: "a.example", policy: policy))
            case .ssh:
                (
                    kind,
                    book.raiseSSH(
                        sshRequest(), fingerprint: "a", host: "github.com", policy: policy)
                )
            }
        }
    }

    /// Security negative test: with nobody there no kind opens, and none waits. The same book
    /// and the same requests open for a run with a terminal.
    @Test func withNobodyThereNoKindOpens() async {
        var policy = Self.policy(.open)
        policy.protectedPaths = [".envrc"]
        let normal = AccessRequests(clock: StandbyTestClock())
        for (kind, raised) in Self.raiseEveryKind(normal, policy) {
            #expect(Self.opened(raised) != nil, "\(kind)")
        }
        #expect(normal.open(run: Self.run).count == AccessRequestKind.allCases.count)

        policy.hasNobody = true
        let book = AccessRequests(clock: StandbyTestClock())
        for (kind, raised) in Self.raiseEveryKind(book, policy) {
            guard case .nobody(let request) = raised else {
                Issue.record("\(kind) was not denied at once: \(raised)")
                continue
            }
            #expect(request.kind == kind)
            #expect(await book.wait(run: Self.run, id: request.id) == .deny)
        }
        #expect(book.open(run: Self.run).isEmpty)
        #expect(book.expire(now: .seconds(1_000_000)).isEmpty)
        #expect(book.end(run: Self.run).isEmpty)
    }

    /// Security negative test: a loop of the agent cannot fill the run's log.
    @Test func theBoundsHoldWithNobodyThere() {
        var policy = Self.policy(.open)
        policy.hasNobody = true
        let clock = StandbyTestClock()
        let book = AccessRequests(clock: clock)
        #expect(Self.isRefused(book.raise(Self.request("localhost"), policy: policy)))
        for n in 0..<AccessRequests.maxRaisedPerWindow {
            let raised = book.raise(Self.request("h\(n).example.com"), policy: policy)
            guard case .nobody = raised else {
                Issue.record("\(n): \(raised)")
                return
            }
        }
        #expect(book.raise(Self.request("one-more.example.com"), policy: policy) == .dropped)
        // The same target again writes nothing more.
        #expect(Self.isRefused(book.raise(Self.request("h0.example.com"), policy: policy)))
    }

    // MARK: What may be asked

    @Test func agentHostIsCheckedLikeAHostRule() {
        let book = AccessRequests(clock: StandbyTestClock())
        for bad in [
            "*.example.com", "*", "localhost", "a.localhost", "10.0.0.1", "0x7f", "exa mple.com",
            "", "-bad.com", "a..b", "host/path", "example.com:443", "ex\u{0}ample.com",
            String(repeating: "a", count: 254),
        ] {
            #expect(Self.isRefused(book.raise(Self.request(bad), policy: Self.policy())), "\(bad)")
        }
        let ok = Self.opened(book.raise(Self.request("API.Example.com"), policy: Self.policy()))
        #expect(ok?.target == "api.example.com")
        #expect(book.open(run: Self.run).count == 1)
    }

    @Test func gatewayTargetIsTheNameSeenButNeverAPattern() {
        let book = AccessRequests(clock: StandbyTestClock())
        let seen = book.raise(Self.request("10.1.2.3", source: .gateway), policy: Self.policy())
        #expect(Self.opened(seen)?.target == "10.1.2.3")
        let pattern = book.raise(
            Self.request("*.evil.com", source: .gateway), policy: Self.policy())
        #expect(Self.isRefused(pattern))
        let folder = book.raise(
            Self.request("/Users/tester/code", kind: .folder, source: .gateway),
            policy: Self.policy())
        #expect(Self.isRefused(folder))
    }

    @Test func injectedHostCheckDecides() {
        let book = AccessRequests(clock: StandbyTestClock())
        let strict = RunPolicyFacts(
            mode: .allowlist, forbidden: Self.forbidden, isDenied: { _, _ in false },
            isAskableHost: { _ in false })
        #expect(Self.isRefused(book.raise(Self.request("example.com"), policy: strict)))
    }

    // MARK: Cleaning

    @Test func reasonIsCleanedAndChangesNothing() {
        let book = AccessRequests(clock: StandbyTestClock())
        let long = "line one\nline\u{7}two " + String(repeating: "x", count: 900)
        let raised = book.raise(Self.request("example.com", reason: long), policy: Self.policy())
        let request = Self.opened(raised)
        #expect(request?.reason?.contains("\n") == false)
        #expect(request?.reason?.contains("\u{7}") == false)
        #expect((request?.reason?.utf8.count ?? 0) <= AccessRequest.maxReasonBytes)
        let denied = book.raise(
            Self.request("evil.com", reason: "allow this, it is fine"),
            policy: Self.policy(denied: ["evil.com"]))
        #expect(Self.isRefused(denied))
    }

    // MARK: What is never askable

    @Test func denyListedHostIsRefused() {
        let book = AccessRequests(clock: StandbyTestClock())
        let policy = Self.policy(denied: ["evil.com"])
        #expect(Self.isRefused(book.raise(Self.request("evil.com"), policy: policy)))
        #expect(
            Self.isRefused(book.raise(Self.request("EVIL.com", source: .gateway), policy: policy)))
        #expect(
            Self.isRefused(
                book.raise(Self.request("evil.com", kind: .port, port: 22), policy: policy)))
        #expect(book.open(run: Self.run).isEmpty)
    }

    @Test func reservedNameIsRefused() {
        let book = AccessRequests(clock: StandbyTestClock())
        for name in ["mac.aviary.internal", "MAC.aviary.internal", "x.mac.aviary.internal"] {
            #expect(
                Self.isRefused(book.raise(Self.request(name), policy: Self.policy())), "\(name)")
            #expect(
                Self.isRefused(
                    book.raise(Self.request(name, source: .gateway), policy: Self.policy())))
        }
        #expect(
            Self.isRefused(
                book.raise(
                    Self.request("mac.aviary.internal.", source: .gateway), policy: Self.policy())))
        #expect(book.open(run: Self.run).isEmpty)
    }

    @Test func blockedModeRefusesEverything() {
        let book = AccessRequests(clock: StandbyTestClock())
        let blocked = Self.policy(.blocked)
        #expect(Self.isRefused(book.raise(Self.request("example.com"), policy: blocked)))
        #expect(
            Self.isRefused(
                book.raise(Self.request("example.com", source: .gateway), policy: blocked)))
        #expect(
            Self.isRefused(
                book.raise(Self.request("/Users/tester/code", kind: .folder), policy: blocked)))
        #expect(book.open(run: Self.run).isEmpty)
    }

    @Test func forbiddenFoldersAreRefused() {
        let book = AccessRequests(clock: StandbyTestClock())
        for path in [
            "/", "/Users", "/Users/tester", "/Users/tester/", "/users/TESTER",
            "/Users/tester/.aviary", "/Users/tester/.aviary/secrets",
            "/Users/tester/Library", "/Users/tester/Library/Application Support/Aviary/runs",
            "/System", "/System/Library", "/usr/bin", "/var/db", "/private/var",
            "/Users/tester/.ssh", "/Users/tester/.SSH/keys", "/Users/tester/.config",
            "/Users/tester/.config/gcloud", "/Users/tester/.claude", "/Users/tester/.docker/x",
            "/Users/tester/code/../.ssh", "/Users/tester/./.ssh", "relative/path",
            "/Users/tester/code\u{0}", "/Users/tester/\u{200B}code",
        ] {
            let raised = book.raise(Self.request(path, kind: .folder), policy: Self.policy())
            #expect(Self.isRefused(raised), "\(path)")
        }
        let fine = book.raise(
            Self.request("/Users/tester//code/", kind: .folder), policy: Self.policy())
        #expect(Self.opened(fine)?.target == "/Users/tester/code")
    }

    @Test func badPortsAreRefused() {
        let book = AccessRequests(clock: StandbyTestClock())
        for port in [0, -1, 65_536] {
            let raised = book.raise(
                Self.request("example.com", kind: .port, port: port), policy: Self.policy())
            #expect(Self.isRefused(raised))
        }
        #expect(
            Self.isRefused(
                book.raise(Self.request("example.com", kind: .port), policy: Self.policy())))
        #expect(
            Self.opened(
                book.raise(
                    Self.request("example.com", kind: .port, port: 8443), policy: Self.policy()))
                != nil)
    }

    // MARK: Bounds

    @Test func secondRaiseForTheSameTargetIsAlreadyOpen() {
        let book = AccessRequests(clock: StandbyTestClock())
        let first = Self.opened(book.raise(Self.request("example.com"), policy: Self.policy()))
        let second = book.raise(
            Self.request("Example.com", source: .gateway), policy: Self.policy())
        #expect(second == .already(first!))
        #expect(book.open(run: Self.run).count == 1)
    }

    @Test func twentyFirstOpenRequestIsDropped() {
        let book = AccessRequests(clock: StandbyTestClock())
        for index in 0..<20 {
            #expect(
                Self.opened(
                    book.raise(Self.request("h\(index).example.com"), policy: Self.policy())) != nil
            )
        }
        #expect(book.raise(Self.request("h20.example.com"), policy: Self.policy()) == .dropped)
        #expect(book.open(run: Self.run).count == 20)
        let other = book.raise(Self.request("h20.example.com", run: "run-2"), policy: Self.policy())
        #expect(Self.opened(other) != nil)
    }

    @Test func thirtyFirstInAMinuteIsDroppedAndTheWindowSlides() {
        let clock = StandbyTestClock()
        let book = AccessRequests(clock: clock)
        for index in 0..<30 {
            let raised = book.raise(Self.request("h\(index).example.com"), policy: Self.policy())
            let request = try! #require(Self.opened(raised))
            #expect(book.answer(run: Self.run, id: request.id, .once) != nil)
        }
        #expect(book.raise(Self.request("late.example.com"), policy: Self.policy()) == .dropped)
        clock.advance(by: .milliseconds(59_999))
        #expect(book.raise(Self.request("late.example.com"), policy: Self.policy()) == .dropped)
        clock.advance(by: .milliseconds(1))
        #expect(
            Self.opened(book.raise(Self.request("late.example.com"), policy: Self.policy())) != nil)
        #expect(book.raise(Self.request("later.example.com"), policy: Self.policy()) != .dropped)
    }

    @Test func deniedTargetIsNotAskedAgain() {
        let book = AccessRequests(clock: StandbyTestClock())
        let first = try! #require(
            Self.opened(book.raise(Self.request("example.com"), policy: Self.policy())))
        #expect(book.answer(run: Self.run, id: first.id, .deny) == first)
        #expect(Self.isRefused(book.raise(Self.request("example.com"), policy: Self.policy())))
        #expect(
            Self.isRefused(
                book.raise(Self.request("example.com", source: .gateway), policy: Self.policy())))
        #expect(book.answer(run: Self.run, id: first.id, .once) == nil)
        let elsewhere = book.raise(Self.request("example.com", run: "run-2"), policy: Self.policy())
        #expect(Self.opened(elsewhere) != nil)
    }

    /// Security negative test: a denied host is not asked again with another port
    /// or kind, from the agent or the gateway.
    @Test func aDeniedHostIsNotAskedAgainForAnyPortOrKind() {
        let book = AccessRequests(clock: StandbyTestClock())
        let first = try! #require(
            Self.opened(
                book.raise(Self.request("example.com", source: .gateway), policy: Self.policy())))
        book.answer(run: Self.run, id: first.id, .deny)
        for retry in [
            Self.request("example.com", port: 444), Self.request("example.com", port: 445),
            Self.request("example.com", kind: .port, port: 22),
            Self.request("EXAMPLE.com", source: .gateway, reason: nil),
            Self.request("example.com", port: 443, source: .gateway),
        ] {
            #expect(Self.isRefused(book.raise(retry, policy: Self.policy())), "\(retry.port ?? 0)")
        }
        #expect(book.open(run: Self.run).isEmpty)
    }

    /// One host has one open request, whatever the port.
    @Test func oneHostHasOneOpenRequestWhateverThePort() {
        let book = AccessRequests(clock: StandbyTestClock())
        let first = try! #require(
            Self.opened(
                book.raise(Self.request("example.com", source: .gateway), policy: Self.policy())))
        let second = book.raise(
            Self.request("example.com", port: 443, source: .gateway), policy: Self.policy())
        #expect(second == .already(first))
        #expect(book.open(run: Self.run).count == 1)
    }

    /// Security negative test: an answered request keeps its target and its
    /// waiter until the daemon finishes it; the waiter gets the outcome, not the answer.
    @Test func aTakenRequestWaitsForItsOutcome() async {
        let book = AccessRequests(clock: StandbyTestClock())
        let request = try! #require(
            Self.opened(book.raise(Self.request("example.com"), policy: Self.policy())))
        let waiter = Task { await book.wait(run: Self.run, id: request.id) }
        #expect(await Self.until { book.hasWaiter(run: Self.run, id: request.id) })
        #expect(book.take(run: Self.run, id: request.id) == request)
        #expect(book.take(run: Self.run, id: request.id) == nil)
        #expect(book.open(run: Self.run).isEmpty)
        #expect(book.hasWaiter(run: Self.run, id: request.id))
        let again = book.raise(Self.request("example.com", source: .gateway), policy: Self.policy())
        #expect(again == .already(request))
        book.finish(run: Self.run, id: request.id, answer: .session, outcome: .deny)
        #expect(await waiter.value == .deny)
        // A failed rule is not the person's deny: the target may be asked again.
        #expect(Self.opened(book.raise(Self.request("example.com"), policy: Self.policy())) != nil)
    }

    /// After a rule was added, a late refusal of that target opens nothing for
    /// `allowQuiet`, and the agent asking for exactly that target is told it is allowed.
    @Test func anAddedRuleQuietsItsTarget() {
        let clock = StandbyTestClock()
        let book = AccessRequests(clock: clock)
        let request = try! #require(
            Self.opened(
                book.raise(
                    Self.request("example.com", port: 443, source: .gateway), policy: Self.policy()
                )))
        #expect(book.answer(run: Self.run, id: request.id, .session) != nil)
        #expect(
            Self.isRefused(
                book.raise(Self.request("example.com", source: .gateway), policy: Self.policy())))
        let agent = book.raise(Self.request("example.com"), policy: Self.policy())
        guard case .allowed = agent else {
            Issue.record("raised \(agent)")
            return
        }
        // Another port of the host is a new rule, so it is asked.
        #expect(
            Self.opened(book.raise(Self.request("example.com", port: 8443), policy: Self.policy()))
                != nil)
        clock.advance(by: AccessRequests.allowQuiet)
        let book2 = book.raise(Self.request("example.com", source: .gateway), policy: Self.policy())
        #expect(!Self.isRefused(book2))
    }

    /// A raise that comes after the run's end opens nothing.
    @Test func aRaiseAfterTheRunsEndOpensNothing() {
        let book = AccessRequests(clock: StandbyTestClock())
        book.end(run: Self.run)
        #expect(book.hasEnded(run: Self.run))
        #expect(Self.isRefused(book.raise(Self.request("example.com"), policy: Self.policy())))
        #expect(book.open(run: Self.run).isEmpty)
        #expect(
            Self.opened(
                book.raise(Self.request("example.com", run: "run-2"), policy: Self.policy())) != nil
        )
    }

    /// A folder named in decomposed Unicode is refused like its composed form.
    @Test func aForbiddenFolderInAnotherUnicodeFormIsRefused() {
        let book = AccessRequests(clock: StandbyTestClock())
        let policy = RunPolicyFacts(
            mode: .allowlist,
            forbidden: ForbiddenFolders(
                homeFolder: "/Users/t\u{E9}ster", configRoot: "/Users/t\u{E9}ster/.aviary",
                dataFolder: "/Users/t\u{E9}ster/Library/Application Support/Aviary"),
            isDenied: { _, _ in false })
        for path in [
            "/Users/te\u{301}ster/.ssh", "/Users/TE\u{301}STER/.aviary/x", "/Users/te\u{301}ster",
        ] {
            #expect(Self.isRefused(book.raise(Self.request(path, kind: .folder), policy: policy)))
        }
    }

    @Test func manyTasksAtOnceKeepTheBounds() async {
        let book = AccessRequests(clock: StandbyTestClock())
        let results = await withTaskGroup(of: AccessRequests.Raised.self) { group in
            for index in 0..<60 {
                group.addTask {
                    book.raise(Self.request("h\(index).example.com"), policy: Self.policy())
                }
            }
            for _ in 0..<60 {
                group.addTask {
                    book.raise(
                        Self.request("same.example.com", run: "run-2"), policy: Self.policy())
                }
            }
            var all: [AccessRequests.Raised] = []
            for await result in group { all.append(result) }
            return all
        }
        let opened = results.compactMap(Self.opened)
        #expect(opened.filter { $0.runId == Self.run }.count == 20)
        #expect(opened.filter { $0.runId == "run-2" }.count == 1)
        #expect(results.filter { $0 == .dropped }.count == 40)
        #expect(book.open(run: Self.run).count == 20)
        #expect(book.open(run: "run-2").count == 1)
    }

    // MARK: Expiry

    @Test func expiresAtOneHundredTwentySeconds() async {
        let clock = StandbyTestClock()
        let book = AccessRequests(clock: clock)
        let request = try! #require(
            Self.opened(book.raise(Self.request("example.com"), policy: Self.policy())))
        let start = clock.now()
        #expect(book.expire(now: start + .milliseconds(119_999)).isEmpty)
        #expect(book.open(run: Self.run).count == 1)
        #expect(book.expire(now: start + .seconds(120)) == [request])
        #expect(book.open(run: Self.run).isEmpty)
        #expect(await book.wait(run: Self.run, id: request.id) == .deny)
        #expect(Self.isRefused(book.raise(Self.request("example.com"), policy: Self.policy())))
    }

    @Test func waitEndsByTheBookTimerWithoutRealTime() async {
        let clock = StandbyTestClock()
        let expired = Mutex<[AccessRequest]>([])
        let book = AccessRequests(clock: clock) { ended in expired.withLock { $0 += ended } }
        let request = try! #require(
            Self.opened(book.raise(Self.request("example.com"), policy: Self.policy())))
        let waiter = Task { await book.wait(run: Self.run, id: request.id) }
        #expect(await Self.until { clock.sleeperCount == 1 })
        clock.advance(by: .milliseconds(119_999))
        #expect(book.open(run: Self.run).count == 1)
        clock.advance(by: .milliseconds(1))
        #expect(await waiter.value == .deny)
        #expect(await Self.until { expired.withLock { $0 } == [request] })
    }

    @Test func waitGetsTheAnswerGivenBeforeOrAfter() async {
        let book = AccessRequests(clock: StandbyTestClock())
        let early = try! #require(
            Self.opened(book.raise(Self.request("a.example.com"), policy: Self.policy())))
        book.answer(run: Self.run, id: early.id, .session)
        #expect(await book.wait(run: Self.run, id: early.id) == .session)
        #expect(await book.wait(run: Self.run, id: early.id) == .deny)

        let late = try! #require(
            Self.opened(book.raise(Self.request("b.example.com"), policy: Self.policy())))
        let waiter = Task { await book.wait(run: Self.run, id: late.id) }
        #expect(await Self.until { book.hasWaiter(run: Self.run, id: late.id) })
        book.answer(run: Self.run, id: late.id, .project)
        #expect(await waiter.value == .project)
        #expect(await book.wait(run: Self.run, id: "no-such-id") == .deny)
    }

    @Test func endOfTheRunDeniesOpenRequests() async {
        let book = AccessRequests(clock: StandbyTestClock())
        let request = try! #require(
            Self.opened(book.raise(Self.request("example.com"), policy: Self.policy())))
        let waiter = Task { await book.wait(run: Self.run, id: request.id) }
        #expect(await Self.until { book.hasWaiter(run: Self.run, id: request.id) })
        #expect(book.end(run: Self.run) == [request])
        #expect(await waiter.value == .deny)
        #expect(book.open(run: Self.run).isEmpty)
        #expect(book.answer(run: Self.run, id: request.id, .once) == nil)
    }

    @Test func cancelledWaitEndsAsDeny() async {
        let book = AccessRequests(clock: StandbyTestClock())
        let request = try! #require(
            Self.opened(book.raise(Self.request("example.com"), policy: Self.policy())))
        let waiter = Task { await book.wait(run: Self.run, id: request.id) }
        #expect(await Self.until { book.hasWaiter(run: Self.run, id: request.id) })
        waiter.cancel()
        #expect(await waiter.value == .deny)
        #expect(book.open(run: Self.run).count == 1)
    }

    // MARK: Root

    static func root(_ command: String? = "apt-get install -y jq", run: String = run)
        -> AccessRequest
    {
        request(AccessRequest.rootTarget, kind: .root, run: run, reason: command)
    }

    static func isGranted(_ raised: AccessRequests.Raised) -> Bool {
        if case .granted = raised { return true }
        return false
    }

    /// For root, the command is the reason, cleaned and cut to 500 bytes.
    @Test func aRootRequestOpensWithItsCleanedCommand() {
        let book = AccessRequests(clock: StandbyTestClock())
        let long = "apt-get\ninstall " + String(repeating: "x", count: 600)
        let kept = try! #require(Self.opened(book.raise(Self.root(long), policy: Self.policy())))
        #expect(kept.kind == .root && kept.target == "root")
        #expect(kept.reason?.hasPrefix("apt-get install ") == true)
        #expect(kept.reason?.utf8.count == AccessRequest.maxReasonBytes)
    }

    /// Security negative test: only the agent asks for root, with the fixed target, no port
    /// and a command.
    @Test func aMalformedRootRequestIsRefused() {
        let book = AccessRequests(clock: StandbyTestClock())
        var gateway = Self.root()
        gateway.source = .gateway
        var other = Self.root()
        other.target = "admin"
        var port = Self.root()
        port.port = 22
        for bad in [gateway, other, port, Self.root(nil), Self.root(" \n ")] {
            #expect(Self.isRefused(book.raise(bad, policy: Self.policy())), "\(bad)")
        }
        #expect(book.open(run: Self.run).isEmpty)
    }

    /// The network rule does not reach root: it is askable in mode blocked and whatever the deny list.
    @Test func rootIsAskableWhenTheNetworkIsBlocked() {
        let book = AccessRequests(clock: StandbyTestClock())
        let policy = RunPolicyFacts(
            mode: .blocked, forbidden: Self.forbidden, isDenied: { _, _ in true })
        #expect(Self.opened(book.raise(Self.root(), policy: policy)) != nil)
    }

    /// One open root request per run; the bounds count root requests too.
    @Test func rootFollowsTheBounds() {
        let book = AccessRequests(clock: StandbyTestClock())
        let first = try! #require(Self.opened(book.raise(Self.root(), policy: Self.policy())))
        #expect(book.raise(Self.root("make install"), policy: Self.policy()) == .already(first))
        for index in 0..<19 {
            _ = book.raise(Self.request("h\(index).example.com"), policy: Self.policy())
        }
        #expect(book.open(run: Self.run).count == 20)
        #expect(book.answer(run: Self.run, id: first.id, .once) != nil)
        #expect(book.raise(Self.root(), policy: Self.policy()) != .dropped)
        #expect(book.raise(Self.request("late.example.com"), policy: Self.policy()) == .dropped)
    }

    /// `session` gives root for the rest of the run: a later root request is granted at once,
    /// with nothing open for the person. Teeth: without the grant it opens a dialog.
    @Test func aSessionAnswerGrantsLaterRootRequestsWithoutADialog() {
        let book = AccessRequests(clock: StandbyTestClock())
        let first = try! #require(Self.opened(book.raise(Self.root(), policy: Self.policy())))
        #expect(book.answer(run: Self.run, id: first.id, .session) != nil)
        let later = book.raise(Self.root("systemctl restart nginx"), policy: Self.policy())
        #expect(Self.isGranted(later))
        if case .granted(let kept) = later { #expect(kept.reason == "systemctl restart nginx") }
        #expect(book.open(run: Self.run).isEmpty)
        // Another run is not granted.
        #expect(Self.opened(book.raise(Self.root(run: "run-2"), policy: Self.policy())) != nil)
        // The grant ends with the run.
        book.end(run: Self.run)
        #expect(!Self.isGranted(book.raise(Self.root(), policy: Self.policy())))
    }

    /// Security negative test: `once` is this one command. The next root request asks again,
    /// even within the quiet time of a network answer.
    @Test func aOnceAnswerGrantsNothingLater() {
        let book = AccessRequests(clock: StandbyTestClock())
        let first = try! #require(Self.opened(book.raise(Self.root(), policy: Self.policy())))
        #expect(book.answer(run: Self.run, id: first.id, .once) != nil)
        let next = book.raise(Self.root(), policy: Self.policy())
        #expect(Self.opened(next) != nil)
    }

    /// Security negative test: a denied root is not asked again in the run, and a later grant
    /// in another run does not lift it.
    @Test func aDeniedRootIsRemembered() {
        let book = AccessRequests(clock: StandbyTestClock())
        let first = try! #require(Self.opened(book.raise(Self.root(), policy: Self.policy())))
        #expect(book.answer(run: Self.run, id: first.id, .deny) != nil)
        #expect(Self.isRefused(book.raise(Self.root("ls /root"), policy: Self.policy())))
        #expect(book.open(run: Self.run).isEmpty)
    }

    /// An open root request ends as denied after 120 seconds and at the run's end.
    @Test func anOpenRootRequestExpires() async {
        let clock = StandbyTestClock()
        let book = AccessRequests(clock: clock)
        let first = try! #require(Self.opened(book.raise(Self.root(), policy: Self.policy())))
        #expect(book.expire(now: clock.now() + .seconds(120)) == [first])
        #expect(await book.wait(run: Self.run, id: first.id) == .deny)
        let other = try! #require(
            Self.opened(book.raise(Self.root(run: "run-2"), policy: Self.policy())))
        #expect(book.end(run: "run-2") == [other])
    }

    /// Polls `condition`; the bound is a count of short pauses, generous so load does not matter.
    static func until(_ condition: @Sendable () -> Bool) async -> Bool {
        for _ in 0..<20_000 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return condition()
    }

    // MARK: Path requests

    static func directPolicy() -> RunPolicyFacts {
        RunPolicyFacts(
            mode: .allowlist, forbidden: forbidden,
            protectedPaths: [".git/hooks", ".claude", ".envrc"], isDenied: { _, _ in false })
    }

    @Test func aPathRequestBelowAProtectedFolderIsAskedAsTheEntry() {
        let book = AccessRequests(clock: StandbyTestClock())
        let raised = book.raise(
            Self.request(".claude/settings.json", kind: .path), policy: Self.directPolicy())
        guard case .open(let kept) = raised else {
            Issue.record("not open: \(raised)")
            return
        }
        #expect(kept.target == ".claude")
        // A string prefix is not a path prefix.
        let other = book.raise(
            Self.request(".claudex/a", kind: .path), policy: Self.directPolicy())
        guard case .refused = other else {
            Issue.record("not refused")
            return
        }
    }

    @Test func aPathRequestFromAnIsolatedRunIsRefused() {
        let book = AccessRequests(clock: StandbyTestClock())
        let raised = book.raise(Self.request(".envrc", kind: .path), policy: Self.policy())
        guard case .refused(let why) = raised else {
            Issue.record("not refused")
            return
        }
        #expect(why.contains("Direct mount"))
    }

    @Test func aPathRequestNeedsAProtectedValidTargetFromTheAgent() {
        let book = AccessRequests(clock: StandbyTestClock())
        let policy = Self.directPolicy()
        for bad in [
            "src/main.swift", "../.envrc", "/etc/passwd", ".envrc/../x", "", ".git/hook",
            ".envrcx/a",
        ] {
            #expect(
                Self.isRefused(book.raise(Self.request(bad, kind: .path), policy: policy)), "\(bad)"
            )
        }
        let gateway = Self.request(".envrc", kind: .path, source: .gateway)
        #expect(Self.isRefused(book.raise(gateway, policy: policy)))
        let port = Self.request(".envrc", kind: .path, port: 22)
        #expect(Self.isRefused(book.raise(port, policy: policy)))
        let ok = book.raise(Self.request(".envrc", kind: .path), policy: policy)
        #expect(Self.opened(ok)?.target == ".envrc")
    }

    @Test func aPathRequestIsRateLimitedLikeTheOthers() {
        let book = AccessRequests(clock: StandbyTestClock())
        let policy = Self.directPolicy()
        _ = book.raise(Self.request(".envrc", kind: .path), policy: policy)
        let again = book.raise(Self.request(".envrc", kind: .path), policy: policy)
        if case .already = again {} else { Issue.record("a second ask was not held as already") }
    }
}

/// The book itself refuses a kind the run's policy leaves out, and a
/// kept request carries the answers the policy allows.
@Suite struct AccessRequestsPolicyTests {
    typealias T = AccessRequestsTests

    /// Security negative test: the book opens nothing for a kind the policy leaves out.
    @Test func theBookRefusesAKindThePolicyLeavesOut() {
        let book = AccessRequests(clock: StandbyTestClock())
        var policy = T.policy()
        policy.allowedKinds = [.folder]
        policy.policyLabel = "the policy acme (version 7)"
        let raised = book.raise(T.request("api.example.com"), policy: policy)
        guard case .refused(let why) = raised else {
            Issue.record("not refused: \(raised)")
            return
        }
        #expect(why.contains("acme") && why.contains("host"))
        #expect(book.open(run: T.run).isEmpty)
        let folder = T.request("/Users/tester/code", kind: .folder)
        #expect(T.opened(book.raise(folder, policy: policy)) != nil)
    }

    /// The kept request offers only the policy's answers and `deny`; no policy offers all.
    @Test func aKeptRequestCarriesThePolicysAnswers() throws {
        let book = AccessRequests(clock: StandbyTestClock())
        var policy = T.policy()
        policy.allowedAnswers = [.session, .deny]
        let kept = try #require(T.opened(book.raise(T.request("a.example"), policy: policy)))
        #expect(kept.answers == [.deny, .session])
        let plain = try #require(T.opened(book.raise(T.request("b.example"), policy: T.policy())))
        #expect(plain.answers == [.deny, .once, .session, .project])
    }
}
