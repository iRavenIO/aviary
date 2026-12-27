import AviaryConfig
import AviaryGateway
import AviaryKit
import AviaryStorage
import AviaryTestSupport
import Foundation
import Testing

@testable import aviaryd

// The seven calls that change a run or a configuration file ask the
// policy first. A refusal names the policy's id and version and changes nothing; with no
// policy every call behaves as before. The policy is the person's file in the sandbox root;
// no test reads the real `~/.aviary` or `/Library`.

private func raw(_ call: (@escaping @Sendable (Data?, Data?) -> Void) -> Void) async
    -> (Data?, Data?)
{
    await withCheckedContinuation { continuation in
        call { payload, error in continuation.resume(returning: (payload, error)) }
    }
}

private func outcome<T: Decodable>(_ type: T.Type, _ reply: (Data?, Data?)) -> AviaryError? {
    do {
        _ = try XPCEnvelope.decodeReply(T.self, payload: reply.0, error: reply.1)
        return nil
    } catch {
        return error
    }
}

/// A gateway that records every push and keeps a mode.
private final class RecordingGateway: RunGatewayPushing {
    let sent = Shared<[String]>([])
    let mode = Shared<GatewayMode>(.allowlist)

    func push(allowRule: GatewayRule, run: RunID) async throws(AviaryError) {
        sent.withLock { $0.append("add \(allowRule.host)") }
    }

    func push(removeRule id: String, run: RunID) async throws(AviaryError) {
        sent.withLock { $0.append("remove \(id)") }
    }

    func push(setMode: GatewayMode, run: RunID) async throws(AviaryError) -> GatewayMode {
        sent.withLock { $0.append("mode \(setMode.rawValue)") }
        return mode.withLock { current in
            defer { current = setMode }
            return current
        }
    }

    let live = Shared(true)

    func livePolicy(run: RunID) -> RunGateway.LivePolicy? {
        guard live.withLock({ $0 }) else { return nil }
        return RunGateway.LivePolicy(mode: mode.withLock { $0 }, rules: [], credentialSlots: [])
    }
}

/// MCP calls that record the ways set.
private struct RecordingMcp: McpServing {
    let set = Shared<[String]>([])

    func servers(_ request: McpServersRequest) async throws(AviaryError) -> McpServersReply {
        McpServersReply(servers: [], notes: [])
    }

    func setWay(_ request: SetMcpServerWayRequest) async throws(AviaryError) {
        set.withLock { $0.append("\(request.name) \(request.way.rawValue)") }
    }
}

@Suite struct PolicyGateAPITests {
    static let policyText = """
        schema: 1
        kind: Policy
        id: acme
        version: 7
        force:
          run:
            network:
              mode: allowlist
            agent:
              skipPermissions: false
        allow:
          run.vm.cpus: {min: 2, max: 8}
          run.network.allow:
            hosts: ["*.acme.example"]
          mcp.servers.*.way: ["off", "copy"]
        """

    private struct Setup {
        let fixture: ServeFixture
        let gateway: RecordingGateway
        let mcp: RecordingMcp
        let allow: LiveAllowRules
        let api: DaemonAPI
        let run: Run
        var sandbox: ConfigSandbox { fixture.box.sandbox }
        var policyPath: String { sandbox.root + "/" + ConfigRoot.policyFileName }

        func files() -> [String?] {
            [sandbox.globalPath, sandbox.webAppPath].map {
                try? String(contentsOfFile: $0, encoding: .utf8)
            }
        }

        func writePolicy() throws {
            try PolicyGateAPITests.policyText.write(
                toFile: policyPath, atomically: true, encoding: .utf8)
        }
    }

    private func setup(policy: Bool, state: RunState = .running) throws -> Setup {
        let runs = FakeRuns(order: Shared([]))
        let id = FakeRuns.newID()
        if state == .running { runs.active.withLock { $0 = [id] } }
        let stored = FakeReader.run(id, state: state)
        let fixture = try ServeFixture(runs: runs, stored: [stored])
        let gateway = RecordingGateway()
        gateway.live.withLock { $0 = state == .running }
        var services = fixture.services
        let allow = LiveAllowRules(
            store: services.config, root: ConfigRoot(path: fixture.box.sandbox.root),
            gateways: gateway)
        services.allow = allow
        let mcp = RecordingMcp()
        services.mcp = mcp
        let s = Setup(
            fixture: fixture, gateway: gateway, mcp: mcp, allow: allow,
            api: DaemonAPI(services: services, state: ServeState()), run: stored)
        if policy { try s.writePolicy() }
        return s
    }

