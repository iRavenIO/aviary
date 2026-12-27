import AviaryConfig
import AviaryCredentials
import AviaryGateway
import AviaryKit
import AviaryStorage
import AviaryVM
import Foundation
import Testing

@testable import AviaryRuns

// The OpenAI key rides only on a rule with the
// `openai-responses` request schema, in both network modes. An agent whose
// `agents.<id>.enabled` is false is refused at run start. Each guard has a negative test.

@Suite("Agent credential schema and the enabled switch")
struct AgentCredentialSchemaTests {
    static let openAISecret = "sk-proj-OPENAI-MARKER-0123456789"
    static let handlers = RunGatewayHandlers(stopped: { _ in }, alert: { _ in })

    static func codexRules() throws -> [GatewayRule] {
        AgentRules.builtIn(try AgentRulesCodexTests.codex().rules, from: BuiltInRulesTests.shipped)
    }

    static func network(
        _ mode: ConfigNetworkMode, allow: [ConfigRule]? = nil
    ) -> ConfigRun.Network {
        var network = ConfigRun.Network(mode: mode)
        network.allow = allow
        return network
    }

    static func refusal(
        _ network: ConfigRun.Network, agentRules: [GatewayRule]
    ) -> AviaryError? {
        do {
            _ = try RunNetworkPlan.make(network, agentRules: agentRules, agentCredentials: [])
            return nil
        } catch {
            return error
        }
    }

    // MARK: Configuration rules

    /// Security: a configuration allow rule that names the `openai` slot without the schema is
    /// refused, in both modes, with or without the Codex rules.
    @Test func anAllowRuleWithTheOpenAICredentialAndNoSchemaIsRefused() throws {
        let rules: [ConfigRule] = [
            ConfigRule(credential: "openai", host: "api.openai.com"),
            ConfigRule(credential: "openai", host: "api.openai.com", schema: "anthropic-messages"),
            ConfigRule(credential: "openai", host: "files.example.com", paths: ["/v1/files"]),
        ]
        for rule in rules {
            for mode in [ConfigNetworkMode.allowlist, .open] {
                for agent in [try Self.codexRules(), []] {
                    let error = Self.refusal(
                        Self.network(mode, allow: [rule]), agentRules: agent)
                    #expect(error?.code == .configInvalid, "\(rule) \(mode)")
                    #expect(error?.message.contains("run.network.allow") == true)
                    #expect(error?.message.contains("openai-responses") == true)
                }
            }
        }
    }

