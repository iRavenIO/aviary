import AviaryConfig
import AviaryCredentials
import AviaryGateway
import AviaryImages
import AviaryKit
import AviaryStorage
import AviaryVM
import Foundation
import Testing

@testable import AviaryRuns

// Codex with a ChatGPT subscription. The ChatGPT token is a person's
// session, so every guard has a negative test: the rule is one endpoint only, the
// VM's sign-in file holds no secret, and the API-key way's rules and arguments are not mixed
// with the ChatGPT way's. Every sign-in file lives in a temporary home folder.

@Suite("Codex with a ChatGPT subscription")
struct RunCodexChatGPTTests {
    static let host = "chatgpt.com"
    static let path = "/backend-api/codex/responses"
    static let models = "/backend-api/codex/models"
    static let accounts = "/backend-api/wham/accounts/check"
    static let ids = ["openai-chatgpt", "openai-chatgpt-models", "openai-chatgpt-accounts"]
    static let handlers = RunGatewayHandlers(stopped: { _ in }, alert: { _ in })

    static func exact(id: String = "mine") -> ConfigRule {
        ConfigRule(
            credential: "openai-chatgpt", host: host, id: id, methods: ["POST"], paths: [path],
            schema: "openai-chatgpt")
    }

    static func refusal(_ rule: ConfigRule, mode: ConfigNetworkMode = .allowlist) -> AviaryError? {
        var network = ConfigRun.Network(mode: mode)
        network.allow = [rule]
        do {
            _ = try RunNetworkPlan.make(
                network,
                agentRules: AgentRules.builtIn(
                    try AgentRulesCodexTests.codex().rules, from: BuiltInRulesTests.shipped),
                agentCredentials: [])
            return nil
        } catch {
            return error as? AviaryError
        }
    }

    // MARK: The table

    @Test func theChatGPTRuleIsTheOneEndpoint() throws {
        let rules = AgentRules.builtIn(
            try AgentRulesCodexTests.codex().rules, from: BuiltInRulesTests.shipped)
        #expect(rules.map(\.id) == ["openai-responses"] + Self.ids)
        let rule = rules[1]
        #expect(rule.host == Self.host && rule.port == 443)
        #expect(rule.methods == ["POST"] && rule.paths == [Self.path])
        #expect(rule.credential == "openai-chatgpt" && rule.schema == "openai-chatgpt")
        #expect(!rule.websocket)
        #expect(AgentRules.schemaDecoders["openai-chatgpt"] == "openai-responses")
        #expect(AgentRules.credentialSchemas["openai-chatgpt"] == "openai-chatgpt")
        #expect(AgentRules.credentialEndpoints["openai-chatgpt"] == Array(rules[1...]))
        try AgentRules.checkDecoder(AgentRulesCodexTests.codex(), from: BuiltInRulesTests.shipped)
        // Open mode keeps the rule as it is: the token never rides on another path.
        #expect(AgentRules.opened([rule]) == [rule])
    }

    /// The model list is the one read-only endpoint beside the Responses call.
    /// GET only, no body, no schema (so it is neither checked nor decoded as a Responses call),
    /// no WebSocket, and open mode keeps it as it is.
    @Test func theModelListRuleIsOneReadOnlyEndpoint() throws {
        let rules = AgentRules.builtIn(
            try AgentRulesCodexTests.codex().rules, from: BuiltInRulesTests.shipped)
        let rule = rules[2]
        #expect(rule.id == "openai-chatgpt-models")
        #expect(rule.host == Self.host && rule.port == 443 && rule.networkProtocol == "http")
        #expect(rule.methods == ["GET"] && rule.paths == [Self.models])
        #expect(rule.credential == "openai-chatgpt" && rule.schema == nil)
        #expect(rule.maxRequestBytes == 0 && !rule.websocket)
        #expect(AgentRules.opened([rule]) == [rule])
        #expect(AgentRules.credentialEndpoints.count == 1)
        #expect(AgentRules.credentialEndpoints["openai-chatgpt"]?.count == 3)
        let check = rules[3]
        #expect(check.id == "openai-chatgpt-accounts")
        #expect(check.host == Self.host && check.port == 443 && check.networkProtocol == "http")
        #expect(check.methods == ["GET"] && check.paths == [Self.accounts])
        #expect(check.credential == "openai-chatgpt" && check.schema == nil)
        #expect(check.maxRequestBytes == 0 && !check.websocket)
        #expect(AgentRules.opened([check]) == [check])
        #expect(rules.count == 4)
    }