    static func expectPolicyRefusal(_ error: AviaryError?) {
        guard let error else {
            Issue.record("the change was not refused")
            return
        }
        #expect(error.code == .invalidState)
        #expect(error.message.contains("acme") && error.message.contains("version 7"))
    }

    // MARK: Calls

    private func setMode(_ s: Setup, _ mode: NetworkMode) async -> AviaryError? {
        let body = try! XPCEnvelope.encode(
            SetNetworkModeRequest(runId: s.run.id.rawValue, mode: mode))
        return outcome(
            SetNetworkModeReply.self, await raw { s.api.setNetworkMode(request: body, reply: $0) })
    }

    private func addRule(_ s: Setup, _ host: String) async -> AviaryError? {
        let body = try! XPCEnvelope.encode(
            AllowRuleRequest(runId: s.run.id.rawValue, rule: ConfigRule(host: host, id: "r1")))
        return outcome(AllowRuleReply.self, await raw { s.api.allowRule(request: body, reply: $0) })
    }

    private func setPermissions(_ s: Setup, _ mode: AgentPermissionMode) async -> AviaryError? {
        let body = try! XPCEnvelope.encode(
            SetAgentPermissionsRequest(runId: s.run.id.rawValue, mode: mode))
        return outcome(
            SetAgentPermissionsReply.self,
            await raw { s.api.setAgentPermissions(request: body, reply: $0) })
    }

    private func setSetting(_ s: Setup, _ key: String, _ value: String) async -> AviaryError? {
        let body = try! XPCEnvelope.encode(
            SetProjectSettingRequest(runId: s.run.id.rawValue, key: key, value: value))
        return outcome(
            SetProjectSettingReply.self,
            await raw { s.api.setProjectSetting(request: body, reply: $0) })
    }

    private func setWay(_ s: Setup, _ way: McpWay) async -> AviaryError? {
        let body = try! XPCEnvelope.encode(SetMcpServerWayRequest(name: "github", way: way))
        return outcome(
            McpServerWayDone.self, await raw { s.api.setMcpServerWay(request: body, reply: $0) })
    }

    private func save(_ s: Setup, path: String, text: String) async -> AviaryError? {
        let base = (try? await s.fixture.services.config.read(path: path))?.hash ?? ""
        return outcome(
            ConfigSaveResult.self,
            await raw {
                s.api.saveConfigFile(path: path, text: text, baseHash: base, reply: $0)
            })
    }

    // MARK: A policy file that is no longer valid

    /// Security negative test: a typing error in the policy never opens anything. The last valid
    /// policy decides until the file is right again.
    @Test(arguments: ["force: [\n", "schema: 1\nkind: Policy\nid: acme\nversion: 8\nmood: open\n"])
    func aBrokenPolicyKeepsTheLastValidOne(_ broken: String) async throws {
        let s = try setup(policy: true, state: .completed)
        defer { s.fixture.remove() }
        Self.expectPolicyRefusal(await setMode(s, .open))
        let before = s.files()
        try broken.write(toFile: s.policyPath, atomically: true, encoding: .utf8)
        Self.expectPolicyRefusal(await setMode(s, .open))
        Self.expectPolicyRefusal(await addRule(s, "evil.example.com"))
        Self.expectPolicyRefusal(await setPermissions(s, .skip))
        Self.expectPolicyRefusal(await setWay(s, .connect))
        Self.expectPolicyRefusal(
            await save(
                s, path: s.sandbox.globalPath,
                text: "schema: 1\nkind: Global\nrun:\n  network:\n    mode: open\n"))
        #expect(s.files() == before && s.mcp.set.withLock { $0 } == [])
        // What the last valid policy allows still goes through.
        #expect(await setWay(s, .copy) == nil)
        // A file that was removed is no policy.
        try FileManager.default.removeItem(atPath: s.policyPath)
        #expect(await setWay(s, .connect) == nil)
    }

    /// Security negative test: with no valid policy read since the start nothing can be saved, and
    /// every feature is off.
    @Test func aBrokenPolicyWithNoneReadBeforeClosesEverything() async throws {
        let s = try setup(policy: false, state: .completed)
        defer { s.fixture.remove() }
        try "force: [\n".write(toFile: s.policyPath, atomically: true, encoding: .utf8)
        let before = s.files()
        for error in [
            await setMode(s, .blocked), await addRule(s, "api.acme.example"),
            await setPermissions(s, .ask), await setWay(s, .off),
            await setSetting(s, "run.vm.cpus", "4"),
            await save(s, path: s.sandbox.globalPath, text: "schema: 1\nkind: Global\n"),
        ] {
            let error = try #require(error)
            #expect(error.code == .invalidState && error.message.contains(s.policyPath), "\(error)")
            #expect(error.message.contains("not valid"), "\(error)")
        }
        #expect(s.files() == before && s.mcp.set.withLock { $0 } == [])
        let loader = s.fixture.services.config.loader
        let switches = LiveServeServices.featureSwitches(
            now: loader.load(), resolver: RunConfigResolver(loader: loader))
        #expect(PolicyFeature.allCases.filter(switches.isOn) == [])
    }

