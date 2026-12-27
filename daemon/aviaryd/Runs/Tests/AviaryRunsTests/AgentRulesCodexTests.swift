import AviaryCredentials
import AviaryGateway
import AviaryImages
import AviaryKit
import AviaryStorage
import AviaryVM
import Foundation
import Testing

@testable import AviaryRuns

// The rules table keyed by rule id, and the gateway plan
// of a Codex run. The OpenAI key is a secret at the trust boundary: each guard has a negative
// test.

@Suite("Agent rules: the table and Codex")
struct AgentRulesCodexTests {
    static let openAISecret = "sk-proj-OPENAI-MARKER-0123456789"
    static let anthropicSecret = "sk-ant-api03-ANTHROPIC-MARKER-0123456789"
    static let openAIHost = "api.openai.com"
    static let handlers = RunGatewayHandlers(stopped: { _ in }, alert: { _ in })

    /// The definition the app bundles, read from the source tree.
    static func codex() throws -> AgentDefinition {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        url.appendPathComponent("apps/Aviary/Resources/agents/codex.json")
        return try AgentDefinition.load(contentsOf: url)
    }

    static func claude() throws -> AgentDefinition {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        url.appendPathComponent("apps/Aviary/Resources/agents/claude-code.json")
        return try AgentDefinition.load(contentsOf: url)
    }

    // MARK: The table

