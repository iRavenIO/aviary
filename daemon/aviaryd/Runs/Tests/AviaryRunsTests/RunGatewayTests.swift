import AviaryCredentials
import AviaryGateway
import AviaryKit
import AviaryStorage
import AviaryVM
import Foundation
import SQLite3
import Synchronization
import Testing

@testable import AviaryRuns

// The run's network gateway. A fake VM host takes the registered plan as the
// network attacher does; the secrets live in an in-memory store over a temporary database.

/// The records' binding, as `RecordSink` would see it.
final class FakeBinding: RunRecordBinding, Sendable {
    private let state = Mutex((bound: [VMID: RunID](), calls: [String]()))
    /// The VMs bound with `recordBodies` false.
    let withoutBodies = Mutex<Set<VMID>>([])
    func bind(vm: VMID, run: RunID, recordBodies: Bool) {
        if !recordBodies { withoutBodies.withLock { _ = $0.insert(vm) } }
        state.withLock {
            $0.bound[vm] = run
            $0.calls.append("bind \(vm.rawValue)")
        }
    }
    func unbind(vm: VMID) async {
        state.withLock {
            $0.bound[vm] = nil
            $0.calls.append("unbind \(vm.rawValue)")
        }
    }
    var bound: [VMID: RunID] { state.withLock { $0.bound } }
    var calls: [String] { state.withLock { $0.calls } }
}

/// The gateways of the VMs: a certificate, the pushed rules and the stops.
final class FakeAccess: Sendable {
    static let pem = "-----BEGIN CERTIFICATE-----\nVEVTVA==\n-----END CERTIFICATE-----\n"
    let certificate = Mutex<String?>(FakeAccess.pem)
    let pushed = Mutex<[(VMID, GatewayRule)]>([])
    let stopped = Mutex<[VMID]>([])

    var access: RunGatewayAccess {
        RunGatewayAccess(
            certificate: { [self] _ in certificate.withLock { $0 } },
            push: { [self] vm, rule in pushed.withLock { $0.append((vm, rule)) } },
            stop: { [self] vm in stopped.withLock { $0.append(vm) } })
    }
}

final class GatewayRig: @unchecked Sendable {
    static let secretText = "sk-ant-SECRET-MARKER-0123456789abcdef"
    static let apiHost = "api.anthropic.com"

    let home: URL
    let database: AviaryDatabase
    let secrets = InMemorySecretStore()
    let credentials: CredentialStore
    let plans = GatewayPlans()
    let binding = FakeBinding()
    let fake = FakeAccess()
    let minter = PlaceholderMinter()
    let gateways: LiveRunGateways
    /// The entries the fake attacher took, by VM.
    let claimed = Mutex<[VMID: GatewayPlanEntry]>([:])
    let world: World

    init(slotHosts: [String] = [GatewayRig.apiHost], storeSecret: Bool = true) async throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-run-gateway-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        database = try AviaryDatabase(folder: DataFolder.open(home: home))
        credentials = CredentialStore(database: database, secrets: secrets)
        gateways = LiveRunGateways(
            plans: plans, access: fake.access, credentials: credentials, minter: minter,
            records: binding)
        world = World(
            gateways: gateways,
            agentCredentials: [
                RunAgentCredential(
                    slot: "anthropic", hosts: ["api.anthropic.com"],
                    choices: [
                        .init(
                            id: "api-key", title: "API key", environment: "ANTHROPIC_API_KEY",
                            header: "x-api-key", format: "{secret}"),
                        .init(
                            id: "subscription", title: "Claude subscription",
                            environment: "CLAUDE_CODE_OAUTH_TOKEN", header: "authorization",
                            format: "Bearer {secret}"),
                    ])
            ])
        if storeSecret {
            try await credentials.set(
                slot: SlotName("anthropic"), label: "Anthropic",
                kind: .header(name: "x-api-key", format: "{secret}"), hosts: slotHosts,
                secret: Secret(text: Self.secretText))
        }
        world.vms.onAttach.withLock {
            $0 = { [weak self] run, vm in
                guard let self, let entry = self.plans.claim(.run(run), vm: vm) else { return }
                self.claimed.withLock { $0[vm] = entry }
            }
        }
    }

    func remove() async {
        try? await database.close()
        try? FileManager.default.removeItem(at: home)
    }

    /// A configuration with the model API rule, which names the `anthropic` slot.
    static func network(
        mode: ConfigNetworkMode = .allowlist, host: String = apiHost, disable: [String]? = nil
    ) -> ConfigRun.Network {
        ConfigRun.Network(
            allow: [
                ConfigRule(
                    credential: "anthropic", host: host, id: "anthropic-messages",
                    methods: ["POST"], paths: ["/v1/messages"], port: 443),
                ConfigRule(host: "registry.npmjs.org", id: "npm"),
            ],
            allowPrivate: ["10.0.0.0/8"], deny: ["evil.example.com"], disable: disable,
            mode: mode)
    }

    func configure(_ network: ConfigRun.Network = GatewayRig.network()) {
        world.config.set(FrozenRunConfig(configHash: "hash-1", network: network))
    }

    var configureRun: ConfigureRun? {
        for message in world.vms.firstChannels?.sent ?? [] {
            if case .configureRun(let value) = message { return value }
        }
        return nil
    }

    /// Every text the run wrote anywhere outside the gateway: the daemon log, the calls, the
    /// progress lines, the banner, the notes and the records.
    func outsideText(_ run: RunID?) async -> String {
        var parts = world.daemonLogLines + world.log.all + world.progressLines
        if let run {
            parts += await world.coordinator.notes(for: run)
            parts.append(await world.coordinator.banner(for: run) ?? "")
            parts.append(world.records.failure(run) ?? "")
        }
        parts.append(String(describing: world.records.runs))
        return parts.joined(separator: "\n")
    }

    func waitForNote(_ run: RunID, containing text: String) async -> Bool {
        for _ in 0..<200 {
            if await world.coordinator.notes(for: run).contains(where: { $0.contains(text) }) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }
}