    /// The switches of the last valid policy hold, its presets too, also where one of its presets is
    /// no value a run can start with.
    @Test(arguments: ["force", "defaults"])
    func theFeaturesOfTheLastValidPolicyStayOff(_ section: String) async throws {
        let s = try setup(policy: false)
        defer { s.fixture.remove() }
        let loader = s.fixture.services.config.loader
        func off() -> [PolicyFeature] {
            let switches = LiveServeServices.featureSwitches(
                now: loader.load(), resolver: RunConfigResolver(loader: loader))
            return PolicyFeature.allCases.filter { !switches.isOn($0) }
        }
        #expect(off() == [])
        try """
        schema: 1
        kind: Policy
        id: acme
        version: 7
        \(section): {features: {memory: false}}
        allow: {run.guest.user: [root]}
        """.write(toFile: s.policyPath, atomically: true, encoding: .utf8)
        #expect(off() == [.memory])
        try "force: [\n".write(toFile: s.policyPath, atomically: true, encoding: .utf8)
        #expect(off() == [.memory])
    }

    // MARK: Refused, and nothing changed

    /// Security negative test: the policy is checked for an ended run's next start too.
    @Test func aForbiddenHostForAnEndedRunsNextStartIsRefused() async throws {
        let s = try setup(policy: true, state: .completed)
        defer { s.fixture.remove() }
        let before = s.files()
        Self.expectPolicyRefusal(await addRule(s, "evil.example.com"))
        #expect(s.files() == before)
        #expect(await addRule(s, "api.acme.example") == nil)
        #expect(s.files() != before)
        #expect(s.gateway.sent.withLock { $0 } == [])
    }

    @Test func aForbiddenNetworkModeIsRefusedAndNothingIsSent() async throws {
        let s = try setup(policy: true)
        defer { s.fixture.remove() }
        let before = s.files()
        Self.expectPolicyRefusal(await setMode(s, .open))
        #expect(s.gateway.sent.withLock { $0 } == [])
        #expect(s.files() == before)
        #expect(await setMode(s, .allowlist) == nil)
    }

    @Test func aRuleOutsideTheCeilingIsRefusedOnBothPaths() async throws {
        let s = try setup(policy: true)
        defer { s.fixture.remove() }
        let before = s.files()
        Self.expectPolicyRefusal(await addRule(s, "exfil.example.net"))
        // The path of an access answer (`once`, `session`).
        do {
            try await s.allow.addForRun(
                GatewayRule(id: "r2", host: "exfil.example.net"), run: s.run)
            Issue.record("addForRun passed a host outside the ceiling")
        } catch {
            Self.expectPolicyRefusal(error)
        }
        #expect(s.gateway.sent.withLock { $0 } == [])
        #expect(s.files() == before)
        try await s.allow.addForRun(GatewayRule(id: "r3", host: "git.acme.example"), run: s.run)
        #expect(s.gateway.sent.withLock { $0 } == ["add git.acme.example"])
    }

    @Test func forbiddenPermissionsAndSettingsAreRefusedAndNoFileChanges() async throws {
        let s = try setup(policy: true)
        defer { s.fixture.remove() }
        let before = s.files()
        Self.expectPolicyRefusal(await setPermissions(s, .skip))
        Self.expectPolicyRefusal(await setSetting(s, "run.vm.cpus", "32"))
        Self.expectPolicyRefusal(await setSetting(s, "run.network.mode", "open"))
        Self.expectPolicyRefusal(await setWay(s, .connect))
        #expect(s.files() == before)
        #expect(s.mcp.set.withLock { $0 } == [])
        #expect(await setSetting(s, "run.vm.cpus", "4") == nil)
        #expect(await setWay(s, .copy) == nil)
        #expect(s.mcp.set.withLock { $0 } == ["github copy"])
    }

