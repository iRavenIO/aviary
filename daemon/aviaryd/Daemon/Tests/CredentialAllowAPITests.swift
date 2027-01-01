import AviaryConfig
import AviaryCredentials
import AviaryGateway
import AviaryKit
import AviaryRuns
import AviaryStorage
import AviaryTestSupport
import Darwin
import Foundation
import Testing

@testable import aviaryd

// The credential methods and Allow of the daemon API. Secrets live in
// the in-memory store only: no test touches the Keychain, the real `~/.aviary` or the data
// folder. No gateway runs: the push goes to a fake.

/// Calls one API method in process and waits for its raw reply.
private func raw(_ call: (@escaping @Sendable (Data?, Data?) -> Void) -> Void) async
    -> (Data?, Data?)
{
    await withCheckedContinuation { continuation in
        call { payload, error in continuation.resume(returning: (payload, error)) }
    }
}

private func decode<T: Decodable>(_ type: T.Type, _ reply: (Data?, Data?)) -> Result<
    T, AviaryError
> {
    do {
        return .success(try XPCEnvelope.decodeReply(T.self, payload: reply.0, error: reply.1))
    } catch {
        return .failure(error)
    }
}

private func failure<T>(_ result: Result<T, AviaryError>) -> AviaryError? {
    if case .failure(let error) = result { return error }
    return nil
}

/// A fake gateway pusher: records each push, or fails.
final class FakeGatewayPusher: RunGatewayPushing {
    let pushed = Shared<[String]>([])
    let error: AviaryError?

    init(error: AviaryError? = nil) { self.error = error }

    func push(allowRule: GatewayRule, run: RunID) async throws(AviaryError) {
        if let error { throw error }
        pushed.withLock { $0.append("\(run.rawValue) \(allowRule.id) \(allowRule.host)") }
    }
}

/// The credential store of one test, over a temporary database and the in-memory secrets.
private final class CredentialBox: Sendable {
    let home: URL
    let database: AviaryDatabase
    let secrets = InMemorySecretStore()
    let store: CredentialStore

    init() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-credapi-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        database = try AviaryDatabase(folder: DataFolder.open(home: home))
        store = CredentialStore(database: database, secrets: secrets)
    }

    func remove() async {
        try? await database.close()
        try? FileManager.default.removeItem(at: home)
    }
}

@Suite struct CredentialAPITests {
    static let secretText = "sk-live-Q7cR2v9ZsecretVALUE"
    static var secret: Data { Data(secretText.utf8) }

    private func api(_ fixture: ServeFixture, _ box: CredentialBox) -> DaemonAPI {
        var services = fixture.services
        services.credentials = StoredCredentials(store: box.store)
        return DaemonAPI(services: services, state: ServeState())
    }

    private func request(
        slot: String = "anthropic", kind: CredentialKindName = .header,
        header: String? = "x-api-key", format: String? = nil,
        hosts: [String] = ["api.anthropic.com"], prefix: String? = "sk-ant-"
    ) -> Data {
        try! XPCEnvelope.encode(
            SetCredentialRequest(
                slot: slot, label: "Anthropic", kind: kind, header: header, format: format,
                hosts: hosts, placeholderPrefix: prefix))
    }

    /// True when neither the reply nor its error holds the secret, as text or as bytes.
    private func free(_ reply: (Data?, Data?)) -> Bool {
        for part in [reply.0, reply.1].compactMap({ $0 })
        where part.range(of: Self.secret) != nil {
            return false
        }
        return true
    }

