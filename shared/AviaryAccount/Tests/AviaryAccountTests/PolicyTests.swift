import Foundation
import Odin
import Testing

@testable import AviaryAccount

/// A source whose answers the test chooses.
actor FakeSource: PolicySource {
    var answers: [PolicyAnswer]
    private(set) var tags: [String?] = []
    private(set) var cancelled = false
    private var held: [CheckedContinuation<Void, Never>] = []
    private var holding = false

    init(_ answers: [PolicyAnswer]) { self.answers = answers }
    func hold() { holding = true }
    func release() {
        holding = false
        for waiting in held { waiting.resume() }
        held = []
    }
    func releaseOldest() { held.removeFirst().resume() }
    func fetch(etag: String?) async -> PolicyAnswer {
        tags.append(etag)
        let answer = answers.count > 1 ? answers.removeFirst() : answers[0]
        if holding { await withCheckedContinuation { held.append($0) } }
        if Task.isCancelled { cancelled = true }
        return answer
    }
}

private let url = URL(string: "https://aviary.example")!
private let document = Data("{}".utf8)

private func sync(
    _ source: FakeSource, _ daemon: FakeDaemon, _ clock: TestClock = TestClock(),
    random: Double = 0.5
) -> PolicySync {
    PolicySync(
        server: url, source: source, receiver: daemon, outbox: PolicyOutbox(clock: clock),
        clock: clock,
        now: { Date(timeIntervalSince1970: 5) }, random: { random })
}

private let time = Date(timeIntervalSince1970: 5)

@Suite struct PolicySyncTests {
    @Test func atStartAndEveryQuarterHourAndUnchangedIsNeverATake() async throws {
        let source = FakeSource([.document(document, etag: "\"1\""), .notChanged])
        let daemon = FakeDaemon()
        let clock = TestClock()
        await daemon.hold(.document)
        let sync = sync(source, daemon, clock)
        await sync.start()
        try await until { clock.waiting == 1 }
        clock.advance(.seconds(899))
        #expect(await source.tags.count == 1)
        clock.advance(.seconds(1))
        try await until { await source.tags.count == 2 && clock.waiting == 1 }
        #expect(await source.tags == [nil, "\"1\""])
        #expect(await daemon.calls == [.take(document, url, time)])
        #expect(await daemon.unchangedCount == 1)
        #expect(await sync.asked == PolicyAsked(at: time, failure: nil))
        await sync.forget()
        #expect(await sync.asked == nil)
        try await until { clock.waiting == 0 }
    }

    @Test func aNewVersionIsHandedOverAndTheNextQuestionNamesIt() async throws {
        let newer = Data("{ }".utf8)
        let source = FakeSource([
            .document(document, etag: "\"1\""), .document(newer, etag: "\"2\""), .notChanged,
        ])
        let daemon = FakeDaemon()
        await daemon.hold(.document)
        let sync = sync(source, daemon)
        await sync.fetch()
        await sync.fetch()
        await sync.fetch()
        #expect(await source.tags == [nil, "\"1\"", "\"2\""])
        #expect(await daemon.documents == [document, newer])
    }