    @Test func saveConfigFileRefusesPolicyPathsAndForbiddenFiles() async throws {
        let s = try setup(policy: true)
        defer { s.fixture.remove() }
        let policyBefore = try String(contentsOfFile: s.policyPath, encoding: .utf8)
        let error = await save(s, path: s.policyPath, text: "schema: 1\nkind: Policy\n")
        #expect(error?.message.contains("policy file") == true)
        #expect(try String(contentsOfFile: s.policyPath, encoding: .utf8) == policyBefore)

        let before = s.files()
        let forced = "schema: 1\nkind: Global\nrun:\n  network:\n    mode: open\n"
        Self.expectPolicyRefusal(await save(s, path: s.sandbox.globalPath, text: forced))
        let outside = "schema: 1\nkind: Global\nrun:\n  vm:\n    cpus: 64\n"
        Self.expectPolicyRefusal(await save(s, path: s.sandbox.globalPath, text: outside))
        #expect(s.files() == before)
        let fine = "schema: 1\nkind: Global\nrun:\n  vm:\n    cpus: 4\n"
        #expect(await save(s, path: s.sandbox.globalPath, text: fine) == nil)
    }

    // MARK: The run's own policy

    @Test func aLivingRunIsCheckedAgainstThePolicyItStartedWith() async throws {
        // The policy file exists now, but the run started without one: it passes.
        let s = try setup(policy: true)
        defer { s.fixture.remove() }
        s.allow.startPolicies.bind { _ in .living(nil) }
        #expect(await setMode(s, .open) == nil)

        // No policy file now, but the run started under one: it is refused.
        let t = try setup(policy: false)
        defer { t.fixture.remove() }
        let root = try YamsParser().parse(
            Data(Self.policyText.utf8), fileURL: URL(fileURLWithPath: "/test/policy.yaml")
        ).root
        let parsed = PolicyDocument.parse(root, file: "/test/policy.yaml")
        let started = ActivePolicy(
            document: try #require(parsed.document), source: .person, path: "/test/policy.yaml",
            sha384: "x", notices: [])
        t.allow.startPolicies.bind { _ in .living(started) }
        Self.expectPolicyRefusal(await setMode(t, .open))
        #expect(t.gateway.sent.withLock { $0 } == [])
    }

    // MARK: The administrator's policy

    /// The daemon's store reads the administrator's policy from the setup's path.
    @Test func theDaemonStoreReadsTheSystemPolicy() throws {
        let s = try setup(policy: false)
        defer { s.fixture.remove() }
        let system = s.sandbox.folder + "/system-policy.yaml"
        let store = LiveServeServices.configStore(
            homeDirectory: s.sandbox.home, root: ConfigRoot(path: s.sandbox.root),
            physicalMemory: 16 << 30, systemPolicyPath: system)
        #expect(store.loader.systemPolicyPath == system)
        #expect(DaemonEnvironment.live().systemPolicyPath == ConfigRoot.systemPolicyPath)
    }

    /// An environment a test builds names no system policy, so no test reads
    /// `/Library/Application Support/Aviary/policy.yaml`.
    @Test func aTestEnvironmentNamesNoSystemPolicy() {
        let environment = DaemonEnvironment(
            homeDirectory: "/tmp/h", currentDirectory: "/tmp/h", physicalMemory: 1 << 30,
            appContents: nil, output: .live)
        #expect(environment.systemPolicyPath == nil)
    }

    // MARK: Rows

    @Test func aForcedRuleCannotBeRemovedFromALivingRun() async throws {
        let s = try setup(policy: false)
        defer { s.fixture.remove() }
        let text = """
            schema: 1
            kind: Policy
            id: acme
            version: 7
            force:
              run:
                network:
                  allow:
                    - host: api.acme.example
                      id: forced-1
            """
        try text.write(toFile: s.policyPath, atomically: true, encoding: .utf8)
        var refusal: AviaryError?
        do {
            _ = try await s.allow.remove(ruleId: "forced-1", run: s.run)
        } catch {
            refusal = error
        }
        Self.expectPolicyRefusal(refusal)
        #expect(s.gateway.sent.withLock { $0 } == [])
    }

    // MARK: No policy

    @Test func withNoPolicyEveryCallPassesAsToday() async throws {
        let s = try setup(policy: false)
        defer { s.fixture.remove() }
        #expect(await setMode(s, .open) == nil)
        #expect(await addRule(s, "exfil.example.net") == nil)
        #expect(await setPermissions(s, .skip) == nil)
        #expect(await setSetting(s, "run.vm.cpus", "32") == nil)
        let way = await setWay(s, .connect)
        #expect(way == nil, "\(way?.message ?? "")")
        let text = "schema: 1\nkind: Global\nrun:\n  vm:\n    cpus: 64\n"
        #expect(await save(s, path: s.sandbox.globalPath, text: text) == nil)
    }
}