    @Test func aKeyOfThePersonKeepsItsVariableAndRefusesOneOfAnAgent() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let box = try CredentialBox()
        var services = fixture.services
        services.credentials = StoredCredentials(store: box.store)
        services.agentCredentials = { _ in
            [
                RunAgentCredential(
                    slot: "anthropic", hosts: ["api.anthropic.com"],
                    choices: [
                        .init(
                            id: "api-key", environment: "ANTHROPIC_API_KEY", header: "x-api-key",
                            format: "{secret}")
                    ])
            ]
        }
        let api = DaemonAPI(services: services, state: ServeState())
        func store(_ variable: String?, projects: [String]?) async throws -> Result<
            CredentialSummary, AviaryError
        > {
            let request = try XPCEnvelope.encode(
                SetCredentialRequest(
                    slot: "github", label: "GitHub", kind: .header, header: "authorization",
                    format: "Bearer {secret}", hosts: ["github.com"], variable: variable,
                    projects: projects))
            let reply = await raw {
                api.setCredential(request: request, secret: Self.secret, reply: $0)
            }
            #expect(free(reply))
            return decode(CredentialSummary.self, reply)
        }
        #expect(failure(try await store("ANTHROPIC_API_KEY", projects: nil)) != nil)
        #expect(failure(try await store("PATH", projects: nil)) != nil)
        #expect(failure(try await store(nil, projects: ["p1"])) != nil)
        #expect(try await box.store.list().isEmpty)
        let kept = try await store("GITHUB_TOKEN", projects: ["p1"]).get()
        #expect(kept.variable == "GITHUB_TOKEN" && kept.projects == ["p1"])
    }

    @Test func setListAndRemoveInProcess() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let box = try CredentialBox()
        let api = api(fixture, box)

        let set = await raw {
            api.setCredential(request: request(), secret: Self.secret, reply: $0)
        }
        #expect(free(set))
        let summary = try decode(CredentialSummary.self, set).get()
        #expect(summary.slot == "anthropic")
        #expect(summary.kind == .header)
        #expect(summary.header == "x-api-key")
        #expect(summary.formatPrefix == "")
        #expect(summary.placeholderPrefix == "sk-ant-")
        #expect(summary.hasSecret)

        let basic = await raw {
            api.setCredential(
                request: request(
                    slot: "git", kind: .basic, header: nil, hosts: ["github.com"], prefix: nil),
                secret: Data("user:token".utf8), reply: $0)
        }
        #expect(try decode(CredentialSummary.self, basic).get().placeholderPrefix == "avx_ph_")

        let listed = await raw { api.listCredentials(reply: $0) }
        #expect(free(listed))
        let all = try decode([CredentialSummary].self, listed).get()
        #expect(all.map(\.slot) == ["anthropic", "git"])
        #expect(all[1].kind == .basic)
        #expect(all[1].header == "authorization")

        let removed = await raw { api.removeCredential(slot: "anthropic", reply: $0) }
        #expect(try decode(CredentialRemoved.self, removed).get().slot == "anthropic")
        let after = try decode(
            [CredentialSummary].self, await raw { api.listCredentials(reply: $0) }
        )
        .get()
        #expect(after.map(\.slot) == ["git"])
        #expect(box.secrets.slots.map(\.rawValue) == ["git"])

        let again = await raw { api.removeCredential(slot: "anthropic", reply: $0) }
        #expect(failure(decode(CredentialRemoved.self, again))?.code == .notFound)
        await box.remove()
    }

    /// Security negative test: no refusal echoes the secret, and nothing is stored. Each
    /// request is bad in one way; the secret is the same printable value throughout, except
    /// where the secret itself is the fault.
    @Test func refusalsNeverCarryTheSecretAndStoreNothing() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let box = try CredentialBox()
        let api = api(fixture, box)

        let bad: [(Data, Data)] = [
            (request(slot: "Bad Slot"), Self.secret),
            (request(slot: "root-0123456789abcdef"), Self.secret),
            (request(slot: String(repeating: "a", count: 65)), Self.secret),
            (request(hosts: []), Self.secret),
            (request(hosts: ["169.254.169.254"]), Self.secret),
            (request(hosts: ["localhost"]), Self.secret),
            (request(header: nil), Self.secret),
            (request(header: "host"), Self.secret),
            (request(header: "Content-Length"), Self.secret),
            (request(header: "transfer-encoding"), Self.secret),
            (request(header: "proxy-authorization"), Self.secret),
            (request(format: "Bearer"), Self.secret),
            (request(kind: .basic, header: "x"), Self.secret),
            (request(prefix: "bad prefix"), Self.secret),
            (Data("{not json".utf8), Self.secret),
            (Data(count: DaemonAPI.Limit.credentialRequestBytes + 1), Self.secret),
            // The secret itself is bad: a control character, empty, too long.
            (request(), Self.secret + Data("\n".utf8)),
            (request(), Data()),
            (request(), Self.secret + Data(count: Secret.maximumBytes)),
        ]
        for (index, (body, secret)) in bad.enumerated() {
            let reply = await raw { api.setCredential(request: body, secret: secret, reply: $0) }
            #expect(free(reply))
            let error = failure(decode(CredentialSummary.self, reply))
            #expect(error != nil, "case \(index)")
            #expect(error?.message.contains(Self.secretText) == false)
        }
        #expect(box.secrets.slots.isEmpty)
        #expect(try await box.store.list().isEmpty)
        let bad2 = await raw { api.removeCredential(slot: "../etc", reply: $0) }
        #expect(failure(decode(CredentialRemoved.self, bad2))?.code == .invalidState)
        await box.remove()
    }

    /// Security negative test: a failing Keychain write is reported without the secret, and
    /// leaves no row.
    @Test func aFailingSecretWriteCarriesNoSecret() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let box = try CredentialBox()
        box.secrets.failures = .init(write: true)
        let api = api(fixture, box)
        let reply = await raw {
            api.setCredential(request: request(), secret: Self.secret, reply: $0)
        }
        #expect(free(reply))
        #expect(failure(decode(CredentialSummary.self, reply)) != nil)
        box.secrets.failures = .init()
        #expect(try await box.store.list().isEmpty)
        await box.remove()
    }

    /// With no credential service (the default), each method answers with an error.
    @Test func theDefaultServiceRefuses() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let api = DaemonAPI(services: fixture.services, state: ServeState())
        let reply = await raw {
            api.setCredential(request: request(), secret: Self.secret, reply: $0)
        }
        #expect(free(reply))
        #expect(failure(decode(CredentialSummary.self, reply)) != nil)
    }

    // MARK: Over XPC

    private func serve(_ fixture: ServeFixture, _ services: ServeServices, policy: PeerPolicy)
        async throws -> RunningServe
    {
        let ready = Shared<DaemonListener?>(nil)
        let environment = ServeEnvironment(
            makeServices: { _ in services }, policy: { policy }, target: { _ in .anonymous },
            ready: { listener in ready.withLock { $0 = listener } })
        let runner = fixture.runner(environment)
        let arguments = fixture.arguments
        let task = Task { await runner.run(arguments) }
        for _ in 0..<500 {
            if let listener = ready.withLock({ $0 }) {
                return RunningServe(task: task, listener: listener)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        task.cancel()
        throw AviaryError(.internal, message: "serve did not open its listener")
    }

    @Test func theCredentialAndAllowMethodsAnswerOverXPC() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let box = try CredentialBox()
        var services = fixture.services
        services.credentials = StoredCredentials(store: box.store)
        let serving = try await serve(fixture, services, policy: .debug())
        let client = serving.connection()
        let request = try XPCEnvelope.decode(SetCredentialRequest.self, from: request())
        let summary = try await client.setCredential(request, secret: Self.secret)
        #expect(summary.slot == "anthropic")
        #expect(try await client.listCredentials().map(\.slot) == ["anthropic"])
        #expect(try await client.removeCredential("anthropic").slot == "anthropic")
        #expect(try await client.listCredentials().isEmpty)
        // Allow reaches the daemon; the run does not exist.
        await #expect(throws: AviaryError.self) {
            _ = try await client.allowRule(
                AllowRuleRequest(
                    runId: FakeRuns.newID().rawValue,
                    rule: ConfigRule(host: "example.com", id: "x")))
        }
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
        await box.remove()
    }

    /// Security negative test: the peer check applies to the new methods. A peer the
    /// policy refuses gets no answer, and nothing is stored.
    @Test func aPeerThePolicyRefusesReachesNoCredentialMethod() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let box = try CredentialBox()
        var services = fixture.services
        services.credentials = StoredCredentials(store: box.store)
        let pusher = FakeGatewayPusher()
        services.allow = LiveAllowRules(
            store: services.config, root: ConfigRoot(path: fixture.box.sandbox.root),
            gateways: pusher)
        let serving = try await serve(
            fixture, services, policy: .sameUser(uid: geteuid() &+ 1))
        let client = serving.connection()
        let request = try XPCEnvelope.decode(SetCredentialRequest.self, from: request())
        await #expect(throws: (any Error).self) {
            _ = try await client.setCredential(request, secret: Self.secret)
        }
        await #expect(throws: (any Error).self) { _ = try await client.listCredentials() }
        await #expect(throws: (any Error).self) { _ = try await client.removeCredential("a") }
        await #expect(throws: (any Error).self) {
            _ = try await client.allowRule(
                AllowRuleRequest(
                    runId: FakeRuns.newID().rawValue,
                    rule: ConfigRule(host: "example.com", id: "x")))
        }
        #expect(box.secrets.slots.isEmpty)
        #expect(pusher.pushed.withLock { $0 }.isEmpty)
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
        await box.remove()
    }
}