    @Test func codexGetsOneResponsesRule() throws {
        let rules = AgentRules.builtIn(try Self.codex().rules, from: BuiltInRulesTests.shipped)
            .filter { $0.credential == "openai" }
        #expect(
            rules == [
                GatewayRule(
                    id: "openai-responses", host: "api.openai.com", port: 443, methods: ["POST"],
                    paths: ["/v1/responses"], credential: "openai",
                    maxRequestBytes: 32 * 1024 * 1024, websocket: false,
                    schema: "openai-responses")
            ])
    }

    /// Claude's rules are exactly what they were before the table.
    @Test func claudeRulesAreUnchanged() throws {
        func model(_ id: String, _ path: String) -> GatewayRule {
            GatewayRule(
                id: id, host: "api.anthropic.com", port: 443, methods: ["POST"], paths: [path],
                credential: "anthropic", maxRequestBytes: 32 * 1024 * 1024, schema: id)
        }
        func read(_ id: String, _ path: String) -> GatewayRule {
            GatewayRule(
                id: id, host: "api.anthropic.com", port: 443, methods: ["GET"], paths: [path],
                credential: "anthropic", maxRequestBytes: 0, schema: nil)
        }
        let expected = [
            model("anthropic-messages", "/v1/messages"),
            model("anthropic-count-tokens", "/v1/messages/count_tokens"),
            read("anthropic-settings", "/api/claude_code/settings"),
            read("anthropic-policy-limits", "/api/claude_code/policy_limits"),
        ]
        #expect(
            AgentRules.builtIn(try Self.claude().rules, from: BuiltInRulesTests.shipped) == expected
        )
        #expect(
            AgentRules.builtIn(
                ["anthropic-messages", "anthropic-messages"], from: BuiltInRulesTests.shipped)
                == expected)
        // Only the ids of the table give rules; a row that comes with another is not an id.
        #expect(
            AgentRules.builtIn(
                ["anthropic-count-tokens", "anthropic-account", "x"],
                from: BuiltInRulesTests.shipped
            ).isEmpty)
        #expect(
            AgentRules.builtIn(
                ["anthropic-settings", "anthropic-policy-limits"], from: BuiltInRulesTests.shipped
            ).isEmpty)
    }

    /// The table names providers, never an agent, and every rule is POST only without a
    /// WebSocket. The exceptions are the two ChatGPT reads, GETs with no body and no schema, which have their own test in `RunCodexChatGPTTests`, and the two
    /// Claude Code start-up reads, tested below.
    @Test func everyTableRuleIsPostOnlyWithASchemaAndACredential() {
        let reads = [
            "openai-chatgpt-models", "openai-chatgpt-accounts", "anthropic-settings",
            "anthropic-policy-limits",
        ]
        for (id, rules) in BuiltInRulesTests.shipped.table {
            #expect(!id.contains("claude") && !id.contains("codex"))
            for rule in rules where !reads.contains(rule.id) {
                #expect(rule.methods == ["POST"] && !rule.websocket && rule.port == 443)
                #expect(rule.schema == rule.id && rule.credential != nil)
                #expect(rule.maxRequestBytes == AgentRules.modelRequestBytes)
            }
        }
    }

    /// Security: the two Anthropic reads are GET only, with no body, no schema and no
    /// WebSocket, each on its one exact path of api.anthropic.com with the messages credential.
    @Test func theAnthropicReadsAreGetOnlyWithNoBody() {
        let rules = BuiltInRulesTests.shipped.table["anthropic-messages"] ?? []
        let reads = rules.filter { $0.schema == nil }
        #expect(reads.map(\.id) == ["anthropic-settings", "anthropic-policy-limits"])
        #expect(
            reads.map(\.paths) == [
                ["/api/claude_code/settings"], ["/api/claude_code/policy_limits"],
            ])
        for rule in reads {
            #expect(rule.methods == ["GET"] && rule.maxRequestBytes == 0 && !rule.websocket)
            #expect(rule.host == "api.anthropic.com" && rule.port == 443)
            #expect(rule.credential == "anthropic")
        }
        // No other table rule reaches a path under /api/ or takes a GET on the host.
        for rule in rules where rule.schema != nil {
            #expect(rule.methods == ["POST"])
            #expect(rule.paths.allSatisfy { $0.hasPrefix("/v1/") })
        }
    }

    // MARK: Decoder check

    @Test func bundledDefinitionsNameTheDecoderOfTheirRules() throws {
        try AgentRules.checkDecoder(try Self.codex(), from: BuiltInRulesTests.shipped)
        try AgentRules.checkDecoder(try Self.claude(), from: BuiltInRulesTests.shipped)
    }

    /// Security: a definition whose `decoder` does not match its schema rules is refused.
    @Test func aDecoderThatDoesNotMatchItsRulesIsRefused() {
        let cases: [(String?, [String])] = [
            ("anthropic-messages", ["openai-responses"]),
            ("openai-responses", ["anthropic-messages"]),
            (nil, ["openai-responses"]),
            (nil, ["anthropic-messages"]),
            ("openai-responses", ["openai-responses", "anthropic-messages"]),
        ]
        for (decoder, ids) in cases {
            #expect(
                AgentRules.decoderProblem(
                    decoder: decoder, ruleIds: ids, from: BuiltInRulesTests.shipped) != nil,
                "\(decoder ?? "nil") \(ids)")
        }
        #expect(
            AgentRules.decoderProblem(decoder: nil, ruleIds: [], from: BuiltInRulesTests.shipped)
                == nil)
        #expect(
            AgentRules.decoderProblem(
                decoder: nil, ruleIds: ["anthropic-account"], from: BuiltInRulesTests.shipped)
                == nil)
        let bad = AgentDefinition(
            id: "a", name: "A", command: "a",
            install: .init(script: "s ${version}", version: "1.2.3", verify: "a"),
            rules: ["openai-responses"], decoder: "anthropic-messages")
        #expect(throws: AviaryError.self) {
            try AgentRules.checkDecoder(bad, from: BuiltInRulesTests.shipped)
        }
    }

    // MARK: The Codex plan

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

        func storeOpenAI(hosts: [String] = [AgentRulesCodexTests.openAIHost]) async throws {
            try await credentials.set(
                slot: SlotName("openai-api-key"), label: "OpenAI",
                kind: .header(name: "Authorization", format: "Bearer {secret}"), hosts: hosts,
                secret: Secret(text: AgentRulesCodexTests.openAISecret))
        }

        func storeAnthropic() async throws {
            try await credentials.set(
                slot: SlotName("anthropic-api-key"), label: "Anthropic",
                kind: .header(name: "x-api-key", format: "{secret}"),
                hosts: ["api.anthropic.com"],
                secret: Secret(text: AgentRulesCodexTests.anthropicSecret))
        }

        func prepare(rules: [GatewayRule], agent: [RunAgentCredential]) async throws(AviaryError)
            -> (run: RunID, environment: [String: String])
        {
            let run = RunID(generator: ULIDGenerator())
            let plan = try RunNetworkPlan.make(
                ConfigRun.Network(mode: .allowlist), agentRules: rules, agentCredentials: [])
            secrets.reads.withLock { $0 = [] }
            let environment = try await gateways.prepare(
                plan, run: run, agentCredentials: agent, signIn: nil, handlers: handlers)
            return (run, environment)
        }

        func entry(_ run: RunID) -> GatewayPlanEntry? {
            rig.plans.claim(.run(run), vm: VMID(rawValue: "vm-\(run.rawValue)"))
        }

        var reads: [String] { secrets.reads.withLock { $0 } }
    }

    /// Security: the run environment of a Codex plan holds a placeholder, never the stored key;
    /// the key lives only in the gateway's plan, for the `openai` slot.
    @Test func theCodexEnvironmentHoldsAPlaceholderNotTheKey() async throws {
        let r = try await Rig()
        defer { Task { await r.rig.remove() } }
        try await r.storeOpenAI()
        let codex = try Self.codex()
        let run = try await r.prepare(
            rules: AgentRules.builtIn(codex.rules, from: BuiltInRulesTests.shipped),
            agent: RunAgentCredential.from(codex))
        #expect(Set(run.environment.keys) == ["OPENAI_API_KEY"])
        let value = try #require(run.environment["OPENAI_API_KEY"])
        #expect(value.hasPrefix("avx_ph_"))
        #expect(!run.environment.values.contains { $0.contains(Self.openAISecret) })
        #expect(!value.contains("OPENAI-MARKER"))
        let entry = try #require(r.entry(run.run))
        let credential = try #require(entry.credentials.first)
        #expect(entry.credentials.count == 1)
        #expect(credential.slot == "openai")
        #expect(credential.header == "authorization")
        #expect(credential.prefix == "Bearer ")
        #expect(credential.placeholder == value)
        #expect(try credential.secret.constantTimeEquals(Secret(text: Self.openAISecret)))
    }

    /// Security: a rule that sends the `openai` slot to api.anthropic.com is refused at run
    /// start and leaves no plan.
    @Test func theOpenAIKeyToAnotherHostIsRefused() async throws {
        let r = try await Rig()
        defer { Task { await r.rig.remove() } }
        try await r.storeOpenAI()
        let codex = try Self.codex()
        let wrong = GatewayRule(
            id: "openai-responses", host: "api.anthropic.com", port: 443, methods: ["POST"],
            paths: ["/v1/responses"], credential: "openai",
            maxRequestBytes: AgentRules.modelRequestBytes, schema: "openai-responses")
        var refused: AviaryError?
        var leaked: RunID?
        do {
            leaked = try await r.prepare(rules: [wrong], agent: RunAgentCredential.from(codex)).run
        } catch {
            refused = error
        }
        #expect(leaked == nil)
        #expect(refused?.code == .configInvalid)
        #expect(refused?.message.contains("does not list") == true)
        #expect(!(refused?.message.contains(Self.openAISecret) ?? false))
    }

    /// Security: a Codex plan has no `anthropic` slot, so a stored Anthropic key is never read
    /// and the gateway holds nothing to swap an Anthropic placeholder for on api.openai.com.
    @Test func aCodexPlanHasNoAnthropicSlot() async throws {
        let r = try await Rig()
        defer { Task { await r.rig.remove() } }
        try await r.storeOpenAI()
        try await r.storeAnthropic()
        let codex = try Self.codex()
        let rules = AgentRules.builtIn(codex.rules, from: BuiltInRulesTests.shipped)
        let plan = try RunNetworkPlan.make(
            ConfigRun.Network(mode: .allowlist), agentRules: rules, agentCredentials: [])
        #expect(plan.slots == ["openai", "openai-chatgpt"])
        #expect(!plan.rules.contains { $0.credential == "anthropic" })
        let run = try await r.prepare(rules: rules, agent: RunAgentCredential.from(codex))
        #expect(r.reads == ["openai-api-key"])
        let entry = try #require(r.entry(run.run))
        #expect(entry.credentials.map(\.slot) == ["openai"])
        for credential in entry.credentials {
            #expect(!(try credential.secret.constantTimeEquals(Secret(text: Self.anthropicSecret))))
        }
        // The one credential is bound to the OpenAI host's rule only.
        #expect(entry.rules.filter { $0.credential == "openai" }.map(\.host) == [Self.openAIHost])
    }
}
