import AviaryConfig
import AviaryCredentials
import AviaryImages
import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

// The forced agent keys reach the place a run uses them, the sign-in
// ways are narrowed by `allow`, and a disabled agent is refused.

@Suite struct PolicyAgentKeysTests {
    private static func resolved(policy: String) throws -> RunConfigResolver.Resolved {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-pr26-\(UUID().uuidString)", isDirectory: true)
        let root = home.appendingPathComponent(".aviary", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        let file = root.appendingPathComponent(ConfigRoot.policyFileName)
        try Data(policy.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let loader = ConfigLoader(
            homeDirectory: home.path, fileSystem: LocalConfigFileSystem(),
            physicalMemory: 16 << 30, clock: { Date(timeIntervalSince1970: 0) })
        let snapshot = loader.load()
        #expect(snapshot.policyInForce?.id == "acme")
        return try RunConfigResolver(physicalMemory: 16 << 30)
            .resolve(snapshot, projectFolder: nil)
    }

    /// The forced keys are in the folded configuration the run reads, whatever the person's
    /// files say, and `agents.<id>.enabled: false` stops the run.
    @Test func forcedKeysReachTheRunsConfiguration() throws {
        let text = """
            schema: 1
            kind: Policy
            id: acme
            version: 7
            force:
              agents:
                droid:
                  enabled: false
              run:
                agent:
                  skipPermissions: false
                  hookSet: none
                  importSettings: false
            """
        let resolved = try Self.resolved(policy: text)
        let agent = resolved.config.run.agent
        #expect(agent?.skipPermissions == false)
        #expect(agent?.hookSet == "none")
        #expect(resolved.config.tree["run"]?["agent"]?["importSettings"]?.bool == false)
        #expect(!LiveRunConfigResolver.agentEnabled(resolved.config.tree, agentId: "droid"))
        #expect(LiveRunConfigResolver.agentEnabled(resolved.config.tree, agentId: "codex"))
    }

    private static let credentials: [RunAgentCredential] = [
        RunAgentCredential(
            slot: "anthropic", hosts: ["api.anthropic.com"],
            choices: [
                .init(
                    id: "subscription", title: "Subscription", environment: "A",
                    header: "authorization",
                    format: "Bearer {secret}"),
                .init(
                    id: "api-key", title: "API key", environment: "B", header: "x-api-key",
                    format: "{secret}"),
            ])
    ]

    private static func policy(_ allow: String) throws -> ActivePolicy {
        let text = """
            {"schema": 1, "kind": "Policy", "id": "acme", "version": 7, "allow": \(allow)}
            """
        guard
            case .document(let document) = YAMLPass.run(
                Data(text.utf8), fileURL: URL(fileURLWithPath: "/test/policy.yaml"))
        else { throw CancellationError() }
        let parsed = PolicyDocument.parse(document)
        return ActivePolicy(
            document: try #require(parsed.document), source: .person, path: "/test/policy.yaml",
            sha384: "x", notices: [])
    }

    /// Security negative test: a way outside `allow` is refused naming the policy; one inside,
    /// and any way with no policy, passes.
    @Test func aWayOutsideTheAllowedSetIsRefused() throws {
        let policy = try Self.policy(#"{"run.agent.signIn": ["api-key"]}"#)
        do {
            try RunSignIn.check("subscription", credentials: Self.credentials, policy: policy)
            Issue.record("the way was not refused")
        } catch {
            #expect(error.code == .configInvalid)
            #expect(error.message.contains("acme") && error.message.contains("api-key"))
        }
        try RunSignIn.check("api-key", credentials: Self.credentials, policy: policy)
        try RunSignIn.check("subscription", credentials: Self.credentials, policy: nil)
        // A nil value is not refused here; the start fills it (`applyPolicyFills`, below).
        try RunSignIn.check(nil, credentials: Self.credentials, policy: policy)
    }

    private static func launch(
        skipArgs: [String] = ["--dangerously-skip-permissions"],
        options: AgentModelOptions = AgentModelOptions(
            modelArgs: ["--model", "{model}"], models: ["opus", "sonnet", "haiku"],
            effortArgs: ["--effort", "{effort}"], effortLevels: ["low", "high"])
    ) -> RunAgentLaunch {
        RunAgentLaunch(
            displayName: "Agent", argv: ["agent"], credentials: credentials,
            skipPermissionsArgs: skipArgs, modelOptions: options)
    }

    /// A model or effort under `allow` that no level set gets an
    /// allowed value, never the agent's own default. Each fill is recorded.
    @Test func anAbsentKeyUnderAllowGetsTheFirstAllowedValue() throws {
        let policy = try Self.policy(
            #"{"run.agent.signIn": ["api-key"], "run.agent.model": ["sonnet", "haiku"],"#
                + #" "run.agent.effort": ["high"]}"#)
        var config = FrozenRunConfig(configHash: "h")
        config.policy = policy
        var launch = Self.launch()
        try launch.applyPolicyFills(to: &config)
        #expect(config.agentModel == "sonnet")
        #expect(config.agentEffort == "high")
        // The way is not filled; the agent's ways narrow to the allowed ones.
        #expect(config.agentSignIn == nil)
        #expect(launch.credentials.flatMap(\.choices).map(\.id) == ["api-key"])
        // The filled values are in the recorded configuration, the policy their
        // origin.
        guard case .object(let tree) = config.effectiveConfig,
            case .object(let run)? = tree["run"], case .object(let agent)? = run["agent"],
            case .object(let origins) = config.configOrigins,
            case .object(let origin)? = origins["run.agent.model"]
        else {
            Issue.record("the fill is not recorded")
            return
        }
        #expect(agent["model"] == .string("sonnet") && agent["effort"] == .string("high"))
        #expect(origin["level"] == .string("policy"))
        #expect(origin["file"] == .string("/test/policy.yaml"))
        // A value a level set is kept; no policy changes nothing.
        var set = FrozenRunConfig(configHash: "h")
        set.policy = policy
        set.agentModel = "haiku"
        var other = Self.launch()
        try other.applyPolicyFills(to: &set)
        #expect(set.agentModel == "haiku")
        var none = FrozenRunConfig(configHash: "h")
        var plain = Self.launch()
        try plain.applyPolicyFills(to: &none)
        #expect(none.agentSignIn == nil && none.agentModel == nil && none.agentEffort == nil)
        #expect(plain.credentials == Self.credentials)
        #expect(none.effectiveConfig == .object([:]))
    }

    @Test func noAllowedWayRefusesTheStart() throws {
        let policy = try Self.policy(#"{"run.agent.signIn": ["no-such-way"]}"#)
        var config = FrozenRunConfig(configHash: "h")
        config.policy = policy
        var launch = Self.launch()
        #expect(throws: AviaryError.self) { try launch.applyPolicyFills(to: &config) }
    }

    /// With allow [subscription, api-key] and only an api-key
    /// credential stored, the run takes api-key, the first allowed way with a credential.
    @Test func theAutomaticWayIsTheFirstAllowedWayWithACredential() throws {
        let policy = try Self.policy(#"{"run.agent.signIn": ["subscription", "api-key"]}"#)
        var config = FrozenRunConfig(configHash: "h")
        config.policy = policy
        var launch = Self.launch()
        try launch.applyPolicyFills(to: &config)
        #expect(config.agentSignIn == nil)
        let held: [String: RunSignIn.Stored] = [
            RunSignIn.slot(of: Self.credentials[0], way: "api-key"): RunSignIn.Stored(
                header: "x-api-key", format: "{secret}", hosts: ["api.anthropic.com"])
        ]
        let pick = try RunSignIn.pick(
            launch.credentials[0], wanted: config.agentSignIn, stored: { held[$0] })
        #expect(pick.choice.id == "api-key")
        // With only api-key allowed and only a subscription stored, nothing outside is used.
        let narrow = try Self.policy(#"{"run.agent.signIn": ["api-key"]}"#)
        var only = FrozenRunConfig(configHash: "h")
        only.policy = narrow
        var narrowed = Self.launch()
        try narrowed.applyPolicyFills(to: &only)
        let subscription: [String: RunSignIn.Stored] = [
            RunSignIn.slot(of: Self.credentials[0], way: "subscription"): RunSignIn.Stored(
                header: "authorization", format: "Bearer {secret}",
                hosts: ["api.anthropic.com"])
        ]
        #expect(throws: AviaryError.self) {
            try RunSignIn.pick(narrowed.credentials[0], wanted: nil, stored: { subscription[$0] })
        }
    }

    /// An allowed model list that shares nothing with the agent's models refuses
    /// the start, naming the policy, rather than using the agent's own default.
    @Test func noOfferedModelUnderAllowRefusesTheStart() throws {
        var config = FrozenRunConfig(configHash: "h")
        config.policy = try Self.policy(#"{"run.agent.model": ["gpt-5"]}"#)
        var launch = Self.launch()
        do {
            try launch.applyPolicyFills(to: &config)
            Issue.record("the start was not refused")
        } catch {
            #expect(error.code == .configInvalid)
            #expect(error.message.contains("acme") && error.message.contains("gpt-5"))
        }
        #expect(config.agentModel == nil)
    }

    /// Security negative test: the run flag arguments, which are no
    /// configuration level, are refused while the policy governs the agent, unless listed.
    @Test func runArgumentsAreRefusedUnderAGoverningPolicy() throws {
        let skip = try Self.document(
            #"{"force": {"run": {"agent": {"skipPermissions": false}}}}"#)
        let model = try Self.document(#"{"allow": {"run.agent.model": ["sonnet"]}}"#)
        let listed = try Self.document(
            #"{"allow": {"run.agent.model": ["sonnet"], "run.agent.args": ["--verbose"]}}"#)
        let launch = Self.launch()
        for (document, arguments) in [
            (skip, ["--dangerously-skip-permissions"]), (skip, ["--permission-mode", "x"]),
            (model, ["--settings", "x"]), (model, ["-a", "never"]), (model, ["--full-auto"]),
            (model, ["-c", "approval_policy=never"]), (model, ["-m", "x"]),
            (listed, ["--verbose", "--model=opus"]),
        ] {
            let refusal = launch.policyRunArgumentRefusal(
                runArguments: arguments, policy: document)
            #expect(refusal?.code == .invalidState, "\(arguments)")
            #expect(refusal?.message.contains("acme") == true)
        }
        // A value after a switch is never quoted.
        let quoted = launch.policyRunArgumentRefusal(
            runArguments: ["--api-key", "secret-value"], policy: model)
        #expect(quoted?.message.contains("secret-value") == false)
        // Listed arguments, no policy, and a policy that governs nothing of the agent pass.
        #expect(launch.policyRunArgumentRefusal(runArguments: ["--verbose"], policy: listed) == nil)
        #expect(launch.policyRunArgumentRefusal(runArguments: ["--full-auto"], policy: nil) == nil)
        let profile = try Self.document(#"{"allow": {"run.profile": ["strict"]}}"#)
        #expect(
            launch.policyRunArgumentRefusal(runArguments: ["--full-auto"], policy: profile) == nil)
    }

    private static func document(_ sections: String) throws -> PolicyDocument {
        let body = sections.dropFirst().dropLast()
        let text = #"{"schema": 1, "kind": "Policy", "id": "acme", "version": 7, "# + body + "}"
        guard
            case .document(let parsed) = YAMLPass.run(
                Data(text.utf8), fileURL: URL(fileURLWithPath: "/test/policy.yaml"))
        else { throw CancellationError() }
        return try #require(PolicyDocument.parse(parsed).document)
    }

    /// Through the real resolver, the frozen configuration a run starts
    /// with holds the forced values, whatever the Global file says.
    @Test func theFrozenConfigurationHoldsTheForcedKeys() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-pr26f-\(UUID().uuidString)", isDirectory: true)
        let root = home.appendingPathComponent(ConfigRoot.folderName, isDirectory: true)
        let project = root.appendingPathComponent("projects/work-a1b2c3", isDirectory: true)
        try FileManager.default.createDirectory(
            at: project, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        defer { try? FileManager.default.removeItem(at: home) }
        let work = home.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let folder = work.resolvingSymlinksInPath().path
        try "schema: 1\nkind: Global\nrun:\n  agent:\n    hookSet: standard\n"
            .write(
                to: root.appendingPathComponent(ConfigRoot.fileName), atomically: true,
                encoding: .utf8)
        try
            "schema: 1\nkind: Project\nproject:\n  id: work-a1b2c3\n  name: work\n  path: \(folder)\n"
            .write(
                to: project.appendingPathComponent(ConfigRoot.fileName), atomically: true,
                encoding: .utf8)
        let policyFile = root.appendingPathComponent(ConfigRoot.policyFileName)
        try """
        schema: 1
        kind: Policy
        id: acme
        version: 7
        force:
          run:
            agent:
              skipPermissions: true
              hookSet: none
        """.write(to: policyFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: policyFile.path)
        let loader = ConfigLoader(
            homeDirectory: home.path, fileSystem: LocalConfigFileSystem(),
            physicalMemory: 16 << 30, clock: { Date(timeIntervalSince1970: 0) })
        try #require(loader.load().policyInForce?.id == "acme")
        let resolver = LiveRunConfigResolver(
            snapshot: { loader.load() }, resolver: RunConfigResolver(physicalMemory: 16 << 30),
            memoryLimit: 16 << 30)
        let request = StartRunRequest(
            agentId: "claude-code", projectRoot: folder, workingFolder: folder,
            environment: [:], arguments: [])
        let frozen = try await resolver.resolve(request, projectFolder: folder)
        #expect(frozen.skipPermissions == true)
        #expect(frozen.agentHookSet == nil)
        #expect(frozen.policy?.document.id == "acme")
    }

    /// The start applies the fill and the argument check, through
    /// the coordinator.
    @Test func theStartFillsTheModelUnderAllow() async throws {
        let w = World(modelOptions: RunAgentModelTests.options)
        var config = FrozenRunConfig(configHash: "h")
        // The world's run flag `--version` passes only because the policy lists it.
        config.policy = try Self.policy(
            #"{"run.agent.model": ["sonnet"], "run.agent.args": ["--version"]}"#)
        w.config.set(config)
        _ = try await w.startRunning()
        #expect(try RunAgentModelTests.argv(w) == ["claude", "--model", "sonnet", "--version"])
        w.agentExits()
    }

    @Test func theStartRefusesAGovernedSwitchInTheArguments() async throws {
        let w = World(modelOptions: RunAgentModelTests.options)
        var config = FrozenRunConfig(configHash: "h", agentModel: "sonnet")
        config.policy = try Self.policy(#"{"run.agent.model": ["sonnet"]}"#)
        w.config.set(config)
        do {
            _ = try await w.coordinator.start(w.request(arguments: ["-m", "opus"])) { _ in }
            Issue.record("the run started")
            w.agentExits()
        } catch let error as AviaryError {
            #expect(error.code == .invalidState && error.message.contains("acme"))
        }
        #expect(w.records.runs.isEmpty)
    }
}
