import AviaryConfig
import AviaryGateway
import AviaryImages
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
    let mode = Shared<GatewayMode>(.allowlist)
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

    func push(setMode: GatewayMode, run: RunID) async throws(AviaryError) -> GatewayMode {
        guard live else { throw AviaryError(.invalidState, message: "not running") }
        if let sendError { throw sendError }
        sent.withLock { $0.append("mode \(setMode.rawValue)") }
        return mode.withLock { current in
            defer { current = setMode }
            return current
        }
    }

    func livePolicy(run: RunID) -> RunGateway.LivePolicy? {
        guard live else { return nil }
        return RunGateway.LivePolicy(
            mode: mode.withLock { $0 }, rules: rules.withLock { $0 }, credentialSlots: ["anthropic"]
        )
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
        sendError: AviaryError? = nil, effectiveConfig: RecordJSON? = nil,
        agentOptions: AgentModelOptions = .none, networkMode: NetworkMode = .allowlist,
        profile: String = "strict"
    ) throws -> Setup {
        let runs = FakeRuns(order: Shared([]))
        let id = FakeRuns.newID()
        if active { runs.active.withLock { $0 = [id] } }
        var stored = FakeReader.run(id, state: state, effectiveConfig: effectiveConfig)
        stored.networkMode = networkMode
        stored.profile = profile
        let fixture = try ServeFixture(runs: runs, stored: [stored])
        let pusher = PolicyPusher(start: Self.startRules, live: live, sendError: sendError)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-policy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let database = try AviaryDatabase(folder: DataFolder.open(home: home))
        var services = fixture.services
        services.allow = LiveAllowRules(
            store: services.config, root: ConfigRoot(path: fixture.box.sandbox.root),
            gateways: pusher, database: database, agentOptions: { _ in agentOptions })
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
        #expect(live.agentPermissionMode == .ask && live.networkModeChangeable)
        #expect(!live.agentPermissionsFixedByOpenMode)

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

    private func setMode(_ s: Setup, _ mode: NetworkMode, run: RunID? = nil) async
        -> Result<SetNetworkModeReply, AviaryError>
    {
        let body = try! XPCEnvelope.encode(
            SetNetworkModeRequest(runId: (run ?? s.id).rawValue, mode: mode))
        return decode(
            SetNetworkModeReply.self, await raw { s.api.setNetworkMode(request: body, reply: $0) })
    }

    private func permissions(_ s: Setup, _ mode: AgentPermissionMode, run: RunID? = nil) async
        -> Result<SetAgentPermissionsReply, AviaryError>
    {
        let body = try! XPCEnvelope.encode(
            SetAgentPermissionsRequest(runId: (run ?? s.id).rawValue, mode: mode))
        return decode(
            SetAgentPermissionsReply.self,
            await raw { s.api.setAgentPermissions(request: body, reply: $0) })
    }

    @Test func aModeSwitchShowsInThePolicyAndWritesOneEventAndNoFile() async throws {
        let s = try setup()
        let before = try s.text()
        #expect(try await policy(s).get().networkMode == .allowlist)
        #expect(try await setMode(s, .open).get().mode == .open)
        let reply = try await policy(s).get()
        #expect(reply.networkMode == .open && reply.networkModeChangeable)
        #expect(try s.text() == before)
        let events = try await s.events()
        #expect(events.count == 1 && events[0].kind == .system && events[0].source == .hostVM)
        #expect(
            events[0].attrs
                == .object([
                    "note": .string("mode-changed"), "from": .string("allowlist"),
                    "to": .string("open"),
                ]))
        #expect(s.pusher.sent.withLock { $0 } == ["mode open"])
        await s.close()
    }

    /// Amendment C65: a switch to blocked and back writes one event each, with the modes.
    @Test func aSwitchToBlockedAndBackWritesItsEvents() async throws {
        let s = try setup()
        #expect(try await setMode(s, .blocked).get().mode == .blocked)
        #expect(try await policy(s).get().networkMode == .blocked)
        #expect(try await setMode(s, .allowlist).get().mode == .allowlist)
        let events = try await s.events()
        #expect(events.count == 2)
        #expect(
            events.map(\.summary) == [
                "Network mode: allowlist to blocked", "Network mode: blocked to allowlist",
            ])
        #expect(
            events[0].attrs
                == .object([
                    "note": .string("mode-changed"), "from": .string("allowlist"),
                    "to": .string("blocked"),
                ]))
        #expect(s.pusher.sent.withLock { $0 } == ["mode blocked", "mode allowlist"])
        await s.close()
    }

    /// Security negative tests: a run that is not live, an unknown run, a failed send and an
    /// unknown mode change nothing and write no event.
    @Test func aModeSwitchIsRefusedWhereItShould() async throws {
        for (state, active, live) in [
            (RunState.interrupted, false, false), (.running, false, false), (.running, true, false),
        ] {
            let s = try setup(state: state, active: active, live: live)
            #expect(failure(await setMode(s, .open))?.code == .invalidState)
            #expect(try await s.events().isEmpty)
            await s.close()
        }
        let s = try setup()
        #expect(failure(await setMode(s, .open, run: FakeRuns.newID()))?.code == .notFound)
        let bad = Data(#"{"runId":"\#(s.id.rawValue)","mode":"wide"}"#.utf8)
        let result = decode(
            SetNetworkModeReply.self, await raw { s.api.setNetworkMode(request: bad, reply: $0) })
        #expect(failure(result) != nil)
        #expect(s.pusher.sent.withLock { $0 }.isEmpty)
        #expect(try await s.events().isEmpty)
        await s.close()

        let broken = try setup(sendError: AviaryError(.internal, message: "helper died"))
        #expect(failure(await setMode(broken, .open))?.code == .internal)
        #expect(try await broken.events().isEmpty)
        await broken.close()
    }

    @Test func theAgentPermissionIsSavedForTheProjectAndWritesOneEvent() async throws {
        let s = try setup()
        #expect(try await policy(s).get().agentPermissionMode == .ask)
        let reply = try await permissions(s, .skip).get()
        #expect(reply.mode == .skip && !reply.fixedByOpenMode)
        #expect(try s.text().contains("skipPermissions: true"))
        #expect(try await policy(s).get().agentPermissionMode == .skip)
        _ = try await permissions(s, .ask).get()
        #expect(try s.text().contains("skipPermissions: false"))
        #expect(!(try s.text().contains("skipPermissions: true")))
        #expect(try await policy(s).get().agentPermissionMode == .ask)
        let events = try await s.events()
        #expect(events.count == 2)
        #expect(events[0].attrs?.noteValue == "agent-permissions-changed")
        await s.close()
    }

    /// Security negative tests: `acceptEdits` and an unknown value are refused, the file and
    /// the events stay as they were, and an unknown run is not found.
    @Test func anUnsupportedPermissionIsRefusedAndChangesNothing() async throws {
        let s = try setup()
        let before = try s.text()
        let refused = failure(await permissions(s, .acceptEdits))
        #expect(refused?.code == .invalidState && refused?.message.contains("acceptEdits") == true)
        let bad = Data(#"{"runId":"\#(s.id.rawValue)","mode":"yolo"}"#.utf8)
        let result = decode(
            SetAgentPermissionsReply.self,
            await raw { s.api.setAgentPermissions(request: bad, reply: $0) })
        #expect(failure(result) != nil)
        #expect(failure(await permissions(s, .skip, run: FakeRuns.newID()))?.code == .notFound)
        #expect(try s.text() == before)
        #expect(try await s.events().isEmpty)
        await s.close()
    }

    @Test func aPermissionChangeAndRuleEditsAtOnceLoseNeither() async throws {
        for round in 0..<4 {
            let s = try setup()
            await withTaskGroup(of: Void.self) { group in
                for index in 0..<4 {
                    group.addTask {
                        _ = await self.add(s, "r\(round)x\(index)", host: "r\(index).example.com")
                    }
                }
                group.addTask { _ = await self.permissions(s, .skip) }
            }
            let text = try s.text()
            #expect(text.contains("skipPermissions: true"), "round \(round)")
            for index in 0..<4 { #expect(text.contains("\"r\(round)x\(index)\"")) }
            await s.close()
        }
    }

    @Test func thePermissionFileEditsEveryLayoutOrRefuses() throws {
        func set(_ text: String, _ on: Bool) throws -> String {
            try AgentPermissionFile.setting(skipPermissions: on, in: text, path: "/p.yaml")
        }
        #expect(try set("", true) == "run:\n  agent:\n    skipPermissions: true\n")
        #expect(
            try set("name: x\nrun:\n  profile: strict\n", true)
                == "name: x\nrun:\n  agent:\n    skipPermissions: true\n  profile: strict\n")
        #expect(
            try set("run:\n  agent:\n    args: [a]\n", true)
                == "run:\n  agent:\n    skipPermissions: true\n    args: [a]\n")
        #expect(
            try set("run:\n  agent:\n    skipPermissions: false # why\n", true)
                == "run:\n  agent:\n    skipPermissions: true # why\n")
        #expect(throws: AviaryError.self) { try set("run: {agent: {}}\n", true) }
        #expect(throws: AviaryError.self) {
            try set("run:\n  agent:\n    skipPermissions: 3\n", true)
        }
    }

    // MARK: Model and effort (amendment C33)

    private static let modelOptions = AgentModelOptions(
        modelArgs: ["--model", "{model}"], models: ["opus", "sonnet"],
        effortArgs: ["--effort", "{effort}"], effortLevels: ["low", "medium", "high"])

    private func model(_ s: Setup, model: String?, effort: String?, run: RunID? = nil) async
        -> Result<SetAgentModelReply, AviaryError>
    {
        let body = try! XPCEnvelope.encode(
            SetAgentModelRequest(runId: (run ?? s.id).rawValue, model: model, effort: effort))
        return decode(
            SetAgentModelReply.self, await raw { s.api.setAgentModel(request: body, reply: $0) })
    }

    @Test func theModelAndEffortAreSavedShownAndClearedWithOneEventEach() async throws {
        let s = try setup(agentOptions: Self.modelOptions)
        let first = try await policy(s).get()
        #expect(first.agentModel == nil && first.agentEffort == nil)
        #expect(first.agentModels == ["opus", "sonnet"])
        #expect(first.agentEffortLevels == ["low", "medium", "high"])

        let set = try await model(s, model: "claude-opus-4-1[1m]", effort: "high").get()
        #expect(
            set
                == SetAgentModelReply(
                    runId: s.id.rawValue, model: "claude-opus-4-1[1m]", effort: "high"))
        let text = try s.text()
        #expect(text.contains("model: \"claude-opus-4-1[1m]\""))
        #expect(text.contains("effort: \"high\""))
        let shown = try await policy(s).get()
        #expect(shown.agentModel == "claude-opus-4-1[1m]" && shown.agentEffort == "high")

        // Nil leaves a value alone; an empty string removes it from the file.
        let cleared = try await model(s, model: "", effort: nil).get()
        #expect(cleared.model == nil && cleared.effort == "high")
        #expect(!(try s.text().contains("model:")))
        #expect(try s.text().contains("effort: \"high\""))
        _ = try await model(s, model: nil, effort: "").get()
        #expect(!(try s.text().contains("effort:")))
        let after = try await policy(s).get()
        #expect(after.agentModel == nil && after.agentEffort == nil)

        let events = try await s.events()
        #expect(events.count == 3)
        #expect(events.allSatisfy { $0.attrs?.noteValue == "agent-model-changed" })
        #expect(
            events[0].attrs
                == .object([
                    "note": .string("agent-model-changed"), "modelFrom": .null,
                    "modelTo": .string("claude-opus-4-1[1m]"), "effortFrom": .null,
                    "effortTo": .string("high"),
                ]))
        // A running run is not touched: nothing reaches its gateway or its agent.
        #expect(s.pusher.sent.withLock { $0 }.isEmpty)
        #expect(s.fixture.runs.active.withLock { $0 } == [s.id])
        #expect(s.fixture.order.withLock { $0 }.isEmpty)
        // The same values again: no write and no event.
        let unchanged = try s.text()
        _ = try await model(s, model: "", effort: "").get()
        #expect(try s.text() == unchanged)
        #expect(try await s.events().count == 3)
        await s.close()
    }

    /// Security negative test: no value that could become an option, a second argument or a
    /// YAML trick is saved; the file and the events stay as they were.
    @Test func aBadModelOrEffortIsRefusedAndChangesNothing() async throws {
        let s = try setup(agentOptions: Self.modelOptions)
        let before = try s.text()
        let badModels = [
            "-x", "--dangerously-skip-permissions", "a b", "a=b", "opus\n", "opus\nrun:", "op\0us",
            "$(id)", "`id`", "a;b", "a|b", "a'b", "a\"b", "a\\b", "a#b", "a: b", "*x", "&x", "!x",
            String(repeating: "a", count: 65), "\u{043E}pus", "\u{FF4F}pus", "opus\u{2010}4",
            "\u{2013}x",
        ]
        for bad in badModels {
            let result = await model(s, model: bad, effort: "high")
            #expect(failure(result)?.code == .invalidState, "\(bad.debugDescription)")
            #expect(failure(result)?.message.contains(bad) == false)
        }
        for bad in ["max", "HIGH", "high ", "-high", "high\n", ""] where !bad.isEmpty {
            #expect(failure(await model(s, model: "opus", effort: bad))?.code == .invalidState)
        }
        #expect(try s.text() == before)
        #expect(try await s.events().isEmpty)
        #expect(
            failure(await model(s, model: "opus", effort: nil, run: FakeRuns.newID()))?.code
                == .notFound)
        await s.close()

        // An agent whose definition names neither takes neither, but may still clear them.
        let none = try setup()
        #expect(failure(await model(none, model: "opus", effort: nil))?.code == .invalidState)
        #expect(failure(await model(none, model: nil, effort: "high"))?.code == .invalidState)
        #expect(try await model(none, model: "", effort: "").get().model == nil)
        let policy = try await policy(none).get()
        #expect(policy.agentModels == nil && policy.agentEffortLevels == nil)
        #expect(try await none.events().isEmpty)
        await none.close()
    }

    @Test func theModelFileEditorKeepsOtherLinesAndRefusesOddLayouts() throws {
        func set(_ text: String, _ key: String, _ value: String?) throws -> String {
            try AgentPermissionFile.setting(
                key, to: value.map { .string($0) }, in: text, path: "/p.yaml")
        }
        #expect(try set("", "model", "opus") == "run:\n  agent:\n    model: \"opus\"\n")
        #expect(
            try set("run:\n  agent:\n    skipPermissions: true\n", "model", "[x]")
                == "run:\n  agent:\n    model: \"[x]\"\n    skipPermissions: true\n")
        #expect(
            try set("run:\n  agent:\n    model: opus # mine\n    args: [a]\n", "model", "sonnet")
                == "run:\n  agent:\n    model: \"sonnet\" # mine\n    args: [a]\n")
        #expect(
            try set("run:\n  agent:\n    model: opus\n    args: [a]\n", "model", nil)
                == "run:\n  agent:\n    args: [a]\n")
        #expect(try set("name: x\n", "effort", nil) == "name: x\n")
        // Removing the last key takes the empty `agent` and `run` with it.
        #expect(try set("name: x\nrun:\n  agent:\n    model: opus\n", "model", nil) == "name: x\n")
        #expect(
            try set("run:\n  profile: strict\n  agent:\n    effort: high\n", "effort", nil)
                == "run:\n  profile: strict\n")
        #expect(try set("run:\n  agent:\n    model: opus\n", "model", nil) == "")
        #expect(throws: AviaryError.self) {
            try set("run:\n  agent:\n    model: >-\n      opus\n", "model", "sonnet")
        }
        #expect(throws: AviaryError.self) {
            try set("run:\n  agent:\n    model: >-\n      opus\n", "model", nil)
        }
        #expect(throws: AviaryError.self) {
            try set("run:\n  agent:\n    model: [a, b]\n", "model", "sonnet")
        }
        #expect(throws: AviaryError.self) { try set("run: {agent: {model: a}}\n", "model", nil) }
    }

    /// Review L3: the value the run already has is no change: nothing is sent, saved or written.
    @Test func aChangeToTheCurrentValueSendsAndWritesNothing() async throws {
        let s = try setup()
        let before = try s.text()
        #expect(try await setMode(s, .allowlist).get().mode == .allowlist)
        #expect(try await permissions(s, .ask).get().mode == .ask)
        #expect(try s.text() == before)
        #expect(s.pusher.sent.withLock { $0 }.isEmpty)
        #expect(try await s.events().isEmpty)
        // The same value twice is one change.
        _ = try await setMode(s, .open).get()
        _ = try await setMode(s, .open).get()
        _ = try await permissions(s, .skip).get()
        let saved = try s.text()
        _ = try await permissions(s, .skip).get()
        #expect(try s.text() == saved)
        #expect(try await s.events().count == 2)
        #expect(s.pusher.sent.withLock { $0 } == ["mode open"])
        await s.close()
    }

    // MARK: Amendment C61: the summary carries the network mode now

    private func summaries(_ s: Setup) async throws -> (got: RunSummary, listed: RunSummary) {
        let got = try decode(
            RunSummary.self, await raw { s.api.getRun(runId: s.id.rawValue, reply: $0) }
        ).get()
        let list = try decode(
            [RunSummary].self, await raw { s.api.listRuns(filter: Data(), reply: $0) }
        ).get()
        return (got, try #require(list.first { $0.id == s.id.rawValue }))
    }

    /// Open from the configuration or from `--net open` is stored as the run's mode, with the
    /// profile left `strict`: the summary says open (review B1).
    @Test func aStoredOpenModeShowsWithoutAnOpenProfile() async throws {
        let s = try setup(state: .running, live: false, networkMode: .open)
        let (got, listed) = try await summaries(s)
        #expect(got.profile == "strict" && got.networkMode == .open)
        #expect(listed.networkMode == .open)
        await s.close()
    }

    /// Security negative test: the profile name alone never makes the mode open.
    @Test func anOpenProfileNameWithAnAllowlistModeSaysAllowlist() async throws {
        let s = try setup(state: .running, live: false, profile: "open-network")
        let (got, listed) = try await summaries(s)
        #expect(got.networkMode == .allowlist && listed.networkMode == .allowlist)
        await s.close()
    }

    /// A live switch to open and back shows in the next get and list (amendment C17).
    @Test func aLiveSwitchShowsInTheNextSummary() async throws {
        let s = try setup()
        #expect(try await summaries(s).got.networkMode == .allowlist)
        #expect(try await setMode(s, .open).get().mode == .open)
        var now = try await summaries(s)
        #expect(now.got.networkMode == .open && now.listed.networkMode == .open)
        #expect(try await setMode(s, .allowlist).get().mode == .allowlist)
        now = try await summaries(s)
        #expect(now.got.networkMode == .allowlist && now.listed.networkMode == .allowlist)
        await s.close()
    }

    /// An ended run's summary says the mode of its last switch.
    @Test func anEndedRunSummarySaysTheModeOfTheLastSwitch() async throws {
        let s = try setup(state: .completed, active: false, live: false)
        try await s.database.write { db in
            try db.appendEvent(
                Event(
                    runId: s.id, id: 0, ts: 1, kind: .system, source: .hostVM, trust: .host,
                    summary: "mode", status: .ok,
                    attrs: .object(["note": .string("mode-changed"), "to": .string("open")])))
        }
        #expect(try await summaries(s).got.networkMode == .open)
        await s.close()
    }

    /// Review L4: an ended run shows the mode it ended in.
    @Test func anEndedRunShowsTheModeItWasLastSwitchedTo() async throws {
        let s = try setup(state: .completed, active: false, live: false)
        #expect(try await policy(s).get().networkMode == .allowlist)
        try await s.database.write { db in
            for to in ["open", "allowlist", "open"] {
                try db.appendEvent(
                    Event(
                        runId: s.id, id: 0, ts: 1, kind: .system, source: .hostVM, trust: .host,
                        summary: "mode", status: .ok,
                        attrs: .object(["note": .string("mode-changed"), "to": .string(to)])))
            }
        }
        #expect(try await policy(s).get().networkMode == .open)
        await s.close()
    }

    @Test func aFailedEventWriteIsLoggedNotHidden() async throws {
        let s = try setup()
        let lines = Shared<[String]>([])
        var services = s.fixture.services
        let broken = try AviaryDatabase(
            folder: DataFolder.open(home: s.home.appendingPathComponent("b")))
        try await broken.close()
        services.allow = LiveAllowRules(
            store: services.config, root: ConfigRoot(path: s.fixture.box.sandbox.root),
            gateways: s.pusher, database: broken,
            log: { line in lines.withLock { $0.append(line) } })
        let api = DaemonAPI(services: services, state: ServeState())
        let body = try XPCEnvelope.encode(SetNetworkModeRequest(runId: s.id.rawValue, mode: .open))
        let result = decode(
            SetNetworkModeReply.self, await raw { api.setNetworkMode(request: body, reply: $0) })
        #expect(failure(result) == nil)
        #expect(lines.withLock { $0 }.count == 1)
        #expect(lines.withLock { $0 }[0].contains("was not written"))
        await s.close()
    }

    /// Review L6: the editor keeps CRLF, and refuses what it cannot count lines in or cannot see.
    @Test func thePermissionEditorKeepsCRLFAndRefusesWhatItCannotEditSafely() throws {
        func set(_ text: String) throws -> String {
            try AgentPermissionFile.setting(skipPermissions: true, in: text, path: "/p.yaml")
        }
        let crlf =
            "name: x\r\nrun:\r\n  agent:\r\n    skipPermissions: false # c\r\n  profile: strict\r\n"
        #expect(
            try set(crlf)
                == "name: x\r\nrun:\r\n  agent:\r\n    skipPermissions: true # c\r\n  profile: strict\r\n"
        )
        #expect(
            try set("name: x\r\nrun:\r\n  profile: strict\r\n")
                == "name: x\r\nrun:\r\n  agent:\r\n    skipPermissions: true\r\n  profile: strict\r\n"
        )
        let refused = [
            "name: x\rrun:\n  profile: strict\n",  // a lone carriage return
            "name: x\r\nrun:\n  profile: strict\n",  // mixed endings
            "run:\n  profile: strict # a\u{2028}b\n",  // a line separator in a comment
            "run:\n  profile: strict # a\u{85}b\n",
            "run:\n  profile: strict # a\u{2029}b\n",
            "\u{FEFF}run:\n  profile: strict\n",  // a byte order mark
            "x: &a\n  b: 1\nrun:\n  agent: *a\n",  // an alias under run.agent
            "run:\n  agent: &a\n    args: [x]\n",  // an anchor on run.agent
            "run:\n  agent:\n    args: [x]\n    extra: *a\n",
            "run: &r\n  agent:\n    skipPermissions: false\n",
        ]
        for text in refused {
            let error = #expect(throws: AviaryError.self, "\(text.debugDescription)") {
                try set(text)
            }
            #expect(error?.message.isEmpty == false)
        }
        // A star in a path of the rules is not an alias.
        #expect(
            try set(
                "run:\n  network:\n    allow:\n      - {\"host\":\"a.com\",\"paths\":[\"/**\"]}\n"
            )
            .contains("skipPermissions: true"))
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