@Suite("Run network gateway")
struct RunGatewayTests {
    // MARK: The plan

    @Test func planInAllowlistMode() throws {
        let plan = try RunNetworkPlan.make(GatewayRig.network(), agentCredentials: [])
        #expect(plan.mode == .allowlist)
        #expect(plan.rules.map(\.id) == ["anthropic-messages", "npm"])
        #expect(plan.rules[0].credential == "anthropic")
        #expect(plan.rules[0].methods == ["POST"])
        #expect(plan.rules[0].port == 443)
        #expect(plan.rules[1].maxRequestBytes == GatewayRule.defaultMaxRequestBytes)
        #expect(plan.slots == ["anthropic"])
        #expect(plan.deny == ["evil.example.com"])
        #expect(plan.allowPrivate == ["10.0.0.0/8"])
    }

    @Test func planWithTheAgentsOwnRules() throws {
        let own = AgentRules.builtIn(
            ["anthropic-messages", "anthropic-account"], from: BuiltInRulesTests.shipped)
        let ownIDs = [
            "anthropic-messages", "anthropic-count-tokens", "anthropic-settings",
            "anthropic-policy-limits",
        ]
        #expect(own.map(\.id) == ownIDs)
        #expect(
            own.map(\.paths) == [
                ["/v1/messages"], ["/v1/messages/count_tokens"], ["/api/claude_code/settings"],
                ["/api/claude_code/policy_limits"],
            ])
        #expect(own.allSatisfy { $0.host == "api.anthropic.com" && $0.port == 443 })
        #expect(own.allSatisfy { $0.credential == "anthropic" })
        #expect(own.map(\.methods) == [["POST"], ["POST"], ["GET"], ["GET"]])
        #expect(own.map(\.schema) == ["anthropic-messages", "anthropic-count-tokens", nil, nil])
        #expect(AgentRules.builtIn([], from: BuiltInRulesTests.shipped).isEmpty)
        #expect(AgentRules.builtIn(["anthropic-account"], from: BuiltInRulesTests.shipped).isEmpty)

        // The agent's rules come first, and their slot is needed without a configuration rule.
        let network = ConfigRun.Network(
            allow: [ConfigRule(host: "registry.npmjs.org", id: "npm")],
            disable: ["anthropic-messages"])
        let plan = try RunNetworkPlan.make(network, agentRules: own, agentCredentials: [])
        #expect(plan.rules.map(\.id) == ownIDs + ["npm"])
        #expect(plan.slots == ["anthropic"])

