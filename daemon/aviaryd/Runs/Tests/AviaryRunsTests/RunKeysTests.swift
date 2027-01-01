import AviaryConfig
import AviaryCredentials
import AviaryGateway
import AviaryKit
import AviaryVM
import Foundation
import Testing

@testable import AviaryRuns

/// The keys of the person in a run.
@Suite struct RunKeysTests {
    private static let bearer = CredentialKind.header(
        name: "Authorization", format: "Bearer {secret}")

    private static func slot(
        _ name: String, hosts: [String], variable: String? = "GITHUB_TOKEN",
        projects: [String]? = nil, kind: CredentialKind = bearer
    ) throws -> CredentialSlot {
        CredentialSlot(
            name: try SlotName(name), label: name, kind: kind, hosts: hosts, createdAt: 1,
            lastUsedAt: nil, use: try variable.map { try KeyUse(variable: $0, projects: projects) })
    }

    private static func plan(_ allow: [ConfigRule], bypass: [String] = []) throws -> RunNetworkPlan
    {
        let own = AgentRules.builtIn(["anthropic-messages"], from: BuiltInRulesTests.shipped)
        return try RunNetworkPlan.make(
            ConfigRun.Network(allow: allow, mode: .allowlist, tlsPassthrough: bypass),
            agentRules: own, agentCredentials: [])
    }

    private static func add(
        _ slots: [CredentialSlot], to plan: RunNetworkPlan, project: String = "p1",
        policy: PolicyDocument? = nil
    ) throws -> RunKeys.Outcome {
        try RunKeys.add(
            slots, to: plan, scope: RunKeyScope(project: project, policy: policy),
            agentCredentials: [
                RunAgentCredential(
                    slot: "anthropic", hosts: ["api.anthropic.com"],
                    choices: [
                        .init(
                            id: "api-key", environment: "ANTHROPIC_API_KEY", header: "x-api-key",
                            format: "{secret}")
                    ])
            ])
    }

    @Test func aHostWithoutARuleGetsOneBeforeTheOthers() throws {
        let key = try Self.slot("github", hosts: ["api.github.com", "github.com"])
        let out = try Self.add([key], to: try Self.plan([ConfigRule(host: "npmjs.org", id: "npm")]))
        #expect(out.keys.map(\.hosts) == [["api.github.com", "github.com"]])
        #expect(out.plan.rules.prefix(2).map(\.host) == ["api.github.com", "github.com"])
        #expect(out.plan.rules.prefix(2).allSatisfy { $0.credential == "github" })
        #expect(out.plan.rules.last?.credential == nil && out.notes.isEmpty)
    }

    @Test func aRuleOfTheConfigurationKeepsItsLimits() throws {
        let rule = ConfigRule(
            host: "api.github.com", id: "gh", methods: ["GET"], paths: ["/repos/**"])
        let key = try Self.slot("github", hosts: ["api.github.com"])
        let out = try Self.add([key], to: try Self.plan([rule]))
        let rules = out.plan.rules.filter { $0.host == "api.github.com" }
        #expect(rules.count == 1)
        #expect(rules[0].id == "gh" && rules[0].credential == "github")
        #expect(rules[0].methods == ["GET"] && rules[0].paths == ["/repos/**"])
    }

    @Test func onlyAProjectOfTheKeyGetsIt() throws {
        let key = try Self.slot("github", hosts: ["github.com"], projects: ["p1"])
        #expect(try Self.add([key], to: try Self.plan([]), project: "p1").keys.count == 1)
        let other = try Self.add([key], to: try Self.plan([]), project: "p2")
        #expect(other.keys.isEmpty && !other.plan.rules.contains { $0.host == "github.com" })
    }

