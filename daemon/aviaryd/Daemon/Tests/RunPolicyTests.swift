import AviaryConfig
import AviaryGateway
import AviaryKit
import AviaryStorage
import AviaryTestSupport
import Foundation
import GRDB
import Testing

@testable import aviaryd

// `runPolicy` and `removeRule` (M5 rulings E31 to E34, amendment C16) through the daemon API.
// The gateway is a fake that keeps its rules as `RunGateway` does; the real one is tested in
// `RemoveRuleTests`. Every database and file lives in a temporary folder.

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

/// A gateway that holds rules like `RunGateway` and records what reaches it.
private final class PolicyPusher: RunGatewayPushing {
    let rules: Shared<[RunGateway.LiveRule]>
    let sent = Shared<[String]>([])
    let live: Bool
    let sendError: AviaryError?

    init(start: [GatewayRule], live: Bool = true, sendError: AviaryError? = nil) {
        rules = Shared(start.map { RunGateway.LiveRule(rule: $0, addedDuringRun: false) })
        self.live = live
        self.sendError = sendError
    }

    func push(allowRule: GatewayRule, run: RunID) async throws(AviaryError) {
        if let sendError { throw sendError }
        rules.withLock { $0.append(RunGateway.LiveRule(rule: allowRule, addedDuringRun: true)) }
        sent.withLock { $0.append("add \(allowRule.id)") }
    }

    func push(removeRule id: String, run: RunID) async throws(AviaryError) {
        let refusal: AviaryError? = rules.withLock { rules in
            guard live else { return AviaryError(.invalidState, message: "not running") }
            guard let index = rules.firstIndex(where: { $0.rule.id == id }) else {
                return AviaryError(.notFound, message: "no rule")
            }
            guard rules[index].removable else {
                return AviaryError(.invalidState, message: "cannot be removed")
            }
            rules.remove(at: index)
            return nil
        }
        if let refusal { throw refusal }
        if let sendError { throw sendError }
        sent.withLock { $0.append("remove \(id)") }
    }

    func livePolicy(run: RunID) -> RunGateway.LivePolicy? {
        guard live else { return nil }
        return RunGateway.LivePolicy(
            mode: .allowlist, rules: rules.withLock { $0 }, credentialSlots: ["anthropic"])
    }
}

@Suite struct RunPolicyTests {
    private struct Setup {
        let fixture: ServeFixture
        let pusher: PolicyPusher
        let api: DaemonAPI
        let id: RunID
        let home: URL
        let database: AviaryDatabase
        var path: String { fixture.box.sandbox.webAppPath }
        func text() throws -> String { try String(contentsOfFile: path, encoding: .utf8) }

        func events() async throws -> [Event] {
            try await database.read {
                try Event.fetchAll($0, sql: "SELECT * FROM events ORDER BY id")
            }
        }

        func close() async {
            fixture.remove()
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }
    }

    private static let startRules = [
        GatewayRule(id: "npm", host: "registry.npmjs.org"),
        GatewayRule(id: "claude", host: "api.anthropic.com", credential: "anthropic"),
    ]

    private func setup(
        state: RunState = .running, active: Bool = true, live: Bool = true,
        sendError: AviaryError? = nil, effectiveConfig: RecordJSON? = nil
    ) throws -> Setup {
        let runs = FakeRuns(order: Shared([]))
        let id = FakeRuns.newID()
        if active { runs.active.withLock { $0 = [id] } }
        let fixture = try ServeFixture(
            runs: runs,
            stored: [FakeReader.run(id, state: state, effectiveConfig: effectiveConfig)])
        let pusher = PolicyPusher(start: Self.startRules, live: live, sendError: sendError)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-policy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let database = try AviaryDatabase(folder: DataFolder.open(home: home))
        var services = fixture.services
        services.allow = LiveAllowRules(
            store: services.config, root: ConfigRoot(path: fixture.box.sandbox.root),
            gateways: pusher, database: database)
        return Setup(
            fixture: fixture, pusher: pusher,
            api: DaemonAPI(services: services, state: ServeState()), id: id, home: home,
            database: database)
    }

    private func policy(_ s: Setup, run: RunID? = nil) async -> Result<RunPolicyReply, AviaryError>
    {
        let body = try! XPCEnvelope.encode(RunPolicyRequest(runId: (run ?? s.id).rawValue))
        return decode(RunPolicyReply.self, await raw { s.api.runPolicy(request: body, reply: $0) })
    }

    private func remove(_ s: Setup, _ ruleId: String, run: RunID? = nil) async
        -> Result<RemoveRuleReply, AviaryError>
    {
        let body = try! XPCEnvelope.encode(
            RemoveRuleRequest(runId: (run ?? s.id).rawValue, ruleId: ruleId))
        return decode(
            RemoveRuleReply.self, await raw { s.api.removeRule(request: body, reply: $0) })
    }