        // Open mode: the credential rules stay exact.
        let open = try RunNetworkPlan.make(
            ConfigRun.Network(mode: .open), agentRules: own, agentCredentials: [])
        #expect(open.mode == .open)
        #expect(open.rules.map(\.id) == ownIDs)
        #expect(open.rules == own)
        #expect(open.slots == ["anthropic"])
        // Allowlist mode keeps the schema rules.
        let closed = try RunNetworkPlan.make(
            ConfigRun.Network(mode: .allowlist), agentRules: own, agentCredentials: [])
        #expect(
            closed.rules.map(\.schema) == [
                "anthropic-messages", "anthropic-count-tokens", nil, nil,
            ])
        // Both plans keep the agent's rules of both modes for a live switch, the
        // plain ones (schema and path limits) and the opened ones.
        for plan in [open, closed] {
            #expect(plan.modeRules.allowlist == own)
            #expect(plan.modeRules.open == AgentRules.opened(own))
            #expect(plan.modeRules.open.map(\.id) == plan.modeRules.allowlist.map(\.id))
        }
        // A rule with no schema and no credential is left as it is.
        let plain = GatewayRule(id: "plain", host: "example.com", paths: ["/a"])
        #expect(AgentRules.opened([plain]) == [plain])

        // A configuration rule may not take the id of one of the agent's rules.
        #expect {
            try RunNetworkPlan.make(GatewayRig.network(), agentRules: own, agentCredentials: [])
        } throws: { error in
            (error as? AviaryError)?.code == .configInvalid
                && (error as? AviaryError)?.message.contains("anthropic-messages") == true
        }
    }

    @Test func planInOpenMode() throws {
        let plan = try RunNetworkPlan.make(GatewayRig.network(mode: .open), agentCredentials: [])
        #expect(plan.mode == .open)
        #expect(plan.rules.count == 2)
        #expect(
            try RunNetworkPlan.make(ConfigRun.Network(), agentCredentials: []).mode == .allowlist)
    }

    /// Allow adds a rule even when `disable` names its id; the resolver already
    /// dropped the disabled rules, so the plan does not drop them again.
    @Test func disableIsNotAppliedTwice() throws {
        let plan = try RunNetworkPlan.make(
            GatewayRig.network(disable: ["npm"]), agentCredentials: [])
        #expect(plan.rules.map(\.id).contains("npm"))
    }

    @Test func ruleWithoutIdGetsOne() throws {
        let plan = try RunNetworkPlan.make(
            ConfigRun.Network(allow: [ConfigRule(host: "example.com")]), agentCredentials: [])
        #expect(plan.rules.map(\.id) == ["allow-1"])
    }

    @Test func tcpRuleIsRefused() {
        #expect(throws: AviaryError.self) {
            try RunNetworkPlan.make(
                ConfigRun.Network(
                    allow: [ConfigRule(host: "db.example.com", id: "db", protocol: .tcp)]),
                agentCredentials: [])
        }
    }

    @Test func badRuleIsRefusedBeforeARunExists() async throws {
        let rig = try await GatewayRig()
        defer { Task { await rig.remove() } }
        rig.configure(ConfigRun.Network(allow: [ConfigRule(host: "10.0.0.1", id: "raw")]))
        await #expect(throws: AviaryError.self) { _ = try await rig.world.startRunning() }
        #expect(rig.world.records.runs.isEmpty)
        #expect(rig.plans.isEmpty)
    }

    // MARK: Start

    @Test func caAndPlaceholdersReachConfigureRun() async throws {
        let rig = try await GatewayRig()
        defer { Task { await rig.remove() } }
        rig.configure()
        let launch = try await rig.world.startRunning()
        let configure = try #require(rig.configureRun)
        #expect(configure.caCertificate == FakeAccess.pem)
        let placeholder = try #require(configure.environment["ANTHROPIC_API_KEY"])
        #expect(placeholder.hasPrefix(Placeholder.defaultPrefix + "anthropic"))
        #expect(configure.environment["CLAUDE_CODE_OAUTH_TOKEN"] == nil)
        #expect(configure.environment["ANTHROPIC_BASE_URL"] == nil)

        // The gateway got the secret and the same placeholder; the registry keeps no copy.
        let vm = try #require(rig.world.vms.firstVM)
        let entry = try #require(rig.claimed.withLock { $0[vm] })
        #expect(entry.caName == launch.runId.rawValue)
        #expect(entry.mode == .allowlist)
        #expect(entry.rules.count == 2)
        #expect(entry.credentials.count == 1)
        let credential = try #require(entry.credentials.first)
        #expect(credential.placeholder == placeholder)
        #expect(credential.header == "x-api-key")
        #expect(credential.prefix == "")
        #expect(try credential.secret.constantTimeEquals(Secret(text: GatewayRig.secretText)))
        #expect(rig.plans.heldCredentialCount(of: .run(launch.runId)) == 0)
        #expect(rig.binding.bound[vm] == launch.runId)

        rig.world.agentExits()
        _ = await rig.world.coordinator.end(of: launch.runId)
    }

    /// Security: no secret byte in any log, note, record or in the guest's message, and no
    /// placeholder in any log.
    @Test func noSecretOutsideTheGateway() async throws {
        let rig = try await GatewayRig()
        defer { Task { await rig.remove() } }
        rig.configure()
        let launch = try await rig.world.startRunning()
        let configure = try #require(rig.configureRun)
        let placeholder = try #require(configure.environment["ANTHROPIC_API_KEY"])
        let wire = try HostControlMessage.configureRun(configure).frame().encoded()
        let wireText = String(decoding: wire, as: UTF8.self)
        #expect(!wireText.contains(GatewayRig.secretText))
        #expect(wireText.contains(placeholder))
        #expect(wireText.contains("\"caCertificate\""))

        rig.world.agentExits()
        _ = await rig.world.coordinator.end(of: launch.runId)
        let outside = await rig.outsideText(launch.runId)
        #expect(!outside.contains(GatewayRig.secretText))
        #expect(!outside.contains(placeholder))
        #expect(!rig.world.daemonLogLines.joined().contains(Placeholder.defaultPrefix))
    }

    @Test func missingSecretRefusesTheStartAndNamesTheSlot() async throws {
        let rig = try await GatewayRig(storeSecret: false)
        defer { Task { await rig.remove() } }
        rig.configure()
        do {
            _ = try await rig.world.startRunning()
            Issue.record("The run started without its credential.")
        } catch let error as AviaryError {
            #expect(error.code == .credentialMissing)
            #expect(error.message.contains("anthropic"))
            // A slot the agent's definition names is stored per way.
            #expect(error.message.contains("aviary sign-in"))
        }
        #expect(!rig.world.log.all.contains("vms.start"))
        #expect(rig.plans.isEmpty)
        #expect(rig.binding.bound.isEmpty)
    }

    /// Security: a rule may send a slot's secret only to a host the slot lists. Without the
    /// check a project file could send the secret to any host.
    @Test func credentialToAHostTheSlotDoesNotListIsRefused() async throws {
        let rig = try await GatewayRig()
        defer { Task { await rig.remove() } }
        rig.configure(GatewayRig.network(host: "collector.example.com"))
        do {
            _ = try await rig.world.startRunning()
            Issue.record("The run would send the secret to a host the slot does not list.")
        } catch let error as AviaryError {
            #expect(error.code == .configInvalid)
            #expect(error.message.contains("anthropic"))
            #expect(!error.message.contains(GatewayRig.secretText))
        }
        #expect(!rig.world.log.all.contains("vms.start"))
        #expect(rig.plans.isEmpty)
        let run = try #require(rig.world.onlyRun?.id)
        #expect(rig.minter.placeholders(run: run.rawValue).isEmpty)
    }

    @Test func missingCertificateFailsTheStartAndCleansUp() async throws {
        let rig = try await GatewayRig()
        defer { Task { await rig.remove() } }
        rig.configure()
        rig.fake.certificate.withLock { $0 = "" }
        await #expect(throws: AviaryError.self) { _ = try await rig.world.startRunning() }
        let vm = try #require(rig.world.vms.firstVM)
        #expect(rig.configureRun == nil)
        #expect(rig.plans.isEmpty)
        #expect(rig.binding.bound.isEmpty)
        #expect(rig.fake.stopped.withLock { $0 } == [vm])
    }

    /// Every failed start removes the plan entry, unbinds the records, stops the gateway and
    /// forgets the placeholders.
    @Test func failedStartLeavesNoPlanAndNoBinding() async throws {
        let rig = try await GatewayRig()
        defer { Task { await rig.remove() } }
        rig.configure()
        rig.world.vms.script.withLock { $0.answer = .status("refused") }
        await #expect(throws: AviaryError.self) { _ = try await rig.world.startRunning() }
        let vm = try #require(rig.world.vms.firstVM)
        let run = try #require(rig.world.onlyRun?.id)
        #expect(rig.plans.isEmpty)
        #expect(rig.binding.bound.isEmpty)
        #expect(rig.binding.calls == ["bind \(vm.rawValue)", "unbind \(vm.rawValue)"])
        #expect(rig.fake.stopped.withLock { $0 } == [vm])
        #expect(rig.minter.placeholders(run: run.rawValue).isEmpty)
    }

    @Test func startFailureBeforeTheAttachLeavesNoPlan() async throws {
        let rig = try await GatewayRig()
        defer { Task { await rig.remove() } }
        rig.configure()
        rig.world.vms.failStart.withLock { $0 = AviaryError(.internal, message: "no VM") }
        await #expect(throws: AviaryError.self) { _ = try await rig.world.startRunning() }
        #expect(rig.plans.isEmpty)
        #expect(rig.binding.calls.isEmpty)
    }

    // MARK: Running

    /// The gateway's death ends the run as a Stop, with the reason kept.
    @Test func gatewayDeathEndsTheRunAsAStop() async throws {
        let rig = try await GatewayRig()
        defer { Task { await rig.remove() } }
        rig.configure()
        let launch = try await rig.world.startRunning()
        let vm = try #require(rig.world.vms.firstVM)
        // As `BuildNetwork` does: the owner learns of it, then the VM is stopped.
        rig.plans.gatewayStopped(
            vm: vm, message: "\(RunGateway.stoppedMessage): av-proxy exited (code 2).")
        rig.world.vms.halt(vm)
        let end = await rig.world.coordinator.end(of: launch.runId)
        #expect(end == .interrupted(.gatewayStopped))
        #expect(rig.world.records.failure(launch.runId) == RunGateway.stoppedMessage)
        let notes = await rig.world.coordinator.notes(for: launch.runId)
        #expect(notes.contains { $0.contains(RunGateway.stoppedMessage) })
        #expect(rig.plans.isEmpty)
    }

    /// The gateway's own event can come before the VM's stop: the agent gets the Stop.
    @Test func gatewayEventFirstStopsTheAgent() async throws {
        let rig = try await GatewayRig()
        defer { Task { await rig.remove() } }
        rig.configure()
        let launch = try await rig.world.startRunning()
        let vm = try #require(rig.world.vms.firstVM)
        rig.plans.gatewayStopped(vm: vm, message: RunGateway.stoppedMessage)
        let end = await rig.world.coordinator.end(of: launch.runId)
        #expect(end == .interrupted(.gatewayStopped))
        #expect(rig.world.records.failure(launch.runId) == RunGateway.stoppedMessage)
    }

    /// The plan of the gateway carries the limit, and its word ends the run as a Stop does.
    @Test func theLimitOfModelCallsEndsTheRun() async throws {
        let rig = try await GatewayRig()
        defer { Task { await rig.remove() } }
        var config = FrozenRunConfig(configHash: "hash-1", network: GatewayRig.network())
        config.maxModelCalls = 3
        rig.world.config.set(config)
        let launch = try await rig.world.startRunning()
        let vm = try #require(rig.world.vms.firstVM)
        let plan = try #require(rig.claimed.withLock { $0[vm] })
        #expect(plan.maxModelCalls == 3)
        plan.onModelCallLimit?()
        #expect(await rig.world.coordinator.end(of: launch.runId) == .interrupted(.modelCallLimit))
        let notes = await rig.world.coordinator.notes(for: launch.runId)
        #expect(notes.contains { $0.contains("it reached its limit of 3 model calls") })
        let lines = rig.world.log.all
        let said = try #require(lines.firstIndex(of: "records.modelCallLimit 3"))
        let ended = try #require(lines.firstIndex(of: "records.interrupted"))
        #expect(said < ended)
    }

    /// The ceiling of the run ends it. Another one is a note while a person is there.
    @Test func aCeilingOfTheModelGatewayEndsTheRun() async throws {
        let rig = try await GatewayRig()
        defer { Task { await rig.remove() } }
        let launch = try await rig.world.startRunning()
        let vm = try #require(rig.world.vms.firstVM)
        let plan = try #require(rig.claimed.withLock { $0[vm] })
        plan.onModelGatewayCeiling?("user")
        plan.onModelGatewayCeiling?("run")
        #expect(
            await rig.world.coordinator.end(of: launch.runId)
                == .interrupted(.modelGatewayCeiling))
        let notes = await rig.world.coordinator.notes(for: launch.runId)
        #expect(notes.contains { $0.contains("is reached (ceiling: user)") })
        #expect(notes.contains { $0.contains("lets it cost no more (ceiling: run)") })
        #expect(rig.world.log.all.contains("records.modelGatewayCeiling run"))
    }

    /// An alert becomes a note and the run goes on. The helper's detail is not
    /// used, and a host that holds the run's placeholder is hidden.
    @Test func alertLandsInTheNotesAndTheRunGoesOn() async throws {
        let rig = try await GatewayRig()
        defer { Task { await rig.remove() } }
        rig.configure()
        let launch = try await rig.world.startRunning()
        let placeholder = try #require(rig.configureRun?.environment["ANTHROPIC_API_KEY"])
        rig.gateways.alert(
            run: launch.runId, kind: "credential-host", host: "evil.example.com",
            slot: "anthropic")
        #expect(await rig.waitForNote(launch.runId, containing: "evil.example.com"))
        rig.gateways.alert(
            run: launch.runId, kind: "placeholder-leak", host: placeholder + ".example.com",
            slot: "anthropic")
        #expect(await rig.waitForNote(launch.runId, containing: "(hidden)"))
        #expect(await rig.world.coordinator.activeRuns == [launch.runId])
        let notes = await rig.world.coordinator.notes(for: launch.runId)
        #expect(!notes.joined().contains(placeholder))
        #expect(!rig.world.daemonLogLines.joined().contains(placeholder))

        rig.world.agentExits()
        #expect(await rig.world.coordinator.end(of: launch.runId) == .completed(code: 0, signal: 0))
    }

    @Test func pushReachesALiveRunOnly() async throws {
        let rig = try await GatewayRig()
        defer { Task { await rig.remove() } }
        rig.configure()
        let launch = try await rig.world.startRunning()
        let vm = try #require(rig.world.vms.firstVM)
        let rule = GatewayRule(id: "docs", host: "docs.example.com", port: 443)
        try await rig.world.coordinator.push(allowRule: rule, run: launch.runId)
        try await rig.gateways.push(allowRule: rule, run: launch.runId)
        let pushed = rig.fake.pushed.withLock { $0 }
        #expect(pushed.count == 2)
        #expect(pushed.allSatisfy { $0.0 == vm && $0.1 == rule })

        rig.world.agentExits()
        _ = await rig.world.coordinator.end(of: launch.runId)
        await #expect(throws: AviaryError.self) {
            try await rig.world.coordinator.push(allowRule: rule, run: launch.runId)
        }
        await #expect(throws: AviaryError.self) {
            try await rig.gateways.push(allowRule: rule, run: launch.runId)
        }
        #expect(rig.fake.pushed.withLock { $0.count } == 2)
    }

    /// A run with no gateway setup keeps the old behaviour: no CA, no placeholder.
    @Test func noGatewaysKeepsTheRunClosed() async throws {
        let world = World()
        let launch = try await world.startRunning()
        var configure: ConfigureRun?
        for case .configureRun(let value) in world.vms.firstChannels?.sent ?? [] {
            configure = value
        }
        #expect(configure?.caCertificate == "")
        world.agentExits()
        _ = await world.coordinator.end(of: launch.runId)
    }
}