    /// Security: a rule naming the slot on the model list is taken only when exact;
    /// a near copy (sub path, longer segment, other method, a schema, a WebSocket, another
    /// port, a wildcard, a look-alike host, a sub domain, the sign-in host) is refused.
    @Test func aRuleThatWidensTheModelListIsRefused() {
        func rule(
            host: String = Self.host, port: Int? = nil, methods: [String] = ["GET"],
            paths: [String] = [Self.models], schema: String? = nil, websocket: Bool? = nil
        ) -> ConfigRule {
            ConfigRule(
                credential: "openai-chatgpt", host: host, methods: methods, paths: paths,
                port: port, schema: schema, websocket: websocket)
        }
        let wide: [ConfigRule] = [
            rule(paths: [Self.models + "/x"]),
            rule(paths: [Self.models + "X"]),
            rule(paths: [Self.models + "/*"]),
            rule(paths: ["/backend-api/codex/*"]),
            rule(paths: [Self.accounts + "/x"]),
            rule(paths: [Self.accounts + "X"]),
            rule(methods: ["POST"], paths: [Self.accounts]),
            rule(paths: [Self.accounts], schema: "openai-chatgpt"),
            rule(paths: [Self.accounts], websocket: true),
            rule(host: "api.chatgpt.com", paths: [Self.accounts]),
            rule(paths: ["/backend-api/wham/settings/user"]),
            rule(paths: ["/backend-api/wham/accounts"]),
            rule(paths: ["/backend-api/wham/*"]),
            rule(paths: ["/backend-api/ps/plugins/installed"]),
            rule(paths: [Self.models, Self.accounts]),
            rule(methods: ["POST"], paths: ["/backend-api/ps/mcp"]),
            rule(paths: [Self.models, "/backend-api/wham/settings/user"]),
            rule(paths: []),
            rule(methods: ["POST"]),
            rule(methods: ["GET", "POST"]),
            rule(methods: []),
            rule(methods: ["HEAD"]),
            rule(schema: "openai-chatgpt"),
            rule(websocket: true),
            rule(port: 8443),
            rule(host: "chatgpt.com.evil.example"),
            rule(host: "chatgpt.co"),
            rule(host: "api.chatgpt.com"),
            rule(host: "*.chatgpt.com"),
            rule(host: "auth.openai.com"),
            rule(methods: ["GET"], paths: [Self.path]),
        ]
        for rule in wide {
            for mode in [ConfigNetworkMode.allowlist, .open] {
                let error = Self.refusal(rule, mode: mode)
                #expect(error?.code == .configInvalid, "\(rule)")
                #expect(error?.message.contains(Self.models) == true)
                #expect(error?.message.contains(Self.path) == true)
                #expect(error?.message.contains(Self.accounts) == true)
            }
        }
        #expect(Self.refusal(rule()) == nil)
        #expect(Self.refusal(rule(), mode: .open) == nil)
        #expect(Self.refusal(rule(paths: [Self.accounts])) == nil)
        #expect(Self.refusal(rule(paths: [Self.accounts]), mode: .open) == nil)
    }