    @Test func aFailureLiftsNothingAndTheNextGoodFetchHandsOverAgain() async throws {
        let source = FakeSource([
            .document(document, etag: "\"1\""), .failed(.serverFault),
            .document(document, etag: "\"1\""),
        ])
        let daemon = FakeDaemon()
        await daemon.hold(.document)
        let sync = sync(source, daemon)
        await sync.fetch()
        await sync.fetch()
        #expect(await sync.asked == PolicyAsked(at: time, failure: .serverFault))
        await sync.fetch()
        #expect(await source.tags == [nil, "\"1\"", nil])
        #expect(
            await daemon.calls == [
                .take(document, url, time), .failure(.serverFault, url, time),
                .take(document, url, time),
            ])
    }

    @Test func aDaemonWithoutTheDocumentIsNotToldThatItIsUnchanged() async throws {
        let source = FakeSource([.document(document, etag: "\"1\"")])
        let daemon = FakeDaemon()
        let sync = sync(source, daemon)
        await sync.fetch()
        await sync.fetch()
        #expect(await source.tags == [nil, nil])
    }

    @Test func aRefusedDocumentWithNoneBeforeItIsAskedForSooner() async throws {
        let source = FakeSource([.document(document, etag: "\"1\"")])
        let daemon = FakeDaemon()
        await daemon.hold(.unreadable)
        let clock = TestClock()
        let sync = sync(source, daemon, clock)
        await sync.start()
        try await until { clock.waiting == 1 }
        clock.advance(.seconds(60))
        try await until { await source.tags.count == 2 && clock.waiting == 1 }
        clock.advance(.seconds(119))
        #expect(await source.tags.count == 2)
        await daemon.hold(.document)
        clock.advance(.seconds(1))
        try await until { await source.tags.count == 3 && clock.waiting == 1 }
        clock.advance(.seconds(899))
        #expect(await source.tags.count == 3)
        clock.advance(.seconds(1))
        try await until { await source.tags.count == 4 }
        #expect(await source.tags == [nil, nil, "\"1\"", "\"1\""])
        await sync.forget()
    }

    @Test func theWaitsAfterARefusalNeverPassTheInterval() async throws {
        let source = FakeSource([.document(document, etag: "\"1\"")])
        let daemon = FakeDaemon()
        await daemon.hold(.unreadable)
        let clock = TestClock()
        let sync = sync(source, daemon, clock)
        await sync.start()
        var count = 1
        for wait in [60, 120, 240, 480, 900, 900] {
            try await until { await source.tags.count == count && clock.waiting == 1 }
            clock.advance(.seconds(wait - 1))
            #expect(await source.tags.count == count)
            clock.advance(.seconds(1))
            count += 1
        }
        try await until { await source.tags.count == count }
        await sync.forget()
    }

    @Test func twoCallersAskTheServerOnce() async throws {
        let source = FakeSource([.document(document, etag: "\"1\""), .none])
        let daemon = FakeDaemon()
        let sync = sync(source, daemon)
        await source.hold()
        let first = Task { await sync.fetch() }
        try await until { await source.tags.count == 1 }
        let second = Task { await sync.fetch() }
        try await Task.sleep(for: .milliseconds(50))
        await source.release()
        #expect(await first.value == .document(document, etag: "\"1\""))
        #expect(await second.value == .document(document, etag: "\"1\""))
        #expect(await source.tags.count == 1)
        #expect(await daemon.calls == [.take(document, url, time)])
    }

    @Test func aNewSignInNeverJoinsAQuestionOfTheOldOne() async throws {
        let source = FakeSource([.document(document, etag: "\"1\""), .none])
        let daemon = FakeDaemon()
        let sync = sync(source, daemon)
        await source.hold()
        let old = Task { await sync.fetch() }
        try await until { await source.tags.count == 1 }
        await sync.forget()
        await sync.start()
        try await until { await source.tags.count == 2 }
        await source.releaseOldest()
        _ = await old.value
        let joined = Task { await sync.fetch() }
        try await Task.sleep(for: .milliseconds(50))
        await source.release()
        #expect(await joined.value == .none)
        #expect(await source.tags == [nil, nil])
        #expect(await daemon.calls == [.forget(url), .take(nil, url, time)])
        await sync.forget()
    }

    @Test func theFirstQuestionAndTheRepeatsAreSpread() async throws {
        let source = FakeSource([.none])
        let clock = TestClock()
        let sync = sync(source, FakeDaemon(), clock, random: 0.75)
        await sync.start(spread: true)
        try await until { clock.waiting == 1 }
        clock.advance(.milliseconds(3749))
        #expect(await source.tags.isEmpty)
        clock.advance(.milliseconds(1))
        try await until { await source.tags.count == 1 && clock.waiting == 1 }
        clock.advance(.seconds(944))
        #expect(await source.tags.count == 1)
        clock.advance(.seconds(1))
        try await until { await source.tags.count == 2 }
        await sync.forget()
    }

    @Test func aWakeAsksAgainAndCutsOffNoQuestion() async throws {
        let source = FakeSource([.none])
        let clock = TestClock()
        let sync = sync(source, FakeDaemon(), clock, random: 1)
        await sync.wake()
        #expect(clock.waiting == 0)
        await source.hold()
        await sync.start()
        try await until { await source.tags.count == 1 }
        await sync.wake()
        try await until { clock.waiting == 1 }
        await source.release()
        try await until { await sync.asked != nil }
        try await Task.sleep(for: .milliseconds(50))
        clock.advance(.seconds(5))
        try await until { await source.tags.count == 2 && clock.waiting == 1 }
        #expect(await source.cancelled == false)
        await sync.forget()
        await sync.wake()
        try await until { clock.waiting == 0 }
        #expect(await source.tags.count == 2)
    }

    @Test func afterAFailureTheNextFetchComesSoonWithGrowingWaits() async throws {
        let source = FakeSource([
            .failed(.notReachable), .failed(.notReachable), .document(document, etag: nil),
        ])
        let daemon = FakeDaemon()
        let clock = TestClock()
        let sync = sync(source, daemon, clock)
        await sync.start()
        try await until { clock.waiting == 1 }
        clock.advance(.seconds(60))
        try await until { await source.tags.count == 2 && clock.waiting == 1 }
        clock.advance(.seconds(119))
        #expect(await source.tags.count == 2)
        clock.advance(.seconds(1))
        try await until { await daemon.documents == [document] }
        await sync.forget()
    }

    @Test func aCallThatWasNotKeptIsMadeAgain() async throws {
        let daemon = FakeDaemon()
        let clock = TestClock()
        let sync = sync(FakeSource([.none]), daemon, clock)
        await daemon.refuse(2)
        await sync.fetch()
        try await until { clock.waiting == 1 }
        clock.advance(.seconds(60))
        try await until { await daemon.calls.count == 2 && clock.waiting == 1 }
        clock.advance(.seconds(120))
        try await until { await daemon.calls.count == 3 }
        #expect(await daemon.calls == Array(repeating: .take(nil, url, time), count: 3))
    }

    @Test func anOlderCallIsNeverRepeatedAfterANewerOne() async throws {
        let daemon = FakeDaemon()
        let clock = TestClock()
        let sync = sync(FakeSource([.document(document, etag: nil)]), daemon, clock)
        await daemon.refuse(1)
        await sync.fetch()
        try await until { clock.waiting == 1 }
        await sync.forget()
        try await until { clock.waiting == 0 }
        clock.advance(.seconds(7200))
        #expect(await daemon.calls == [.take(document, url, time), .forget(url)])
    }

    @Test func aFetchDuringASignOutDoesNotSignTheDaemonInAgain() async throws {
        let source = FakeSource([.document(document, etag: nil)])
        let daemon = FakeDaemon()
        let sync = sync(source, daemon)
        await daemon.hold()
        let leaving = Task { await sync.forget() }
        try await until { await daemon.calls.count == 1 }
        let fetch = Task { await sync.fetch() }
        try await Task.sleep(for: .milliseconds(50))
        await daemon.release()
        await leaving.value
        #expect(await fetch.value == .notSignedIn)
        #expect(await daemon.calls == [.forget(url)])
    }

    @Test func aSessionThatIsOverForgets() async {
        let daemon = FakeDaemon()
        await sync(FakeSource([.notSignedIn]), daemon).fetch()
        #expect(await daemon.calls == [.forget(url)])
    }

    @Test func anAnswerThatComesAfterForgettingIsDropped() async throws {
        let source = FakeSource([.document(document, etag: "\"1\"")])
        let daemon = FakeDaemon()
        let sync = sync(source, daemon)
        await source.hold()
        let fetch = Task { await sync.fetch() }
        try await until { await source.tags.count == 1 }
        await sync.forget()
        await source.release()
        _ = await fetch.value
        #expect(await daemon.calls == [.forget(url)])
        await sync.start()
        try await until { await source.tags.count == 2 }
        #expect(await source.tags == [nil, nil])
        await sync.forget()
    }
}