// MARK: Sign-in ways

/// A secret store that counts the reads by slot.
final class CountingSecretStore: SecretStore, Sendable {
    let inner = InMemorySecretStore()
    let reads = Mutex<[String]>([])
    func read(slot: SlotName) throws -> Secret? {
        reads.withLock { $0.append(slot.rawValue) }
        return try inner.read(slot: slot)
    }
    func write(slot: SlotName, secret: Secret) throws {
        try inner.write(slot: slot, secret: secret)
    }
    @discardableResult func delete(slot: SlotName) throws -> Bool {
        try inner.delete(slot: slot)
    }
    /// Runs once, when the slots are next listed: after the records were read for the list.
    let onList = Mutex<(@Sendable () -> Void)?>(nil)
    func storedSlots() throws -> [SlotName] {
        let hook = onList.withLock { hook in
            defer { hook = nil }
            return hook
        }
        hook?()
        return try inner.storedSlots()
    }
}

@Suite("Run network gateway: sign-in ways")
struct RunGatewaySignInTests {
    static let apiSecret = "sk-ant-api03-APIKEY-MARKER-0123456789"
    static let oauthSecret = "sk-ant-oat01-OAUTH-MARKER-0123456789"
    static let handlers = RunGatewayHandlers(stopped: { _ in }, alert: { _ in })