@Suite struct AllowAPITests {
    private struct Setup {
        let fixture: ServeFixture
        let pusher: FakeGatewayPusher
        let api: DaemonAPI
        let id: RunID
        var path: String { fixture.box.sandbox.webAppPath }
        func text() throws -> String { try String(contentsOfFile: path, encoding: .utf8) }
    }

    private func setup(
        state: RunState = .running, active: Bool = true, push error: AviaryError? = nil
    ) throws -> Setup {
        let runs = FakeRuns(order: Shared([]))
        let id = FakeRuns.newID()
        if active { runs.active.withLock { $0 = [id] } }
        let fixture = try ServeFixture(runs: runs, stored: [FakeReader.run(id, state: state)])
        let pusher = FakeGatewayPusher(error: error)
        var services = fixture.services
        services.allow = LiveAllowRules(
            store: services.config, root: ConfigRoot(path: fixture.box.sandbox.root),
            gateways: pusher)
        return Setup(
            fixture: fixture, pusher: pusher,
            api: DaemonAPI(services: services, state: ServeState()), id: id)
    }

    private func allow(_ setup: Setup, _ rule: ConfigRule, run: RunID? = nil) async
        -> Result<AllowRuleReply, AviaryError>
    {
        let body = try! XPCEnvelope.encode(
            AllowRuleRequest(runId: (run ?? setup.id).rawValue, rule: rule))
        return decode(
            AllowRuleReply.self, await raw { setup.api.allowRule(request: body, reply: $0) })
    }