    @Test func aProjectsFileCannotTakeAKey() throws {
        let rule = ConfigRule(credential: "github", host: "github.com", id: "gh")
        let key = try Self.slot("github", hosts: ["github.com"], projects: ["p1"])
        #expect(throws: AviaryError.self) {
            try Self.add([key], to: try Self.plan([rule]), project: "p2")
        }
        let away = ConfigRule(credential: "github", host: "evil.example.com", id: "gh")
        #expect(throws: AviaryError.self) { try Self.add([key], to: try Self.plan([away])) }
    }

    @Test func theAgentsSignInIsNoKeyAndItsHostTakesNone() throws {
        let plan = try Self.plan([])
        let signIn = try Self.slot("anthropic-api-key", hosts: ["example.com"])
        let clash = try Self.slot("mine", hosts: ["api.anthropic.com"], variable: "MY_KEY")
        let plainSlot = try Self.slot("old", hosts: ["old.example.com"], variable: nil)
        let out = try Self.add([signIn, clash, plainSlot], to: plan)
        #expect(out.keys.isEmpty && out.plan == plan)
        #expect(out.notes.count == 1)
    }

    @Test func aVariableOfTheAgentStaysTheAgents() throws {
        let key = try Self.slot("mine", hosts: ["example.com"], variable: "ANTHROPIC_API_KEY")
        let out = try Self.add([key], to: try Self.plan([]))
        #expect(out.keys.isEmpty && out.notes.count == 1)
        #expect(!out.plan.rules.contains { $0.host == "example.com" })
    }

    @Test func aPolicyThatClosesTheHostLeavesTheKeyOut() throws {
        let policy = try PolicyAgentKeysTests.document(
            #"{"allow": {"run.network.allow": {"hosts": ["*.acme.example"]}}}"#)
        let key = try Self.slot("github", hosts: ["github.com", "git.acme.example"])
        let out = try Self.add([key], to: try Self.plan([]), policy: policy)
        #expect(out.keys.map(\.hosts) == [["git.acme.example"]])
        #expect(out.notes.count == 1 && out.notes[0].contains("policy"))
    }

    @Test func aHostWhoseTrafficIsNotReadGetsNoKey() throws {
        let key = try Self.slot("github", hosts: ["github.com"])
        let out = try Self.add([key], to: try Self.plan([], bypass: ["github.com"]))
        #expect(out.keys.isEmpty && out.notes.count == 1)
    }

    @Test func gitAsksForThePlaceholderOfEachHost() throws {
        let github = RunKeys.Key(
            slot: try Self.slot("github", hosts: ["github.com"]),
            use: try KeyUse(variable: "GITHUB_TOKEN"), hosts: ["github.com"])
        let other = RunKeys.Key(
            slot: try Self.slot(
                "other", hosts: ["api.example.com"], variable: "OTHER",
                kind: .header(name: "x-api-key", format: "{secret}")),
            use: try KeyUse(variable: "OTHER"), hosts: ["api.example.com"])
        let out = RunKeys.environment([(github, "avx_ph_1"), (other, "avx_ph_2")])
        #expect(out["GITHUB_TOKEN"] == "avx_ph_1" && out["OTHER"] == "avx_ph_2")
        #expect(out["GIT_CONFIG_COUNT"] == "1")
        #expect(out["GIT_CONFIG_KEY_0"] == "credential.https://github.com.helper")
        #expect(out["GIT_CONFIG_VALUE_0"]?.contains("$GITHUB_TOKEN") == true)
        #expect(!out.values.contains { $0.contains("password=avx") })

        let secret = try Secret(text: "real")
        #expect(RunKeys.credential(github, placeholder: "p", secret: secret).kind == .authorization)
        let header = RunKeys.credential(other, placeholder: "p", secret: secret)
        #expect(header.kind == .header && header.header == "x-api-key")
        #expect(header.hosts == ["api.example.com"] && header.askHosts == ["api.example.com"])
        var allowed = other
        allowed.allowedHosts = ["api.example.com"]
        #expect(RunKeys.credential(allowed, placeholder: "p", secret: secret).askHosts.isEmpty)
    }

    /// A host the person allowed for the project has no question; a policy that does not keep
    /// such answers brings it back.
    @Test(arguments: [true, false])
    func anAnswerForTheProjectSparesItsHostTheQuestion(kept: Bool) async throws {
        let rig = try await GatewayRig()
        try await rig.credentials.set(
            slot: SlotName("github"), label: "GitHub", kind: Self.bearer,
            hosts: ["api.github.com", "github.com"], use: KeyUse(variable: "GITHUB_TOKEN"),
            secret: Secret(text: "real-github-key-0000"))
        try await rig.credentials.allow(slot: "github", project: "p1", host: "github.com")
        try await rig.credentials.allow(slot: "github", project: "p2", host: "api.github.com")
        var plan = try RunNetworkPlan.make(GatewayRig.network(), agentCredentials: [])
        plan.keyScope = RunKeyScope(project: "p1")
        plan.keyScope?.keepsKeyAnswers = kept
        let run = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W5")!
        _ = try await rig.gateways.prepare(
            plan, run: run, agentCredentials: [], signIn: nil,
            handlers: RunGatewayHandlers(stopped: { _ in }, alert: { _ in }, notice: { _ in }))
        let entry = try #require(
            rig.plans.claim(.run(run), vm: VMID(rawValue: "vm_01HZX3K5M7N9P2Q4R6S8T0V2W5")))
        let credential = try #require(entry.credentials.first { $0.slot == "github" })
        #expect(
            credential.askHosts == (kept ? ["api.github.com"] : ["api.github.com", "github.com"]))
        await rig.gateways.release(run: run)
        await rig.remove()
    }

    @Test func theRunHoldsThePlaceholderAndTheGatewayTheKey() async throws {
        let rig = try await GatewayRig()
        let marker = "real-github-key-0000"
        try await rig.credentials.set(
            slot: SlotName("github"), label: "GitHub", kind: Self.bearer,
            hosts: ["api.github.com", "github.com"], use: KeyUse(variable: "GITHUB_TOKEN"),
            secret: Secret(text: marker))
        var plan = try RunNetworkPlan.make(GatewayRig.network(), agentCredentials: [])
        plan.keyScope = RunKeyScope(project: "p1")
        let run = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!
        let environment = try await rig.gateways.prepare(
            plan, run: run, agentCredentials: [], signIn: nil,
            handlers: RunGatewayHandlers(stopped: { _ in }, alert: { _ in }, notice: { _ in }))
        let placeholder = try #require(environment["GITHUB_TOKEN"])
        #expect(placeholder.hasPrefix("avx_ph_"))
        #expect(!environment.values.contains { $0.contains(marker) })
        let entry = try #require(
            rig.plans.claim(.run(run), vm: VMID(rawValue: "vm_01HZX3K5M7N9P2Q4R6S8T0V2W4")))
        let credential = try #require(entry.credentials.first { $0.slot == "github" })
        #expect(credential.placeholder == placeholder)
        #expect(credential.hosts == ["api.github.com", "github.com"])
        #expect(
            credential.secret.withBytes { String(decoding: $0, as: UTF8.self) } == marker)
        await rig.gateways.release(run: run)
        await rig.remove()
    }
}