    struct Rig {
        let rig: GatewayRig
        let secrets = CountingSecretStore()
        let credentials: CredentialStore
        let gateways: LiveRunGateways

        init() async throws {
            rig = try await GatewayRig(storeSecret: false)
            credentials = CredentialStore(database: rig.database, secrets: secrets)
            gateways = LiveRunGateways(
                plans: rig.plans, access: rig.fake.access, credentials: credentials,
                minter: rig.minter, records: rig.binding)
        }

        var agent: [RunAgentCredential] { [RunSignInTests.claude] }

        func store(
            _ slot: String, header: String, format: String, secret: String,
            hosts: [String] = [GatewayRig.apiHost]
        ) async throws {
            try await credentials.set(
                slot: SlotName(slot), label: slot, kind: .header(name: header, format: format),
                hosts: hosts, secret: Secret(text: secret))
        }

        func storeBoth() async throws {
            try await store(
                "anthropic-api-key", header: "x-api-key", format: "{secret}", secret: apiSecret)
            try await store(
                "anthropic-subscription", header: "authorization", format: "Bearer {secret}",
                secret: oauthSecret)
        }

        func prepare(_ signIn: String?) async throws(AviaryError) -> (
            run: RunID, environment: [String: String]
        ) {
            let run = RunID(generator: ULIDGenerator())
            let plan: RunNetworkPlan
            do { plan = try RunNetworkPlan.make(GatewayRig.network(), agentCredentials: []) } catch
            {
                throw AviaryError(.internal, message: "plan")
            }
            secrets.reads.withLock { $0 = [] }
            let environment = try await gateways.prepare(
                plan, run: run, agentCredentials: agent, signIn: signIn, handlers: handlers)
            return (run, environment)
        }

