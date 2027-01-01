import Foundation
import Odin
import Testing

@testable import AviaryAccount

/// Stands in for the Keychain. The real one is never touched by a test.
final class FakeKeychain: TokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Secret] = [:]
    var kept: [String] { lock.withLock { values.values.map { $0.reveal() } } }
    func copy(to other: FakeKeychain) {
        let mine = lock.withLock { values }
        other.lock.withLock { other.values = mine }
    }
    private var isLocked = false
    var locked: Bool {
        get { lock.withLock { isLocked } }
        set { lock.withLock { isLocked = newValue } }
    }
    private func check() throws {
        if locked { throw SessionStoreProblem(status: -25308) }
    }
    func read(_ name: String) throws -> Secret? {
        try check()
        return lock.withLock { values[name] }
    }
    func write(_ value: Secret, as name: String) throws {
        try check()
        lock.withLock { values[name] = value }
    }
    func remove(_ name: String) throws {
        try check()
        lock.withLock { values[name] = nil }
    }
}

final class FakeNotes: SignOutNotes, @unchecked Sendable {
    private let lock = NSLock()
    private var names: Set<String> = []
    func isNoted(_ name: String) -> Bool { lock.withLock { names.contains(name) } }
    func note(_ name: String, _ on: Bool) {
        lock.withLock { if on { names.insert(name) } else { names.remove(name) } }
    }
}

actor FakeDaemon: PolicyReceiver {
    enum Call: Equatable {
        case take(Data?, URL, Date)
        case failure(PolicyFetchFailure, URL, Date)
        case forget(URL)
    }
    private(set) var calls: [Call] = []
    private(set) var holds = PolicyHeld.none
    private(set) var unchangedCount = 0
    func hold(_ state: PolicyHeld) { holds = state }
    func held() async -> PolicyHeld { holds }
    func unchanged() async { unchangedCount += 1 }
    /// How many of the next calls are not kept.
    private var refusals = 0
    func refuse(_ count: Int) { refusals = count }
    private func kept(_ call: Call) -> Bool {
        calls.append(call)
        if refusals == 0 { return true }
        refusals -= 1
        return false
    }
    func take(_ document: Data?, from server: URL, fetchedAt: Date) -> Bool {
        kept(.take(document, server, fetchedAt))
    }
    func reportFetchFailure(_ reason: PolicyFetchFailure, from server: URL, at: Date) -> Bool {
        kept(.failure(reason, server, at))
    }
    func forget(server: URL) async -> Bool {
        let result = kept(.forget(server))
        if holding { await withCheckedContinuation { held = $0 } }
        return result
    }
    private var holding = false
    private var held: CheckedContinuation<Void, Never>?
    func hold() { holding = true }
    func release() {
        holding = false
        held?.resume()
        held = nil
    }

    var documents: [Data?] {
        calls.compactMap { if case .take(let data, _, _) = $0 { .some(data) } else { nil } }
    }
    var forgotten: [URL] { calls.compactMap { if case .forget(let url) = $0 { url } else { nil } } }
}

/// A browser that comes back as the test says.
struct FakeWeb: WebSignIn {
    let server: StandInServer
    var state: @Sendable (String) -> String = { $0 }
    var callback = Account.redirect
    let seen = Seen()

    final class Seen: @unchecked Sendable { var address: URL? }

    func open(_ address: URL, callback expected: URL) async throws -> URL {
        seen.address = address
        let query = URLComponents(url: address, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let value = { (name: String) in query.first { $0.name == name }?.value ?? "" }
        server.allowCode("code-1", nonce: value("nonce"))
        var back = URLComponents(string: callback)!
        back.queryItems = [
            URLQueryItem(name: "code", value: "code-1"),
            URLQueryItem(name: "state", value: state(value("state"))),
        ]
        return back.url!
    }
}

/// A clock that moves only when the test moves it.
final class TestClock: Clock, @unchecked Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (a: Instant, b: Instant) -> Bool { a.offset < b.offset }
    }
    private let lock = NSLock()
    private var time = Instant(offset: .zero)
    private var sleepers: [UUID: (Instant, CheckedContinuation<Void, any Error>)] = [:]
    var now: Instant { lock.withLock { time } }
    var minimumResolution: Duration { .zero }
    var waiting: Int { lock.withLock { sleepers.count } }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (next: CheckedContinuation<Void, any Error>) in
                let cancelled = lock.withLock { () -> Bool in
                    if Task.isCancelled { return true }
                    sleepers[id] = (deadline, next)
                    return false
                }
                if cancelled { next.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            lock.withLock { sleepers.removeValue(forKey: id) }?.1.resume(
                throwing: CancellationError())
        }
    }

    func advance(_ duration: Duration) {
        let due = lock.withLock {
            time = time.advanced(by: duration)
            let due = sleepers.filter { $0.value.0 <= time }
            for id in due.keys { sleepers[id] = nil }
            return due.values.map(\.1)
        }
        for next in due { next.resume() }
    }
}

/// Waits until it holds. The limit only ends a test that would hang.
func until(_ condition: () async -> Bool) async throws {
    let end = ContinuousClock.now + .seconds(60)
    while !(await condition()) {
        try #require(ContinuousClock.now < end, "it did not happen")
        try await Task.sleep(for: .milliseconds(5))
    }
}

struct Rig {
    let server: StandInServer
    let keychain = FakeKeychain()
    let notes = FakeNotes()
    let daemon = FakeDaemon()
    let clock = TestClock()
    let account: Account
    let web: FakeWeb
    let email = "pat@example.com"
    var password: Concealed { Concealed(StandInServer.password) }

    /// Another account over the same stores, as at the next start of the app.
    func restarted() -> Account {
        Account(
            server: AccountServer(loopback: server.address, clientID: StandInServer.clientID)!,
            policy: daemon,
            tokenStore: keychain, signOutNotes: notes, webSignIn: web, clock: clock, random: { 0 })
    }

    init(web change: (inout FakeWeb) -> Void = { _ in }) throws {
        let server = try StandInServer()
        var web = FakeWeb(server: server)
        change(&web)
        self.server = server
        self.web = web
        account = Account(
            server: AccountServer(loopback: server.address, clientID: StandInServer.clientID)!,
            policy: daemon,
            tokenStore: keychain, signOutNotes: notes, webSignIn: web, clock: clock,
            now: { Date(timeIntervalSince1970: 1000) }, random: { 0 })
    }

    func signIn() async throws {
        server.addAccount(email)
        _ = try await account.signIn(email: email, password: password)
    }
}

func problem(_ body: () async throws -> some Sendable) async -> AccountProblem? {
    do {
        _ = try await body()
        return nil
    } catch {
        return error as? AccountProblem
    }
}