    private func add(_ s: Setup, _ id: String, host: String) async
        -> Result<AllowRuleReply, AviaryError>
    {
        let body = try! XPCEnvelope.encode(
            AllowRuleRequest(runId: s.id.rawValue, rule: ConfigRule(host: host, id: id)))
        return decode(AllowRuleReply.self, await raw { s.api.allowRule(request: body, reply: $0) })
    }

    @Test func anAddAndARemovalEachWriteOneEventAndTheFileGoesBack() async throws {
        let s = try setup()
        let before = try s.text()
        _ = try await add(s, "github", host: "api.github.com").get()
        #expect(try s.text() != before)
        let live = try await policy(s).get()
        #expect(live.live && live.networkMode == .allowlist)
        #expect(live.rules.map(\.id) == ["npm", "claude", "github"])
        #expect(live.rules.map(\.removable) == [false, false, true])
        #expect(live.rules.map(\.addedDuringRun) == [false, false, true])
        #expect(live.rules.map(\.hasCredential) == [false, true, false])
        #expect(live.credentialSlots == ["anthropic"])
        #expect(live.agentSkipsPermissions == false)

        let reply = try await remove(s, "github").get()
        #expect(reply.ruleId == "github" && reply.file == s.path)
        #expect(try s.text() == before)
        #expect(s.pusher.sent.withLock { $0 } == ["add github", "remove github"])
        #expect(try await policy(s).get().rules.map(\.id) == ["npm", "claude"])

        let events = try await s.events()
        #expect(
            events.map(\.summary) == ["Rule added: api.github.com", "Rule removed: api.github.com"])
        for event in events {
            #expect(event.kind == .system && event.source == .hostVM && event.trust == .host)
        }
        #expect(
            events[1].attrs
                == .object([
                    "note": .string("rule-removed"), "ruleId": .string("github"),
                    "host": .string("api.github.com"),
                ]))
        #expect(events[0].attrs?.noteValue == "rule-added")
        await s.close()
    }

    /// Security negative tests: a start rule, a credential rule and an unknown id are refused;
    /// the file, the gateway and the events stay as they were.
    @Test func startRulesCredentialRulesAndUnknownIDsAreRefusedAndChangeNothing() async throws {
        let s = try setup()
        let before = try s.text()
        for id in ["npm", "claude"] {
            #expect(failure(await remove(s, id))?.code == .invalidState, Comment(rawValue: id))
        }
        #expect(failure(await remove(s, "nope"))?.code == .notFound)
        #expect(failure(await remove(s, "Bad Id"))?.code == .invalidState)
        #expect(failure(await remove(s, ""))?.code == .invalidState)
        #expect(failure(await remove(s, String(repeating: "a", count: 65)))?.code == .invalidState)
        #expect(try s.text() == before)
        #expect(s.pusher.sent.withLock { $0 }.isEmpty)
        #expect(try await s.events().isEmpty)
        await s.close()
    }

    /// Review L6: an add and a remove at once, many times, lose no edit of the project file.
    @Test func concurrentAddsAndRemovalsLoseNoRuleInTheFile() async throws {
        for round in 0..<6 {
            let s = try setup()
            let old = (0..<6).map { "old\(round)x\($0)" }
            let new = (0..<6).map { "new\(round)x\($0)" }
            for id in old { _ = try await add(s, id, host: "\(id).example.com").get() }
            await withTaskGroup(of: Void.self) { group in
                for id in old { group.addTask { _ = await self.remove(s, id) } }
                for id in new {
                    group.addTask { _ = await self.add(s, id, host: "\(id).example.com") }
                }
            }
            let text = try s.text()
            for id in new { #expect(text.contains("\"\(id)\""), "\(id) lost in round \(round)") }
            for id in old { #expect(!text.contains("\"\(id)\""), "\(id) back in round \(round)") }
            let live = try await policy(s).get().rules.map(\.id)
            #expect(Set(live) == Set(["npm", "claude"] + new))
            await s.close()
        }
    }

    @Test func aSecondRemovalOfTheSameIDIsRefused() async throws {
        let s = try setup()
        _ = try await add(s, "github", host: "api.github.com").get()
        _ = try await remove(s, "github").get()
        #expect(failure(await remove(s, "github"))?.code == .notFound)
        #expect(try await s.events().count == 2)
        await s.close()
    }

    @Test func aRunThatIsNotLiveRemovesNothing() async throws {
        for (state, active, live) in [
            (RunState.interrupted, false, false), (.running, false, false), (.running, true, false),
        ] {
            let s = try setup(state: state, active: active, live: live)
            let before = try s.text()
            #expect(failure(await remove(s, "npm"))?.code == .invalidState)
            #expect(failure(await remove(s, "github"))?.code != nil)
            #expect(try s.text() == before)
            #expect(try await s.events().isEmpty)
            await s.close()
        }
    }

    @Test func aMissingRunIsNotFoundForBothCalls() async throws {
        let s = try setup()
        let other = FakeRuns.newID()
        #expect(failure(await policy(s, run: other))?.code == .notFound)
        #expect(failure(await remove(s, "npm", run: other))?.code == .notFound)
        let body = try XPCEnvelope.encode(RunPolicyRequest(runId: "../x"))
        let result = decode(
            RunPolicyReply.self, await raw { s.api.runPolicy(request: body, reply: $0) })
        #expect(failure(result)?.code == .notFound)
        await s.close()
    }

    /// A removal whose send fails is an error; the gateway has failed closed, so the run goes on
    /// without the rule and without a second attempt, and no event claims the removal.
    @Test func aFailedSendFailsTheRemovalAndWritesNoEvent() async throws {
        let s = try setup(sendError: AviaryError(.internal, message: "helper did not take it"))
        // The add also fails here: seed an added rule directly.
        s.pusher.rules.withLock {
            $0.append(
                RunGateway.LiveRule(
                    rule: GatewayRule(id: "x", host: "x.example"), addedDuringRun: true))
        }
        let before = try s.text()
        #expect(failure(await remove(s, "x"))?.code == .internal)
        #expect(try s.text() == before)
        #expect(try await s.events().isEmpty)
        await s.close()
    }

    @Test func aLiveReplyHoldsNoSecretPlaceholderOrHeaderFormat() async throws {
        let s = try setup()
        let reply = try await policy(s).get()
        let text = String(decoding: try JSONEncoder().encode(reply), as: UTF8.self)
        for forbidden in [
            "secret", "placeholder", "avx_ph_", "x-api-key", "authorization", "prefix", "format",
        ] {
            #expect(!text.lowercased().contains(forbidden), Comment(rawValue: forbidden))
        }
        #expect(text.contains("anthropic"))
        await s.close()
    }

    @Test func anEndedRunReadsItsStoredConfigurationAndAddedRules() async throws {
        let config: RecordJSON = .object([
            "run": .object([
                "network": .object([
                    "allow": .array([
                        .object([
                            "id": .string("claude"), "host": .string("api.anthropic.com"),
                            "port": .int(443), "methods": .array([.string("POST")]),
                            "paths": .array([.string("/v1/**")]),
                            "credential": .string("anthropic"),
                            "header": .string("x-api-key"), "secret": .string("SHOULD-NOT-APPEAR"),
                        ]),
                        .object(["id": .string("npm"), "host": .string("registry.npmjs.org")]),
                    ])
                ])
            ])
        ])
        let s = try setup(state: .completed, active: false, live: false, effectiveConfig: config)
        try await s.database.write { db in
            for (note, id, host) in [
                ("rule-added", "github", "api.github.com"), ("rule-added", "pypi", "pypi.org"),
                ("rule-removed", "pypi", "pypi.org"),
            ] {
                try db.appendEvent(
                    Event(
                        runId: s.id, id: 0, ts: 1, kind: .system, source: .hostVM, trust: .host,
                        summary: note, status: .ok,
                        attrs: .object([
                            "note": .string(note), "ruleId": .string(id), "host": .string(host),
                        ])))
            }
        }
        let reply = try await policy(s).get()
        #expect(!reply.live)
        #expect(reply.profile == "strict" && reply.networkMode == .allowlist)
        #expect(reply.rules.map(\.id) == ["claude", "npm", "github"])
        #expect(reply.rules[0].port == 443 && reply.rules[0].methods == ["POST"])
        #expect(reply.rules[0].hasCredential && !reply.rules[1].hasCredential)
        #expect(reply.rules.map(\.addedDuringRun) == [false, false, true])
        #expect(reply.rules.allSatisfy { !$0.removable })
        #expect(reply.credentialSlots == ["anthropic"])
        let text = String(decoding: try JSONEncoder().encode(reply), as: UTF8.self)
        #expect(!text.contains("SHOULD-NOT-APPEAR") && !text.contains("x-api-key"))
        #expect(failure(await remove(s, "github"))?.code == .invalidState)
        await s.close()
    }

    @Test func removingTheOnlyRuleOfAFileLeavesAnEmptyList() throws {
        let text = "run:\n  network:\n    allow:\n      - {\"host\":\"a.example\",\"id\":\"a\"}\n"
        let out = try AllowRuleFile.removing(id: "a", from: text, path: "/p.yaml")
        #expect(out == "run:\n  network:\n    allow: []\n")
        #expect(try AllowRuleFile.removing(id: "b", from: text, path: "/p.yaml") == nil)
        // A rule written by hand in block form is not touched.
        let block = "run:\n  network:\n    allow:\n      - id: a\n        host: a.example\n"
        #expect(throws: AviaryError.self) {
            try AllowRuleFile.removing(id: "a", from: block, path: "/p.yaml")
        }
    }
}

extension RecordJSON {
    fileprivate var noteValue: String? {
        if case .object(let members) = self, case .string(let note)? = members["note"] {
            return note
        }
        return nil
    }
}