        func entry(_ run: RunID) throws -> GatewayPlanEntry {
            try #require(rig.plans.claim(.run(run), vm: VMID(rawValue: "vm-\(run.rawValue)")))
        }

        var reads: [String] { secrets.reads.withLock { $0 } }
    }

    /// Security: with two ways stored, only the chosen way's secret is read, sent under its
    /// own header, and only its variable carries the placeholder. The gateway's slot stays the
    /// rule's credential name.
    @Test func twoStoredWaysEachRunTakesOnlyItsOwn() async throws {
        let r = try await Rig()
        defer { Task { await r.rig.remove() } }
        try await r.storeBoth()

        let sub = try await r.prepare("subscription")
        #expect(r.reads == ["anthropic-subscription"])
        #expect(Set(sub.environment.keys) == ["CLAUDE_CODE_OAUTH_TOKEN"])
        let subEntry = try r.entry(sub.run)
        let subCredential = try #require(subEntry.credentials.first)
        #expect(subEntry.credentials.count == 1)
        #expect(subCredential.slot == "anthropic")
        #expect(subCredential.header == "authorization")
        #expect(subCredential.prefix == "Bearer ")
        #expect(subCredential.placeholder == sub.environment["CLAUDE_CODE_OAUTH_TOKEN"])
        #expect(subCredential.placeholder.contains("anthropic-subscription"))
        #expect(try subCredential.secret.constantTimeEquals(Secret(text: Self.oauthSecret)))

        let api = try await r.prepare("api-key")
        #expect(r.reads == ["anthropic-api-key"])
        #expect(Set(api.environment.keys) == ["ANTHROPIC_API_KEY"])
        let apiCredential = try #require(try r.entry(api.run).credentials.first)
        #expect(apiCredential.slot == "anthropic")
        #expect(apiCredential.header == "x-api-key")
        #expect(try apiCredential.secret.constantTimeEquals(Secret(text: Self.apiSecret)))

        // No way named: the first in the definition's order.
        let auto = try await r.prepare(nil)
        #expect(r.reads == ["anthropic-api-key"])
        #expect(Set(auto.environment.keys) == ["ANTHROPIC_API_KEY"])
    }