    /// The same rule with the Responses schema is taken, so the guard is the schema only.
    @Test func anAllowRuleWithTheOpenAICredentialAndTheSchemaIsTaken() throws {
        let rule = ConfigRule(
            credential: "openai", host: "api.openai.com", id: "mine", methods: ["POST"],
            paths: ["/v1/responses"], schema: "openai-responses")
        let plan = try RunNetworkPlan.make(
            Self.network(.allowlist, allow: [rule]), agentRules: try Self.codexRules(),
            agentCredentials: [])
        #expect(
            plan.rules.map(\.id) == [
                "openai-responses", "openai-chatgpt", "openai-chatgpt-models",
                "openai-chatgpt-accounts", "mine",
            ])
    }

    /// The Anthropic credential is not changed by this guard.
    @Test func anAllowRuleWithTheAnthropicCredentialIsStillTaken() throws {
        let rule = ConfigRule(credential: "anthropic", host: "api.anthropic.com")
        let plan = try RunNetworkPlan.make(
            Self.network(.allowlist, allow: [rule]), agentCredentials: [])
        #expect(plan.slots == ["anthropic"])
    }

    // MARK: Agent rules and open mode

    /// Security: an agent rule that carries the `openai` slot without the schema is refused in
    /// both modes, since a live switch may put either set in place.
    @Test func anAgentRuleWithTheOpenAICredentialAndNoSchemaIsRefused() {
        var bare = GatewayRule(
            id: "openai-everything", host: "api.openai.com", port: 443, credential: "openai")
        bare.schema = nil
        for mode in [ConfigNetworkMode.allowlist, .open] {
            let error = Self.refusal(Self.network(mode), agentRules: [bare])
            #expect(error?.code == .configInvalid)
            #expect(error?.message.contains("openai-everything") == true)
        }
    }

    /// Security: in open mode the Codex rule keeps its schema, method and path, so no other
    /// path of api.openai.com and no other host gets the key.
    @Test func openModeKeepsTheCodexKeyOnTheSchemaRuleOnly() throws {
        let codex = try Self.codexRules()
        #expect(AgentRules.opened(codex) == codex)
        let plan = try RunNetworkPlan.make(
            Self.network(.open), agentRules: codex, agentCredentials: [])
        #expect(plan.modeRules.open == codex)
        for rules in [plan.rules, plan.modeRules.open, plan.modeRules.allowlist] {
            let keyed = rules.filter { $0.credential == "openai" }
            #expect(keyed.count == 1)
            // The key rule and the three ChatGPT rules.
            #expect(rules.filter { $0.credential != nil }.count == 4)
            for rule in keyed {
                #expect(rule.credential == "openai")
                #expect(rule.host == "api.openai.com")
                #expect(rule.schema == "openai-responses")
                #expect(rule.methods == ["POST"] && rule.paths == ["/v1/responses"])
            }
        }
    }

    /// Security: open mode opens hosts, never the scope of a credential. The
    /// four Anthropic rules stay exact, so the API key or the subscription token rides only on
    /// them. Without the fix every rule here was opened to every method and path.
    @Test func openModeKeepsTheClaudeRulesExact() throws {
        let claude = AgentRules.builtIn(
            try AgentRulesCodexTests.claude().rules, from: BuiltInRulesTests.shipped)
        #expect(AgentRules.opened(claude) == claude)
        #expect(
            AgentRules.opened(BuiltInRulesTests.shipped.table["anthropic-messages"] ?? []) == claude
        )
        #expect(claude.count == 4 && claude.allSatisfy { $0.credential == "anthropic" })
        let plan = try RunNetworkPlan.make(
            Self.network(.open), agentRules: claude, agentCredentials: [])
        #expect(plan.rules.filter { $0.credential == "anthropic" } == claude)
        #expect(plan.modeRules.open == claude)
    }

    /// Security: any rule that names a credential, the agent's own or not,
    /// is kept exact in open mode; a schema rule with no credential is still opened.
    @Test func openModeKeepsEveryCredentialRuleExact() {
        let keyed = GatewayRule(
            id: "own", host: "api.example.com", port: 443, methods: ["GET"], paths: ["/x"],
            credential: "custom", maxRequestBytes: 0, websocket: false, schema: nil)
        #expect(AgentRules.opened([keyed]) == [keyed])
        let checked = GatewayRule(
            id: "checked", host: "api.example.com", port: 443, methods: ["POST"],
            paths: ["/v1/messages"], credential: nil, maxRequestBytes: 10, websocket: false,
            schema: "anthropic-messages")
        let opened = AgentRules.opened([checked])
        #expect(opened.first?.paths.isEmpty == true && opened.first?.schema == nil)
        #expect(opened.first?.methods == AgentRules.everyMethod)
    }

    /// The bundled Codex plan passes in both modes.
    @Test func theBundledCodexPlanPasses() throws {
        for mode in [ConfigNetworkMode.allowlist, .open] {
            let plan = try RunNetworkPlan.make(
                Self.network(mode), agentRules: try Self.codexRules(), agentCredentials: [])
            #expect(plan.slots == ["openai", "openai-chatgpt"])
        }
    }

    /// Security, end to end: the gateway's plan of a Codex run in open mode binds the key to
    /// the schema rule only.
    @Test func theGatewayPlanOfAnOpenCodexRunBindsTheKeyToTheSchemaRule() async throws {
        let r = try await AgentRulesCodexTests.Rig()
        defer { Task { await r.rig.remove() } }
        try await r.storeOpenAI()
        let codex = try AgentRulesCodexTests.codex()
        let plan = try RunNetworkPlan.make(
            Self.network(.open),
            agentRules: AgentRules.builtIn(codex.rules, from: BuiltInRulesTests.shipped),
            agentCredentials: [])
        let run = RunID(generator: ULIDGenerator())
        _ = try await r.gateways.prepare(
            plan, run: run, agentCredentials: RunAgentCredential.from(codex), signIn: nil,
            handlers: Self.handlers)
        let entry = try #require(r.entry(run))
        let keyed = entry.rules.filter { $0.credential != nil }
        #expect(keyed.map(\.id) == ["openai-responses"])
        #expect(keyed.allSatisfy { $0.schema == "openai-responses" })
    }

    // MARK: The coordinator

    /// Security: the coordinator refuses the rule before a run exists and before any image or
    /// VM work.
    @Test func theRunStartRefusesTheRuleBeforeAnyVMWork() async throws {
        let w = World()
        w.config.set(
            FrozenRunConfig(
                configHash: "h",
                network: Self.network(
                    .allowlist, allow: [ConfigRule(credential: "openai", host: "api.openai.com")])
            ))
        await Self.expectRefused(w, request: w.request(), naming: "openai-responses")
    }

    // MARK: The enabled switch

    static func expectRefused(
        _ w: World, request: StartRunRequest, naming: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        do {
            _ = try await w.coordinator.start(request) { _ in }
            Issue.record("the run started", sourceLocation: sourceLocation)
            w.agentExits()
        } catch let error as AviaryError {
            #expect(error.code == .configInvalid, sourceLocation: sourceLocation)
            #expect(error.message.contains(naming), sourceLocation: sourceLocation)
        } catch {
            Issue.record("unexpected \(error)", sourceLocation: sourceLocation)
        }
        #expect(w.records.runs.isEmpty, sourceLocation: sourceLocation)
        #expect(!w.log.has("images.choose"), sourceLocation: sourceLocation)
        #expect(w.vms.firstChannels == nil, sourceLocation: sourceLocation)
    }

    /// Security: a run of a bundled agent whose `enabled` is false is refused before a run
    /// exists and before any image or VM work.
    @Test(arguments: ["claude-code", "codex"])
    func aDisabledAgentIsRefusedAtRunStart(_ agentId: String) async {
        let w = World()
        w.config.set(FrozenRunConfig(configHash: "h", agentEnabled: false))
        var request = w.request()
        request.agentId = agentId
        await Self.expectRefused(w, request: request, naming: "agents.\(agentId).enabled")
    }

    /// The effective configuration of each bundled agent: enabled by default, disabled by
    /// `enabled: false` in the Global file. Through the real loader and resolver, in a
    /// temporary home.
    @Test(arguments: ["claude-code", "codex"])
    func theEnabledSwitchIsReadFromTheEffectiveConfiguration(_ agentId: String) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-enabled-\(UUID().uuidString)", isDirectory: true)
        let root = home.appendingPathComponent(".aviary", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let loader = ConfigLoader(
            homeDirectory: home.path, fileSystem: LocalConfigFileSystem(),
            physicalMemory: 16 << 30, clock: { Date(timeIntervalSince1970: 0) })
        let resolver = RunConfigResolver(physicalMemory: 16 << 30)

        let plain = try resolver.resolve(loader.load(), projectFolder: nil)
        #expect(LiveRunConfigResolver.agentEnabled(plain.config.tree, agentId: agentId))

        let file = "schema: 1\nkind: Global\nagents:\n  \(agentId):\n    enabled: false\n"
        try Data(file.utf8).write(
            to: root.appendingPathComponent("config.yaml"))
        let off = try resolver.resolve(loader.load(), projectFolder: nil)
        #expect(!LiveRunConfigResolver.agentEnabled(off.config.tree, agentId: agentId))
        for other in ["claude-code", "codex"] where other != agentId {
            #expect(LiveRunConfigResolver.agentEnabled(off.config.tree, agentId: other))
        }
    }
}