@Suite struct PolicyRouteTests {
    @Test func theAnswersOfTheRoute() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        #expect(await rig.account.fetchPolicy() == .notSignedIn)
        try await rig.signIn()
        #expect(await rig.account.fetchPolicy() == .none)
        let bytes = Data("{ \"b\" : 2,\n\"a\":1 }".utf8)
        rig.server.set {
            $0.policy = bytes
            $0.policyVersion = 3
        }
        #expect(await rig.account.fetchPolicy() == .document(bytes, etag: "\"3\""))
        #expect(await rig.account.policyAsked()?.failure == nil)
        rig.server.set { $0.documents = .unnamed }
        #expect(await rig.account.fetchPolicy() == .none)
        rig.server.set { $0.documents = .absent }
        #expect(await rig.account.fetchPolicy() == .failed(.noDocuments))
        rig.server.set { $0.failWith = 404 }
        #expect(await rig.account.fetchPolicy() == .failed(.noDocuments))
        rig.server.set { $0.failWith = 403 }
        #expect(await rig.account.fetchPolicy() == .failed(.refusedByServer))
        rig.server.set { $0.failWith = 500 }
        #expect(await rig.account.fetchPolicy() == .failed(.serverFault))
        rig.server.set {
            $0.failWith = nil
            $0.drop = true
        }
        #expect(await rig.account.fetchPolicy() == .failed(.notReachable))
        #expect(await rig.account.policyAsked()?.failure == .notReachable)
    }

    /// The settings of the server need a right that an ordinary person does not have.
    @Test func anOrdinaryPersonGetsThePolicyWithoutTheSettings() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        let bytes = Data("a: 1\n".utf8)
        rig.server.set { $0.policy = bytes }
        try await rig.signIn()
        #expect(await rig.account.fetchPolicy() == .document(bytes, etag: "\"0\""))
        #expect(!rig.server.requests.contains { $0.contains("/odin/v1/settings") })
    }

    @Test func aGivenTagIsSentAndNotChangedComesBack() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        rig.server.set {
            $0.policy = Data("{}".utf8)
            $0.policyVersion = 7
        }
        rig.server.addAccount(rig.email)
        let client = try OdinClient(
            baseURL: rig.server.address, clientId: StandInServer.clientID, tokenStore: rig.keychain)
        let direct = try await client.auth.signInDirectly()
        try await direct.password(StandInServer.password, email: rig.email)
        _ = try await direct.finish()
        let source = OdinPolicySource(client: client)
        #expect(await source.fetch(etag: "\"7\"") == .notChanged)
        #expect(await source.fetch(etag: "\"6\"") == .document(Data("{}".utf8), etag: "\"7\""))
    }
}