    @Test func aGoodRuleIsPushedThenSaved() async throws {
        let setup = try setup()
        defer { setup.fixture.remove() }
        let before = try setup.text()
        let rule = ConfigRule(
            host: "api.github.com", id: "github", methods: ["GET"], paths: ["/repos/**"])
        let reply = try await allow(setup, rule).get()
        #expect(reply.ruleId == "github")
        #expect(reply.file == setup.path)
        #expect(
            setup.pusher.pushed.withLock { $0 } == ["\(setup.id.rawValue) github api.github.com"])
        let after = try setup.text()
        #expect(
            after.hasPrefix(before.components(separatedBy: "        paths:\n          - /**\n")[0]))
        #expect(after.contains("api.github.com"))
        // Every line of the old text is still there, in order.
        let old = before.split(separator: "\n", omittingEmptySubsequences: false)
        let new = after.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(new.count == old.count + 1)
        #expect(Array(new.filter { !$0.contains("api.github.com") }) == old)
    }

    /// Security negative tests: each rule is refused before any push or write.
    @Test func badRulesAreRefusedBeforeAnyPushOrWrite() async throws {
        let setup = try setup()
        defer { setup.fixture.remove() }
        let before = try setup.text()
        let bad: [ConfigRule] = [
            ConfigRule(host: "Not A Host", id: "a"),
            ConfigRule(host: "169.254.169.254", id: "a"),
            ConfigRule(host: "127.0.0.1", id: "a"),
            ConfigRule(host: "localhost", id: "a"),
            ConfigRule(host: "x.localhost", id: "a"),
            ConfigRule(host: "*.com", id: "a"),
            ConfigRule(host: "*", id: "a"),
            ConfigRule(credential: "anthropic", host: "api.anthropic.com", id: "a"),
            ConfigRule(host: "example.com", id: "a", schema: "s"),
            ConfigRule(host: "example.com", id: nil),
            ConfigRule(host: "example.com", id: "Bad Id"),
            ConfigRule(host: "example.com", id: "a", methods: ["CONNECT"]),
            ConfigRule(host: "example.com", id: "a", paths: ["no-slash"]),
            ConfigRule(host: "example.com", id: "a", paths: ["/a b"]),
            ConfigRule(host: "example.com", id: "a", port: 0),
            ConfigRule(host: "example.com", id: "a", protocol: .tcp),
            // A duplicate id: caught by the whole-file checks, still before the push.
            ConfigRule(host: "example.com", id: "npm"),
        ]
        for rule in bad {
            let result = await allow(setup, rule)
            #expect(failure(result) != nil, "\(rule)")
        }
        #expect(setup.pusher.pushed.withLock { $0 }.isEmpty)
        #expect(try setup.text() == before)
    }

    @Test func aMissingRunIsNotFound() async throws {
        let setup = try setup()
        defer { setup.fixture.remove() }
        let result = await allow(
            setup, ConfigRule(host: "example.com", id: "a"), run: FakeRuns.newID())
        #expect(failure(result)?.code == .notFound)
        #expect(setup.pusher.pushed.withLock { $0 }.isEmpty)
    }

    @Test func aRunThatIsNotRunningIsRefused() async throws {
        for (state, active) in [(RunState.paused, false), (.running, false)] {
            let setup = try setup(state: state, active: active)
            defer { setup.fixture.remove() }
            let before = try setup.text()
            let result = await allow(setup, ConfigRule(host: "example.com", id: "a"))
            #expect(failure(result)?.code == .invalidState)
            #expect(setup.pusher.pushed.withLock { $0 }.isEmpty)
            #expect(try setup.text() == before)
        }
    }

    /// A push that fails leaves the project file as it was.
    @Test func aFailingPushLeavesTheFile() async throws {
        let setup = try setup(push: AviaryError(.invalidState, message: "gateway gone"))
        defer { setup.fixture.remove() }
        let before = try setup.text()
        let result = await allow(setup, ConfigRule(host: "example.com", id: "a"))
        #expect(failure(result)?.message == "gateway gone")
        #expect(try setup.text() == before)
    }

    @Test func theDefaultPusherRefuses() async throws {
        let id = FakeRuns.newID()
        do {
            try await NoRunGateway().push(
                allowRule: GatewayRule(id: "a", host: "example.com"), run: id)
            Issue.record("the push was taken")
        } catch {
            #expect(error.code == .invalidState)
        }
    }
}

