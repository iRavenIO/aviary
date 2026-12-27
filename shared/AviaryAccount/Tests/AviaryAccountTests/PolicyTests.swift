import Foundation
import Odin
import Testing

@testable import AviaryAccount

/// A source whose answers the test chooses.
actor FakeSource: PolicySource {
    var answers: [PolicyAnswer]
    private(set) var tags: [String?] = []
    private var held: CheckedContinuation<Void, Never>?
    private var holding = false

    init(_ answers: [PolicyAnswer]) { self.answers = answers }
    func hold() { holding = true }
    func release() {
        holding = false
        held?.resume()
        held = nil
    }
    func fetch(etag: String?) async -> PolicyAnswer {
        tags.append(etag)
        if holding { await withCheckedContinuation { held = $0 } }
        return answers.count > 1 ? answers.removeFirst() : answers[0]
    }
}

private let url = URL(string: "https://aviary.example")!
private let document = Data("{}".utf8)

private func sync(_ source: FakeSource, _ daemon: FakeDaemon, _ clock: TestClock = TestClock())
    -> PolicySync
{
    PolicySync(
        server: url, source: source, receiver: daemon, outbox: PolicyOutbox(clock: clock),
        clock: clock,
        now: { Date(timeIntervalSince1970: 5) })
}

private let time = Date(timeIntervalSince1970: 5)

@Suite struct PolicySyncTests {
    @Test func atStartAndOnceADayAndUnchangedIsNeverATake() async throws {
        let source = FakeSource([.document(document, etag: "\"1\""), .notChanged])
        let daemon = FakeDaemon()
        let clock = TestClock()
        let sync = sync(source, daemon, clock)
        await sync.start()
        try await until { clock.waiting == 1 }
        clock.advance(.seconds(86_399))
        #expect(await source.tags.count == 1)
        clock.advance(.seconds(1))
        try await until { await source.tags.count == 2 && clock.waiting == 1 }
        #expect(await source.tags == [nil, "\"1\""])
        #expect(await daemon.calls == [.take(document, url, time)])
        await sync.forget()
        try await until { clock.waiting == 0 }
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
        #expect(await rig.account.fetchPolicy() == .document(bytes, etag: nil))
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
    }

    /// The settings of the server need a right that an ordinary person does not have.
    @Test func anOrdinaryPersonGetsThePolicyWithoutTheSettings() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        let bytes = Data("a: 1\n".utf8)
        rig.server.set { $0.policy = bytes }
        try await rig.signIn()
        #expect(await rig.account.fetchPolicy() == .document(bytes, etag: nil))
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
        #expect(await source.fetch(etag: "\"6\"") == .document(Data("{}".utf8), etag: nil))
    }
}