    /// Security: an agent rule or a live rule that puts the slot on the model list with
    /// another method or a sub path is refused, and nothing reaches the gateway.
    @Test func anAgentOrLiveRuleThatWidensTheModelListIsRefused() async throws {
        for (methods, path) in [
            (["POST"], Self.models), (["GET"], Self.models + "/x"), (["POST"], Self.accounts),
            (["GET"], Self.accounts + "/x"),
        ] {
            let wide = GatewayRule(
                id: "openai-chatgpt-models", host: Self.host, port: 443, methods: methods,
                paths: [path], credential: "openai-chatgpt", maxRequestBytes: 0)
            #expect(throws: AviaryError.self) {
                _ = try RunNetworkPlan.make(
                    ConfigRun.Network(mode: .allowlist), agentRules: [wide], agentCredentials: [])
            }
        }
        let rig = try await GatewayRig()
        defer { Task { await rig.remove() } }
        rig.configure()
        let launch = try await rig.world.startRunning()
        let wide = GatewayRule(
            id: "allow-1", host: Self.host, port: 443, methods: ["GET"],
            paths: ["/backend-api/wham/settings/user"], credential: "openai-chatgpt")
        await #expect(throws: AviaryError.self) {
            try await rig.gateways.push(allowRule: wide, run: launch.runId)
        }
        #expect(rig.fake.pushed.withLock { $0.isEmpty })
        rig.world.agentExits()
        _ = await rig.world.coordinator.end(of: launch.runId)
    }

    /// The three slots of another name on a fixed destination.
    private static let renamed = [
        ("mine", "chatgpt.com"), ("anthropic", "chatgpt.com"), ("mine", "api.openai.com"),
    ]

    /// Security: the floor goes by where the slot's secret goes, not by the slot's name, for a
    /// rule of the start and a rule added live.
    @Test func aSlotOfAnotherNameKeepsTheFloorOfItsHost() async throws {
        for (slot, host) in Self.renamed {
            let credentials = [RunAgentCredential(slot: slot, hosts: [host], choices: [])]
            var network = ConfigRun.Network(mode: .allowlist)
            network.allow = [
                ConfigRule(credential: slot, host: host, methods: ["POST"], paths: ["/*"])
            ]
            #expect(throws: AviaryError.self, "\(slot) \(host)") {
                _ = try RunNetworkPlan.make(network, agentCredentials: credentials)
            }

            let r = try await Rig()
            let gatewayRig = r.rig
            defer { Task { await gatewayRig.remove() } }
            let run = RunID(generator: ULIDGenerator())
            _ = try await r.gateways.prepare(
                try RunNetworkPlan.make(ConfigRun.Network(mode: .allowlist), agentCredentials: []),
                run: run,
                agentCredentials: credentials, signIn: nil,
                handlers: RunCodexChatGPTTests.handlers)
            _ = r.entry(run)
            let wide = GatewayRule(
                id: "allow-1", host: host, port: 443, methods: ["POST"], paths: ["/*"],
                credential: slot)
            await #expect(throws: AviaryError.self, "\(slot) \(host)") {
                try await r.gateways.push(allowRule: wide, run: run)
            }
            #expect(gatewayRig.fake.pushed.withLock { $0.isEmpty })
        }
    }

    /// The endpoint and the schema of the destination pass for a slot of any name, and the
    /// shipped pairs still pass.
    @Test func theRightRuleOfTheDestinationPasses() throws {
        for (slot, host, path, schema) in [
            ("mine", "chatgpt.com", "/backend-api/codex/responses", "openai-chatgpt"),
            ("mine", "api.openai.com", "/v1/responses", "openai-responses"),
            ("openai", "api.openai.com", "/v1/responses", "openai-responses"),
            ("openai-chatgpt", "chatgpt.com", "/backend-api/codex/responses", "openai-chatgpt"),
        ] {
            var network = ConfigRun.Network(mode: .allowlist)
            network.allow = [
                ConfigRule(
                    credential: slot, host: host, methods: ["POST"], paths: [path], schema: schema)
            ]
            _ = try RunNetworkPlan.make(
                network,
                agentCredentials: [RunAgentCredential(slot: slot, hosts: [host], choices: [])])
        }
    }

    /// Security: a gateway that does not know the run's slots adds no rule with a credential.
    @Test func aLiveRuleWithACredentialNeedsTheRunsSlots() async throws {
        let known = try await Rig()
        let gatewayRig = known.rig
        defer { Task { await gatewayRig.remove() } }
        let run = RunID(generator: ULIDGenerator())
        _ = try await known.gateways.prepare(
            try RunNetworkPlan.make(ConfigRun.Network(mode: .allowlist), agentCredentials: []),
            run: run, agentCredentials: [], signIn: nil,
            handlers: RunCodexChatGPTTests.handlers)
        _ = known.entry(run)
        let other = LiveRunGateways(
            plans: gatewayRig.plans, access: gatewayRig.fake.access, credentials: known.credentials,
            minter: gatewayRig.minter, records: gatewayRig.binding)
        let rule = GatewayRule(
            id: "allow-1", host: "example.com", port: 443, methods: ["POST"], paths: ["/*"],
            credential: "mine")
        await #expect(throws: AviaryError.self) {
            try await other.push(allowRule: rule, run: run)
        }
        #expect(gatewayRig.fake.pushed.withLock { $0.isEmpty })
        try await known.gateways.push(allowRule: rule, run: run)
        #expect(gatewayRig.fake.pushed.withLock { $0.count } == 1)
    }

    /// Security: a project or global rule that names the ChatGPT slot is refused unless it
    /// is exactly POST chatgpt.com /backend-api/codex/responses with its schema, in both modes.
    @Test func aRuleThatWidensTheChatGPTTokenIsRefused() {
        let wide: [ConfigRule] = [
            ConfigRule(credential: "openai-chatgpt", host: Self.host, schema: "openai-chatgpt"),
            ConfigRule(credential: "openai-chatgpt", host: Self.host),
            ConfigRule(
                credential: "openai-chatgpt", host: Self.host, methods: ["POST"],
                paths: ["/backend-api/conversations"], schema: "openai-chatgpt"),
            ConfigRule(
                credential: "openai-chatgpt", host: Self.host, methods: ["GET"],
                paths: [Self.path], schema: "openai-chatgpt"),
            ConfigRule(
                credential: "openai-chatgpt", host: Self.host, methods: ["POST"],
                paths: [Self.path, "/backend-api/me"], schema: "openai-chatgpt"),
            ConfigRule(
                credential: "openai-chatgpt", host: "auth.openai.com", methods: ["POST"],
                paths: [Self.path], schema: "openai-chatgpt"),
            ConfigRule(
                credential: "openai-chatgpt", host: Self.host, methods: ["POST"],
                paths: [Self.path + "/*"], schema: "openai-chatgpt"),
        ]
        for rule in wide {
            for mode in [ConfigNetworkMode.allowlist, .open] {
                let error = Self.refusal(rule, mode: mode)
                #expect(error?.code == .configInvalid, "\(rule)")
                #expect(error?.message.contains("openai-chatgpt") == true)
            }
        }
    }

    /// The exact endpoint is taken, so the guard is the endpoint and nothing more.
    @Test func theExactRuleIsTaken() throws {
        #expect(Self.refusal(Self.exact()) == nil)
    }

    /// Security: an agent rule that names the slot on another path is refused too.
    @Test func anAgentRuleThatWidensTheTokenIsRefused() {
        let wide = GatewayRule(
            id: "openai-chatgpt", host: Self.host, port: 443, methods: ["POST"],
            paths: ["/backend-api/conversations"], credential: "openai-chatgpt",
            maxRequestBytes: AgentRules.modelRequestBytes, schema: "openai-chatgpt")
        #expect(throws: AviaryError.self) {
            _ = try RunNetworkPlan.make(
                ConfigRun.Network(mode: .allowlist), agentRules: [wide], agentCredentials: [])
        }
    }

    /// Security: a rule added live (an access answer) is held to the same limit, and
    /// nothing reaches the gateway.
    @Test func aLiveRuleThatWidensTheTokenIsRefused() async throws {
        let rig = try await GatewayRig()
        defer { Task { await rig.remove() } }
        rig.configure()
        let launch = try await rig.world.startRunning()
        let wide = GatewayRule(
            id: "allow-1", host: Self.host, port: 443, credential: "openai-chatgpt")
        await #expect(throws: AviaryError.self) {
            try await rig.gateways.push(allowRule: wide, run: launch.runId)
        }
        #expect(rig.fake.pushed.withLock { $0.isEmpty })
        // A rule without a credential is not touched by this guard.
        let plain = GatewayRule(id: "allow-2", host: Self.host, port: 443)
        try await rig.gateways.push(allowRule: plain, run: launch.runId)
        #expect(rig.fake.pushed.withLock { $0.count } == 1)
        rig.world.agentExits()
        _ = await rig.world.coordinator.end(of: launch.runId)
    }

    // MARK: The placeholder file

    @Test func theFileHoldsThePlaceholderAndNoSecret() throws {
        let minted = "avx_ph_openai-chatgpt-chatgpt-mac_0123456789abcdef"
        let access = RunSignInFile.accessPlaceholder(minted: minted)
        #expect(access.hasPrefix(minted + "."))
        #expect(access.split(separator: ".", omittingEmptySubsequences: false).count == 3)
        #expect(access.utf8.count <= GatewayWire.maxPlaceholderBytes)
        #expect(!access.contains(" ") && !access.contains(":"))
        let payload = try #require(RunHostFile.jwtPayload(access))
        #expect((payload["exp"] as? NSNumber)?.int64Value == RunSignInFile.placeholderExpiry)

        let account = RunHostFile.Account(
            accountId: "acc-1", claimAccountId: "acc-1", planType: "plus")
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let file = RunSignInFile.homeFile(
            path: ".codex/auth.json", accessToken: access, account: account, now: now)
        #expect(file.path == ".codex/auth.json")
        #expect(file.mode == "0600")
        let root = try #require(
            try JSONSerialization.jsonObject(with: Data(file.data)) as? [String: Any])
        #expect(root["auth_mode"] as? String == "chatgpt")
        #expect(root["OPENAI_API_KEY"] is NSNull)
        #expect(root["last_refresh"] as? String == "2030-03-17T17:46:40.000Z")
        let tokens = try #require(root["tokens"] as? [String: Any])
        #expect(tokens["access_token"] as? String == access)
        #expect(tokens["account_id"] as? String == "acc-1")
        #expect(tokens["refresh_token"] as? String == RunSignInFile.refreshPlaceholder)
        let id = try #require(tokens["id_token"] as? String)
        let claims = try #require(RunHostFile.jwtPayload(id))
        let auth = try #require(claims["https://api.openai.com/auth"] as? [String: Any])
        #expect(auth["chatgpt_account_id"] as? String == "acc-1")
        #expect(auth["chatgpt_plan_type"] as? String == "plus")
    }

    // MARK: The start

    struct Rig {
        let rig: GatewayRig
        let credentials: CredentialStore
        let gateways: LiveRunGateways
        let home: RunHostFileTests.Home

        init(file: String = RunHostFileTests.file()) async throws {
            rig = try await GatewayRig(storeSecret: false)
            credentials = CredentialStore(database: rig.database, secrets: CountingSecretStore())
            home = try RunHostFileTests.Home(file)
            gateways = LiveRunGateways(
                plans: rig.plans, access: rig.fake.access, credentials: credentials,
                minter: rig.minter, records: rig.binding, hostFiles: home.reader())
        }

        func linkChatGPT() async throws {
            try await credentials.set(
                slot: SlotName("openai-chatgpt-chatgpt-mac"), label: "ChatGPT",
                kind: .header(name: "Authorization", format: "Bearer {secret}"),
                hosts: ["chatgpt.com"], secret: HostKeychainLink.marker())
        }

        func storeKey() async throws {
            try await credentials.set(
                slot: SlotName("openai-api-key"), label: "OpenAI",
                kind: .header(name: "Authorization", format: "Bearer {secret}"),
                hosts: ["api.openai.com"],
                secret: Secret(text: AgentRulesCodexTests.openAISecret))
        }

        func prepare(signIn: String? = nil) async throws(AviaryError) -> (
            run: RunID, environment: [String: String]
        ) {
            let codex = try? AgentRulesCodexTests.codex()
            let run = RunID(generator: ULIDGenerator())
            let plan = try RunNetworkPlan.make(
                ConfigRun.Network(mode: .allowlist),
                agentRules: AgentRules.builtIn(codex?.rules ?? [], from: BuiltInRulesTests.shipped),
                agentCredentials: [])
            let environment = try await gateways.prepare(
                plan, run: run, agentCredentials: codex.map(RunAgentCredential.from) ?? [],
                signIn: signIn, handlers: RunCodexChatGPTTests.handlers)
            return (run, environment)
        }

        func entry(_ run: RunID) -> GatewayPlanEntry? {
            rig.plans.claim(.run(run), vm: VMID(rawValue: "vm-\(run.rawValue)"))
        }
    }

    /// Security: with the ChatGPT way the token is only in the gateway's plan, for the ChatGPT
    /// rule only; the VM gets a file whose access token is the placeholder the gateway swaps;
    /// the API-key rule and its provider arguments are gone.
    @Test func theChatGPTWayGivesTheVMAPlaceholderFileOnly() async throws {
        let r = try await Rig()
        let gatewayRig = r.rig
        defer { Task { await gatewayRig.remove() } }
        try await r.linkChatGPT()
        let run = try await r.prepare()
        #expect(run.environment.isEmpty)
        let start = r.gateways.signInStart(run: run.run)
        #expect(start.launchArgs == ["-c", "features.enable_request_compression=false"])
        let file = try #require(start.homeFiles.first)
        #expect(start.homeFiles.count == 1)
        let text = String(decoding: file.data, as: UTF8.self)
        // No byte of the Mac's token, its refresh token or its signature reaches the VM.
        let token = RunHostFileTests.jwt()
        #expect(!text.contains(token))
        #expect(!text.contains(String(token.prefix(40))))
        #expect(!text.contains(RunHostFileTests.refresh))
        #expect(!text.contains("SIGNATURE-PART"))

        let entry = try #require(r.entry(run.run))
        #expect(entry.rules.map(\.id) == Self.ids)
        #expect(entry.modeRules.allowlist.map(\.id) == Self.ids)
        #expect(entry.modeRules.open.map(\.id) == Self.ids)
        let credential = try #require(entry.credentials.first)
        #expect(entry.credentials.count == 1)
        #expect(credential.slot == "openai-chatgpt")
        #expect(credential.prefix == "Bearer ")
        #expect(credential.placeholder.hasPrefix("avx_ph_openai-chatgpt-chatgpt-mac_"))
        #expect(try credential.secret.constantTimeEquals(Secret(text: token)))
        let root = try #require(
            try JSONSerialization.jsonObject(with: Data(file.data)) as? [String: Any])
        let tokens = try #require(root["tokens"] as? [String: Any])
        // The gateway replaces exactly the text Codex sends.
        #expect(tokens["access_token"] as? String == credential.placeholder)
        #expect(tokens["account_id"] as? String == RunHostFileTests.account)
        await r.gateways.release(run: run.run)
        #expect(r.gateways.signInStart(run: run.run) == .none)
    }

    /// The API-key way keeps its provider arguments, gets no sign-in file, and the ChatGPT
    /// rule leaves the plan, so chatgpt.com gets no credential.
    @Test func theAPIKeyWayKeepsItsArgumentsAndDropsTheChatGPTRule() async throws {
        let r = try await Rig()
        let gatewayRig = r.rig
        defer { Task { await gatewayRig.remove() } }
        try await r.storeKey()
        let run = try await r.prepare()
        #expect(Set(run.environment.keys) == ["OPENAI_API_KEY"])
        let start = r.gateways.signInStart(run: run.run)
        #expect(start.homeFiles.isEmpty)
        #expect(start.launchArgs.contains("model_provider=\"aviary\""))
        let entry = try #require(r.entry(run.run))
        #expect(entry.rules.map(\.id) == ["openai-responses"])
        #expect(entry.credentials.map(\.slot) == ["openai"])
    }

    /// Both stored: the run's way decides; with none named the first credential is used.
    @Test func theNamedWayDecidesWhenBothAreStored() async throws {
        let r = try await Rig()
        let gatewayRig = r.rig
        defer { Task { await gatewayRig.remove() } }
        try await r.storeKey()
        try await r.linkChatGPT()
        let chatgpt = try await r.prepare(signIn: "chatgpt-mac")
        #expect(r.entry(chatgpt.run)?.rules.map(\.id) == Self.ids)
        let key = try await r.prepare(signIn: "api-key")
        #expect(r.entry(key.run)?.rules.map(\.id) == ["openai-responses"])
        let first = try await r.prepare()
        #expect(r.entry(first.run)?.rules.map(\.id) == ["openai-responses"])
    }

    /// No way stored: the start is refused as before, with no plan left behind.
    @Test func noWayStoredIsRefused() async throws {
        let r = try await Rig()
        let gatewayRig = r.rig
        defer { Task { await gatewayRig.remove() } }
        await #expect(throws: AviaryError.self) { _ = try await r.prepare() }
    }

    /// Security: an expired Mac sign-in fails the start, and its message holds no value.
    @Test func anExpiredSignInFailsTheStart() async throws {
        let r = try await Rig(file: RunHostFileTests.file(token: RunHostFileTests.jwt(exp: 1)))
        let gatewayRig = r.rig
        defer { Task { await gatewayRig.remove() } }
        try await r.linkChatGPT()
        do {
            _ = try await r.prepare()
            Issue.record("the start should be refused")
        } catch {
            #expect(error.message.contains("codex login"))
            #expect(!error.message.contains(RunHostFileTests.account))
        }
    }
}