/// The text edit of Allow, without the daemon.
@Suite struct AllowRuleFileTests {
    private let rule = ConfigRule(host: "example.com", id: "ex")
    private let line = #"{"host":"example.com","id":"ex"}"#

    @Test func appendsToABlockList() throws {
        let text = """
            schema: 1
            run:
              network:
                allow:
                  - id: npm
                    host: registry.npmjs.org
                    # a comment
              changes: {}
            """
        let out = try AllowRuleFile.adding(rule, to: text, path: "/p")
        #expect(out.contains("      - id: npm\n        host: registry.npmjs.org\n"))
        // The new item follows the last content line of the last item; a trailing comment
        // stays where it was.
        #expect(out.contains("registry.npmjs.org\n      - \(line)\n        # a comment\n"))
    }

    @Test func addsTheSectionWhenRunIsMissing() throws {
        let out = try AllowRuleFile.adding(rule, to: "schema: 1\n", path: "/p")
        #expect(out == "schema: 1\nrun:\n  network:\n    allow:\n      - \(line)\n")
    }

    @Test func fillsANullAllow() throws {
        let out = try AllowRuleFile.adding(
            rule, to: "schema: 1\nrun:\n  network:\n    allow:\n", path: "/p")
        #expect(out.contains("    allow:\n      - \(line)"))
    }

    @Test func refusesAFlowList() {
        #expect(throws: AviaryError.self) {
            _ = try AllowRuleFile.adding(
                rule, to: "schema: 1\nrun:\n  network:\n    allow: []\n", path: "/p")
        }
    }
}