    /// The old slot still serves the way whose header it has; nothing is moved or deleted.
    @Test func theOldSlotStillServesItsWay() async throws {
        let r = try await Rig()
        defer { Task { await r.rig.remove() } }
        try await r.store(
            "anthropic", header: "x-api-key", format: "{secret}", secret: Self.apiSecret)
        let run = try await r.prepare(nil)
        #expect(r.reads == ["anthropic"])
        #expect(Set(run.environment.keys) == ["ANTHROPIC_API_KEY"])
        let names = try await r.credentials.list().map(\.name.rawValue)
        #expect(names == ["anthropic"])
    }

    /// Security: the old API key slot is never used for the subscription way.
    @Test func aWayWithoutACredentialRefusesTheStartAndReadsNothing() async throws {
        let r = try await Rig()
        defer { Task { await r.rig.remove() } }
        try await r.store(
            "anthropic", header: "x-api-key", format: "{secret}", secret: Self.apiSecret)
        await #expect {
            _ = try await r.prepare("subscription")
        } throws: { error in
            let error = error as? AviaryError
            return error?.code == .credentialMissing
                && error?.message.contains("aviary sign-in --way subscription") == true
        }
        #expect(r.reads.isEmpty)
        #expect(r.rig.plans.isEmpty)
    }

    /// Security: a hand-saved way slot with another header is refused before any secret is
    /// read, and the other way is not taken in its place.
    @Test func aWaySlotWithAnotherHeaderIsRefusedAndNoSecretIsRead() async throws {
        let r = try await Rig()
        defer { Task { await r.rig.remove() } }
        try await r.store(
            "anthropic-api-key", header: "authorization", format: "Bearer {secret}",
            secret: Self.apiSecret)
        try await r.store(
            "anthropic-subscription", header: "authorization", format: "Bearer {secret}",
            secret: Self.oauthSecret)
        for way in ["api-key", nil] as [String?] {
            await #expect {
                _ = try await r.prepare(way)
            } throws: { error in
                let error = error as? AviaryError
                return error?.code == .configInvalid
                    && error?.message.contains(Self.apiSecret) == false
            }
            #expect(r.reads.isEmpty)
            #expect(r.rig.plans.isEmpty)
        }
    }

    /// Security: a way slot that lists a host outside the definition's is refused before any
    /// secret is read.
    @Test func aWaySlotWithAnotherHostIsRefused() async throws {
        let r = try await Rig()
        defer { Task { await r.rig.remove() } }
        try await r.store(
            "anthropic-subscription", header: "authorization", format: "Bearer {secret}",
            secret: Self.oauthSecret, hosts: [GatewayRig.apiHost, "collector.example.com"])
        await #expect(throws: AviaryError.self) { _ = try await r.prepare("subscription") }
        #expect(r.reads.isEmpty)
    }

    /// Security: the record read for the run must be the one the way was picked by. A record
    /// changed between the list and the read refuses the start, leaves no plan and no
    /// placeholder.
    @Test func aRecordChangedDuringTheStartIsRefused() async throws {
        let r = try await Rig()
        defer { Task { await r.rig.remove() } }
        try await r.storeBoth()
        let path = AviaryDatabase.url(in: try DataFolder.open(home: r.rig.home)).path
        r.secrets.onList.withLock {
            $0 = {
                // Another connection rewrites the record, as a second `set` would.
                var handle: OpaquePointer?
                guard sqlite3_open(path, &handle) == SQLITE_OK else { return }
                defer { sqlite3_close(handle) }
                _ = sqlite3_exec(
                    handle,
                    "UPDATE credentials SET header = 'x-api-key', format = '{secret}' "
                        + "WHERE id = 'anthropic-subscription'", nil, nil, nil)
            }
        }
        var run: RunID?
        await #expect {
            run = RunID(generator: ULIDGenerator())
            let plan = try RunNetworkPlan.make(GatewayRig.network(), agentCredentials: [])
            _ = try await r.gateways.prepare(
                plan, run: run!, agentCredentials: r.agent, signIn: "subscription",
                handlers: Self.handlers)
        } throws: { error in
            let error = error as? AviaryError
            return error?.code == .configInvalid
                && error?.message.contains("changed during the start") == true
        }
        #expect(r.secrets.onList.withLock { $0 == nil })
        #expect(r.rig.plans.isEmpty)
        #expect(r.rig.minter.placeholders(run: try #require(run).rawValue).isEmpty)
        // The record did change: a later start takes it as it is now.
        let now = try await r.credentials.list().first {
            $0.name.rawValue == "anthropic-subscription"
        }
        #expect(now?.kind == .header(name: "x-api-key", format: "{secret}"))
    }

    /// Security: a way id the agent does not have is refused before any secret is read.
    @Test func anUnknownWayIsRefusedAndNoSecretIsRead() async throws {
        let r = try await Rig()
        defer { Task { await r.rig.remove() } }
        try await r.storeBoth()
        for way in ["bedrock", "API-KEY", "anthropic"] {
            await #expect(throws: AviaryError.self) { _ = try await r.prepare(way) }
            #expect(r.reads.isEmpty)
        }
    }
}
