import AviaryConfig
import AviaryCredentials
import AviaryGateway
import AviaryKit
import AviaryStorage
import AviaryTestSupport
import Foundation
import Testing

@testable import aviaryd

/// What the person's answer about a key becomes: a message to av-injector and, for "always", a
/// row that the next run reads.
@Suite struct KeyQuestionsTests {
    private static let run = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!
    private static let question = GatewayKeyQuestion(
        ts: 1, id: 7, slot: "github", host: "api.github.com", method: "GET", path: "/user")

    private final class Pusher: RunGatewayPushing {
        let sent = Shared<[GatewayKeyAnswer]>([])
        func push(allowRule: GatewayRule, run: RunID) async throws(AviaryError) {}
        func push(keyAnswer: GatewayKeyAnswer, id: UInt64, run: RunID) async throws(AviaryError) {
            guard id == 7 else { return }
            sent.withLock { $0.append(keyAnswer) }
        }
    }

    private static func withStore(_ body: (CredentialStore) async throws -> Void) async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-key-answer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: DataFolder.open(home: home))
        let store = CredentialStore(database: database, secrets: InMemorySecretStore())
        try await set(store)
        try await body(store)
        try await database.close()
    }

    private static func set(_ store: CredentialStore) async throws {
        try await store.set(
            slot: SlotName("github"), label: "GitHub",
            kind: .header(name: "Authorization", format: "Bearer {secret}"),
            hosts: ["api.github.com"], use: KeyUse(variable: "GITHUB_TOKEN"),
            secret: Secret(text: "not-a-real-key-0000"))
    }

    private static func hosts(
        _ store: CredentialStore, _ project: String
    ) async throws -> [String: Set<String>] {
        try await store.allowedHosts(project: project)
    }

    private static func send(
        _ answer: AccessAnswer, _ store: CredentialStore, project: String? = "p1",
        question: GatewayKeyQuestion = question
    ) async -> [GatewayKeyAnswer] {
        let pusher = Pusher()
        await KeyQuestions(
            credentials: store, gateways: pusher, project: { _ in project },
            ask: { _, label, _ in label == "GitHub" ? answer : .deny }, used: { _, _, _ in },
            line: { _ in }
        ).answer(question, run: run)
        return pusher.sent.withLock { $0 }
    }

    @Test func eachAnswerReachesTheGateway() async throws {
        try await Self.withStore { (store) async throws -> Void in
            #expect(await Self.send(.deny, store) == [.refuse])
            #expect(await Self.send(.once, store) == [.once])
            #expect(await Self.send(.session, store) == [.run])
            #expect(try await Self.hosts(store, "p1") == [:])
            #expect(await Self.send(.project, store) == [.run])
            #expect(try await Self.hosts(store, "p1") == ["github": ["api.github.com"]])
            #expect(try await Self.hosts(store, "p2") == [:])
        }
    }

    /// Security negative test: an answer was about one key, so another one in its place asks anew.
    @Test func aReplacedOrRemovedKeyLosesItsAnswers() async throws {
        try await Self.withStore { (store) async throws -> Void in
            _ = await Self.send(.project, store)
            try await Self.set(store)
            #expect(try await Self.hosts(store, "p1") == [:])
            _ = await Self.send(.project, store)
            try await store.remove(slot: SlotName("github"))
            #expect(try await Self.hosts(store, "p1") == [:])
            #expect(await Self.send(.project, store) == [.refuse])
            #expect(try await Self.hosts(store, "p1") == [:])
        }
    }

    /// Security negative test: a question about a host the key does not list is refused unasked.
    @Test func aHostOfNoKeyIsRefused() async throws {
        try await Self.withStore { (store) async throws -> Void in
            var other = Self.question
            other.host = "evil.example"
            #expect(await Self.send(.project, store, question: other) == [.refuse])
            #expect(try await Self.hosts(store, "p1") == [:])
        }
    }
}
