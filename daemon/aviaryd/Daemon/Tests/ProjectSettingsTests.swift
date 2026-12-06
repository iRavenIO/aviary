import AviaryConfig
import AviaryGateway
import AviaryImages
import AviaryKit
import AviaryStorage
import AviaryTestSupport
import Foundation
import Testing

@testable import AviaryRuns
@testable import aviaryd

// `runSettings` and `setProjectSetting` (rulings L1, L2, amendment C37), the run-level fields of
// `StartRunRequest` (L3, L5) and `autoRebuild` in the image list (L8), through the daemon API.
// Every file lives in a temporary sandbox; nothing reads or writes the real `~/.aviary`.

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

/// A gateway that is never used by these calls.
private final class NoGateway: RunGatewayPushing {
    func push(allowRule: GatewayRule, run: RunID) async throws(AviaryError) {}
    func push(removeRule id: String, run: RunID) async throws(AviaryError) {}
    func push(setMode: GatewayMode, run: RunID) async throws(AviaryError) -> GatewayMode {
        .allowlist
    }
    func livePolicy(run: RunID) -> RunGateway.LivePolicy? { nil }
}

@Suite struct ProjectSettingsTests {
    private struct Setup {
        let fixture: ServeFixture
        let api: DaemonAPI
        let id: RunID
        let home: URL
        let database: AviaryDatabase
        var sandbox: ConfigSandbox { fixture.box.sandbox }
        var path: String { sandbox.webAppPath }
        func text() throws -> String { try String(contentsOfFile: path, encoding: .utf8) }

        func close() async {
            fixture.remove()
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }

        /// The project's run configuration as the real loader and resolver see the files now.
        func resolved(_ request: StartRunRequest? = nil) throws -> RunConfigResolver.Resolved {
            let loader = ConfigLoader(
                homeDirectory: sandbox.home, fileSystem: LocalConfigFileSystem(),
                physicalMemory: 16 << 30, clock: { Date(timeIntervalSince1970: 0) })
            return try RunConfigResolver(physicalMemory: 16 << 30).resolve(
                loader.load(), projectFolder: sandbox.webAppFolder,
                runOverrides: request.flatMap(LiveRunConfigResolver.overrides))
        }
    }

    private static let modelOptions = AgentModelOptions(
        modelArgs: ["--model", "{model}"], models: ["opus", "sonnet"],
        effortArgs: ["--effort", "{effort}"], effortLevels: ["low", "medium", "high"])

    private func setup(
        effectiveConfig: RecordJSON? = nil, configOrigins: RecordJSON? = nil,
        imageId: AnyImageID? = nil, agentOptions: AgentModelOptions = Self.modelOptions,
        autoRebuild: Bool = true, signInWays: [String] = ["api-key", "subscription"],
        hookSets: [String] = ["aviary-context"]
    ) throws -> Setup {
        // Every test that sets the table sets the same file, so tests running at once agree.
        ProjectSettingInput.countryTable.withLock { $0 = Self.repositoryCountryTable }
        let runs = FakeRuns(order: Shared([]))
        let id = FakeRuns.newID()
        var run = FakeReader.run(id, state: .running, effectiveConfig: effectiveConfig)
        run.configOrigins = configOrigins
        run.imageId = imageId
        let fixture = try ServeFixture(runs: runs, stored: [run])
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let database = try AviaryDatabase(folder: DataFolder.open(home: home))
        var services = fixture.services
        services.allow = LiveAllowRules(
            store: services.config, root: ConfigRoot(path: fixture.box.sandbox.root),
            gateways: NoGateway(), database: database, agentOptions: { _ in agentOptions },
            agentSignInWays: { _ in signInWays }, agentHookSets: { _ in hookSets })
        services.globalImageSettings = { ImageSettings(autoRebuild: autoRebuild) }
        return Setup(
            fixture: fixture, api: DaemonAPI(services: services, state: ServeState()), id: id,
            home: home, database: database)
    }

    private func settings(_ s: Setup, run: String? = nil) async
        -> Result<RunSettingsReply, AviaryError>
    {
        let body = try! XPCEnvelope.encode(RunSettingsRequest(runId: run ?? s.id.rawValue))
        return decode(
            RunSettingsReply.self, await raw { s.api.runSettings(request: body, reply: $0) })
    }

    private func save(
        _ s: Setup, _ key: String, _ value: String? = nil, values: [String]? = nil,
        run: String? = nil
    ) async -> Result<SetProjectSettingReply, AviaryError> {
        let body = try! XPCEnvelope.encode(
            SetProjectSettingRequest(
                runId: run ?? s.id.rawValue, key: key, value: value, values: values))
        return decode(
            SetProjectSettingReply.self,
            await raw { s.api.setProjectSetting(request: body, reply: $0) })
    }

    private func origin(_ level: String) -> RecordJSON {
        .object(["level": .string(level), "file": .string("f"), "line": .int(1)])
    }

    // MARK: runSettings

    @Test func theRowsComeInOrderWithTheirValueAndLevel() async throws {
        let config: RecordJSON = .object([
            "run": .object([
                "agent": .object(["model": .string("opus"), "skipPermissions": .bool(false)]),
                "vm": .object(["profile": .string("standard"), "memory": .string("8GB")]),
                "network": .object([
                    "mode": .string("allowlist"),
                    "allow": .array([.string("registry.npmjs.org")]),
                ]),
                "filesystem": .object([
                    "mode": .string("isolated"), "volumes": .array([.string("/Users/a/lib")]),
                ]),
                "image": .object(["version": .int(3)]),
            ]),
            "vm": .object([
                "profiles": .object(["standard": .object(["cpus": .int(4)])])
            ]),
        ])
        let origins: RecordJSON = .object([
            "run.agent.model": origin("run"),
            "run.vm.memory": origin("global"),
            "run.network.mode": origin("projectAgent"),
            "run.network.allow": origin("project"),
            "run.filesystem.volumes": origin("run"),
            "vm.profiles.standard.cpus": origin("agent"),
            "run.image.version": origin("run"),
        ])
        let s = try setup(effectiveConfig: config, configOrigins: origins)
        defer { Task { await s.close() } }
        let reply = try await settings(s).get()
        #expect(reply.runId == s.id.rawValue)
        #expect(reply.rows.map(\.key) == RunSettingKey.allCases.map(\.rawValue))
        let rows = Dictionary(uniqueKeysWithValues: reply.rows.map { ($0.key, $0) })
        #expect(rows["run.agent.model"]?.value == "opus")
        #expect(rows["run.agent.model"]?.level == .run)
        #expect(rows["run.agent.effort"]?.value == nil)
        #expect(rows["run.agent.effort"]?.level == .default)
        #expect(rows["run.agent.skipPermissions"]?.value == "false")
        #expect(rows["run.agent.skipPermissions"]?.savable == false)
        #expect(rows["run.vm.profile"]?.level == .default)
        // The profile's CPUs, with the level of the profile's own record.
        #expect(rows["run.vm.cpus"]?.value == "4")
        #expect(rows["run.vm.cpus"]?.level == .agent)
        #expect(rows["run.vm.memory"]?.value == "8GB")
        #expect(rows["run.vm.memory"]?.level == .global)
        #expect(rows["run.network.mode"]?.level == .project)
        #expect(rows["run.network.allow"]?.values == ["registry.npmjs.org"])
        #expect(rows["run.network.allow"]?.savable == false)
        #expect(rows["run.filesystem.volumes"]?.values == ["/Users/a/lib"])
        #expect(rows["run.filesystem.volumes"]?.level == .run)
        #expect(rows["run.image.version"]?.value == "3")
        #expect(rows["run.image.version"]?.level == .run)
        #expect(rows["run.image.version"]?.savable == false)
        #expect(
            reply.rows.filter(\.savable).map(\.key) == RunSettingKey.savable.map(\.rawValue))
        // The fixture's project file sets none of the savable keys yet.
        #expect(reply.rows.allSatisfy { $0.projectValue == nil && $0.projectValues == nil })

        _ = try await save(s, "run.vm.cpus", "6").get()
        let after = try await settings(s).get()
        let cpus = after.rows.first { $0.key == "run.vm.cpus" }
        #expect(cpus?.value == "4" && cpus?.projectValue == "6")
    }

    @Test func anUnknownRunIsRefused() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        let missing = "run_01JD0000000000000000000099"
        await #expect(throws: AviaryError.self) { try await settings(s, run: missing).get() }
        let saved = await save(s, "run.vm.cpus", "6", run: missing)
        guard case .failure(let error) = saved else {
            Issue.record("a setting was saved for an unknown run")
            return
        }
        #expect(error.code == .notFound)
        #expect(!(try s.text().contains("cpus")))
    }

    // MARK: setProjectSetting: each key written and read back by the real loader

    @Test func eachSavableKeyIsWrittenAndReadBackByTheLoader() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        let before = try s.text()
        _ = try await save(s, "run.agent.model", "opus").get()
        _ = try await save(s, "run.agent.effort", "high").get()
        _ = try await save(s, "run.vm.profile", "large").get()
        _ = try await save(s, "run.vm.cpus", "6").get()
        _ = try await save(s, "run.vm.memory", "4GB").get()
        _ = try await save(s, "run.network.mode", "open").get()
        let volumes = try await save(
            s, "run.filesystem.volumes", values: ["/Users/test/lib", "/Users/test/docs"]
        ).get()
        #expect(volumes.values == ["/Users/test/lib", "/Users/test/docs"])

        let text = try s.text()
        // Comments and the other keys stay.
        #expect(text.hasPrefix("# The Project file of the end-to-end loader test"))
        #expect(text.contains("host: registry.npmjs.org"))
        #expect(text.contains("- .env"))
        #expect(text.count > before.count)

        let resolved = try s.resolved()
        let tree = resolved.config.tree
        #expect(tree["run"]?["agent"]?["model"]?.string == "opus")
        #expect(tree["run"]?["agent"]?["effort"]?.string == "high")
        #expect(tree["run"]?["vm"]?["profile"]?.string == "large")
        #expect(tree["run"]?["vm"]?["cpus"]?.int == 6)
        #expect(tree["run"]?["vm"]?["memory"]?.string == "4GB")
        #expect(tree["run"]?["network"]?["mode"]?.string == "open")
        #expect(
            tree["run"]?["filesystem"]?["volumes"]?.sequence?.map(\.string)
                == ["/Users/test/lib", "/Users/test/docs"])
        // Wave 14: `run.agent.signIn` has its own test below.
        let wave13: [RunSettingKey] = [
            .ports, .networkDeny, .networkBlockAddresses, .networkBlockCountries,
            .networkTLSPassthrough, .agentMcpAllow, .agentSignIn, .agentHookSet,
        ]
        // Amendment C45: the context and advice keys have their own tests below.
        let context: [RunSettingKey] = [
            .contextSize, .contextWarnAt, .contextActAt, .contextAtAct, .autoContext,
            .autoMemory, .autoModel, .autoProvider,
        ]
        for key in RunSettingKey.savable where !wave13.contains(key) && !context.contains(key) {
            #expect(resolved.config.origins[key.rawValue]?.origin.level == .project, "\(key)")
        }

        // The same value again writes nothing; an empty value or list removes the key.
        let same = try s.text()
        _ = try await save(s, "run.vm.cpus", "6").get()
        #expect(try s.text() == same)
        let removed = try await save(s, "run.vm.cpus", "").get()
        #expect(removed.value == nil && removed.values == nil)
        _ = try await save(s, "run.filesystem.volumes", values: []).get()
        _ = try await save(s, "run.agent.model").get()
        let tree2 = try s.resolved().config.tree
        #expect(tree2["run"]?["vm"]?["cpus"]?.int == 4)  // the Global file's value again
        #expect(tree2["run"]?["filesystem"]?["volumes"]?.sequence?.isEmpty == true)
        #expect(tree2["run"]?["agent"]?["model"] == nil)
    }

    @Test func aBlockListIsReplacedAndItsCommentKept() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        let start = try s.text()
        try (start + "  filesystem:\n    volumes: # mine\n      - /Users/test/old\n")
            .write(toFile: s.path, atomically: true, encoding: .utf8)
        _ = try await save(s, "run.filesystem.volumes", values: ["/Users/test/new"]).get()
        let text = try s.text()
        #expect(text.contains("volumes: [\"/Users/test/new\"] # mine"))
        #expect(!text.contains("/Users/test/old"))
        #expect(
            try s.resolved().config.tree["run"]?["filesystem"]?["volumes"]?.sequence?.map(\.string)
                == ["/Users/test/new"])
    }

    // MARK: run.agent.signIn (wave 14, ruling N6)

    @Test func aSignInWayOfTheAgentIsSavedAndItsRowListsTheWays() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        let reply = try await save(s, "run.agent.signIn", "subscription").get()
        #expect(reply.value == "subscription")
        let tree = try s.resolved().config.tree
        #expect(tree["run"]?["agent"]?["signIn"]?.string == "subscription")
        #expect(
            try s.resolved().config.origins["run.agent.signIn"]?.origin.level == .project)
        let rows = try await settings(s).get().rows
        let row = try #require(rows.first { $0.key == "run.agent.signIn" })
        #expect(row.savable)
        #expect(row.limits?.choices == ["api-key", "subscription"])
        #expect(row.projectValue == "subscription")
        _ = try await save(s, "run.agent.signIn").get()
        #expect(try s.resolved().config.tree["run"]?["agent"]?["signIn"] == nil)
    }

    /// Security: a way the agent does not have is never written, and the message lists the
    /// agent's ways without quoting the value.
    @Test func aSignInWayTheAgentDoesNotHaveIsRefused() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        let before = try s.text()
        for value in ["bedrock", "API-KEY", "api-key ", "api_key", "x\nrun.vm.cpus: 9"] {
            let result = await save(s, "run.agent.signIn", value)
            guard case .failure(let error) = result else {
                Issue.record("the way \(value.debugDescription) was saved")
                continue
            }
            #expect(error.code == .invalidState)
            #expect(!error.message.contains(value))
        }
        guard case .failure(let error) = await save(s, "run.agent.signIn", "bedrock") else {
            Issue.record("an unknown way was saved")
            return
        }
        #expect(error.message.contains("api-key, subscription"))
        #expect(try s.text() == before)
    }

    @Test func anAgentWithoutSignInWaysRefusesTheKey() async throws {
        let s = try setup(signInWays: [])
        defer { Task { await s.close() } }
        let before = try s.text()
        guard case .failure(let error) = await save(s, "run.agent.signIn", "api-key") else {
            Issue.record("the key was saved for an agent without sign-in ways")
            return
        }
        #expect(error.message.contains("no sign-in ways"))
        #expect(try s.text() == before)
        let rows = try await settings(s).get().rows
        #expect(rows.first { $0.key == "run.agent.signIn" }?.limits?.choices == [])
    }

    // MARK: run.agent.hookSet (stage 3, ruling S4)

    @Test func aHookSetOfTheAgentAndNoneAreSaved() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        _ = try await save(s, "run.agent.hookSet", "aviary-context").get()
        #expect(
            try s.resolved().config.tree["run"]?["agent"]?["hookSet"]?.string == "aviary-context")
        #expect(
            try s.resolved().config.origins["run.agent.hookSet"]?.origin.level == .project)
        _ = try await save(s, "run.agent.hookSet", "none").get()
        #expect(try s.resolved().config.tree["run"]?["agent"]?["hookSet"]?.string == "none")
        _ = try await save(s, "run.agent.hookSet").get()
        #expect(try s.resolved().config.tree["run"]?["agent"]?["hookSet"] == nil)
    }

    @Test func aHookSetTheAgentDoesNotHaveIsRefusedWithTheList() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        let before = try s.text()
        for value in ["other", "None", "x\nrun.vm.cpus: 9", "-x", "a b"] {
            guard case .failure(let error) = await save(s, "run.agent.hookSet", value) else {
                Issue.record("the hook set \(value.debugDescription) was saved")
                continue
            }
            #expect(error.code == .invalidState)
            #expect(!error.message.contains(value))
        }
        guard case .failure(let error) = await save(s, "run.agent.hookSet", "other") else {
            Issue.record("an unknown hook set was saved")
            return
        }
        #expect(error.message.contains("none, aviary-context"))
        #expect(try s.text() == before)
    }

    @Test func anAgentWithoutHookSetsTakesOnlyNone() async throws {
        let s = try setup(hookSets: [])
        defer { Task { await s.close() } }
        guard case .failure(let error) = await save(s, "run.agent.hookSet", "aviary-context") else {
            Issue.record("a hook set was saved for an agent without any")
            return
        }
        #expect(error.message.contains("none."))
        _ = try await save(s, "run.agent.hookSet", "none").get()
    }

    @Test func theHookSetKeyHasLevelsGAndPOnly() throws {
        let info = try #require(
            ConfigKeyTable.keys(for: .project).first { $0.path == "run.agent.hookSet" })
        #expect(info.levels.contains(.project))
        #expect(!info.levels.contains(.agent))
        #expect(!info.levels.contains(.run))
        let global = try #require(
            ConfigKeyTable.keys(for: .global).first { $0.path == "run.agent.hookSet" })
        #expect(global.levels.contains(.global))
    }

    @Test func aStartRequestSignInReachesTheRunLevel() throws {
        let s = try setup()
        defer { Task { await s.close() } }
        let request = StartRunRequest(
            agentId: "claude-code", projectRoot: "/Users/test/Projects/web-app",
            workingFolder: "/Users/test/Projects/web-app", signIn: "subscription")
        let resolved = try s.resolved(request)
        #expect(resolved.config.tree["run"]?["agent"]?["signIn"]?.string == "subscription")
        #expect(resolved.config.origins["run.agent.signIn"]?.origin.level == .run)
    }

    // MARK: Refusals

    @Test func otherKeysAreRefusedWithoutQuotingAnything() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        let before = try s.text()
        let keys = [
            "run.network.allow", "run.image.version", "run.agent.skipPermissions",
            "run.filesystem.mode", "image.packages", "run.vm", "run.agent.model\n",
            "run.agent.model ", "RUN.AGENT.MODEL", "", String(repeating: "k", count: 100),
            "run.agent.model: x\nrun.vm.cpus",
        ]
        for key in keys {
            let result = await save(s, key, "x")
            guard case .failure(let error) = result else {
                Issue.record("the key \(key.debugDescription) was saved")
                continue
            }
            #expect(error.message == "This setting cannot be saved for the project.")
        }
        #expect(try s.text() == before)
    }

    @Test func aKeyWithoutLevelPIsRefused() throws {
        // A table where the key lacks level P stands for a schema that took it away.
        let table = [
            ConfigKeyInfo(
                path: "run.vm.cpus", keyClass: .run, levels: [.global, .run], defaultValue: nil,
                hint: nil)
        ]
        #expect(throws: AviaryError.self) {
            try ProjectSettingInput.savableKey("run.vm.cpus", table: table)
        }
        #expect(try ProjectSettingInput.savableKey("run.vm.cpus") == .vmCpus)
    }

    @Test func valuesThatFailACheckAreRefusedAndNotQuoted() async throws {
        let profiles: RecordJSON = .object([
            "vm": .object([
                "profiles": .object([
                    "small": .object([:]), "standard": .object([:]), "large": .object([:]),
                ])
            ])
        ])
        let s = try setup(effectiveConfig: profiles)
        defer { Task { await s.close() } }
        let before = try s.text()
        let cases: [(String, String?, [String]?)] = [
            ("run.vm.cpus", "0", nil), ("run.vm.cpus", "-1", nil), ("run.vm.cpus", "abc", nil),
            ("run.vm.cpus", "99999", nil), ("run.vm.cpus", "٣", nil),
            ("run.vm.memory", "lots", nil), ("run.vm.memory", "0GB", nil),
            ("run.network.mode", "closed", nil), ("run.vm.profile", "nosuchprofile", nil),
            ("run.vm.profile", "Large", nil), ("run.agent.model", "-rf", nil),
            ("run.agent.effort", "extreme", nil),
            ("run.vm.memory", String(repeating: "9", count: 300), nil),
            ("run.filesystem.volumes", nil, ["relative/path"]),
            ("run.filesystem.volumes", nil, ["/"]),
            ("run.filesystem.volumes", nil, ["/Users/test/a", "/Users/test/a"]),
            ("run.filesystem.volumes", nil, (0..<9).map { "/Users/test/v\($0)" }),
            ("run.filesystem.volumes", "/Users/test/a", nil),
            ("run.vm.cpus", "4", ["/Users/test/a"]),
        ]
        for (key, value, values) in cases {
            let result = await save(s, key, value, values: values)
            guard case .failure(let error) = result else {
                Issue.record("\(key) = \(String(describing: value ?? values?.first)) was saved")
                continue
            }
            #expect(error.message.contains(key))
            if let value, value.count > 2 { #expect(!error.message.contains(value)) }
            #expect(error.diagnostics.isEmpty)
        }
        #expect(try s.text() == before)
    }

    @Test func anAgentWithoutModelsRefusesModelAndEffort() async throws {
        let s = try setup(agentOptions: .none)
        defer { Task { await s.close() } }
        for (key, value) in [("run.agent.model", "opus"), ("run.agent.effort", "high")] {
            await #expect(throws: AviaryError.self) { try await save(s, key, value).get() }
        }
    }

    // MARK: YAML injection (security negatives)

    @Test func yamlSyntaxInAValueIsRefusedAndNeverReachesTheFile() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        let before = try s.text()
        let hostile = [
            "opus\nrun:\n  network:\n    mode: open", "opus # comment", "opus: x",
            "\"opus\"", "'opus'", "opus\"\nmode: open", "opus\r\nx", "opus\u{2028}x",
            "{a: b}", "a]: b", "&anchor opus", "*alias", "!!str opus",
        ]
        for key in ["run.agent.model", "run.vm.memory", "run.vm.profile", "run.network.mode"] {
            for value in hostile {
                let result = await save(s, key, value)
                guard case .failure(let error) = result else {
                    Issue.record("\(key) took \(value.debugDescription)")
                    continue
                }
                #expect(!error.message.contains(value))
            }
        }
        for value in [
            "/Users/test/a\"]\nrun: {}", "/Users/test/a\n- /etc", "/Users/test/a # x\u{0}",
        ] {
            await #expect(throws: AviaryError.self) {
                try await save(s, "run.filesystem.volumes", values: [value]).get()
            }
        }
        #expect(try s.text() == before)
        #expect(try s.resolved().config.tree["run"]?["network"]?["mode"]?.string == "allowlist")
    }

    @Test func aFolderWithQuotesColonAndHashIsWrittenAsOneQuotedItem() async throws {
        // A Mac folder name may hold these characters; they stay inside one quoted item.
        let s = try setup()
        defer { Task { await s.close() } }
        let odd = "/Users/test/a \"b\": c # d, ] \\ e"
        _ = try await save(s, "run.filesystem.volumes", values: [odd]).get()
        let tree = try s.resolved().config.tree
        #expect(tree["run"]?["filesystem"]?["volumes"]?.sequence?.map(\.string) == [odd])
        #expect(tree["run"]?["network"]?["mode"]?.string == "allowlist")
    }

    @Test func theEditorEscapesAndRefusesWhatCannotBeOneLine() throws {
        let file = "/tmp/aviary-not-written.yaml"
        let start = "schema: 1\nkind: Project\nrun:\n  vm:\n    memory: 8GB # mine\n"
        for value in ["a\"b", "a: b", "a # b", "a\\b", "'a'"] {
            let text = try AgentPermissionFile.setting(
                "memory", section: "vm", to: .string(value), in: start, path: file)
            #expect(text.contains("# mine"))
            #expect(
                AgentPermissionFile.string(
                    "memory", section: "vm", in: text, url: URL(fileURLWithPath: file)) == value)
        }
        for value in ["a\nb", "a\rb", "a\u{0}b", "a\u{2029}b", "a\u{85}b"] {
            #expect(throws: AviaryError.self) {
                try AgentPermissionFile.setting(
                    "memory", section: "vm", to: .string(value), in: start, path: file)
            }
            #expect(throws: AviaryError.self) {
                try AgentPermissionFile.setting(
                    "volumes", section: "filesystem", to: .list(["/a", value]), in: start,
                    path: file)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: file))
    }

    // MARK: Each injection guard by itself (review M1)

    private static let file = "/tmp/aviary-not-written.yaml"
    private static let start = "schema: 1\nkind: Project\nrun:\n  vm:\n    memory: 8GB # mine\n"

    /// Guard: `Scalar.quoted` refuses control characters, YAML line breaks and format
    /// characters, with no other check in front of it.
    @Test func theQuoterRefusesWhatNoSingleLineCanHold() {
        typealias Scalar = AgentPermissionFile.Scalar
        for value in [
            "a\nb", "a\rb", "a\r\nb", "a\u{2028}b", "a\u{2029}b", "a\u{85}b", "a\tb", "a\u{0}b",
            "a\u{1B}b", "a\u{7F}b", "a\u{FEFF}b", "a\u{202E}b", "a\u{2066}b",
        ] {
            #expect(Scalar.quoted(value) == nil, "\(value.debugDescription)")
            #expect(Scalar.string(value).yaml == nil, "\(value.debugDescription)")
            #expect(Scalar.list(["/a", "/b" + value]).yaml == nil, "\(value.debugDescription)")
        }
        #expect(Scalar.list(["/a", "/b"]).yaml == "[\"/a\", \"/b\"]")
    }

    /// Guard: the escaping of `\` and `"` in `Scalar.quoted`. Each value goes through the
    /// editor and the YAML reader and must come back the same, with the other key and the
    /// comment kept.
    @Test func hostileStringsComeBackFromTheReaderByteForByte() throws {
        let url = URL(fileURLWithPath: Self.file)
        let values = [
            "a # b", "a: b", "a\"b", "\"", "\\", "a\\\"b", "\\\"\n".dropLast().description, "'a'",
            "-a", "- a", "?a", "? a", "|", ">", "&a", "*a", "!a", "!!str a", "%a", "@a", "{a: b}",
            "[a]", "a]", "a}", "a, b", "yes", "no", "null", "~", "0x10", "1e3", "true", ".inf",
            "<<", "---", "...", "#a", " a ", "a #", "Persian پروژه", "文档",
        ]
        for value in values {
            let start = Self.start + "  network:\n    mode: allowlist\n"
            let text = try AgentPermissionFile.setting(
                "memory", section: "vm", to: .string(value), in: start, path: Self.file)
            #expect(text.contains("8GB") == false)
            #expect(text.contains("# mine"), "\(value.debugDescription)")
            let node = AgentPermissionFile.node("memory", section: "vm", in: text, url: url)
            #expect(node?.string == value, "\(value.debugDescription)")
            #expect(
                AgentPermissionFile.string("mode", section: "network", in: text, url: url)
                    == "allowlist", "\(value.debugDescription)")
        }
        let list = try AgentPermissionFile.setting(
            "volumes", section: "filesystem", to: .list(values.map { "/" + $0 }), in: Self.start,
            path: Self.file)
        let items = AgentPermissionFile.node("volumes", section: "filesystem", in: list, url: url)
        #expect(items?.sequence?.map(\.string) == values.map { "/" + $0 })
        #expect(!FileManager.default.fileExists(atPath: Self.file))
    }

    /// Guard: the readback. Only it refuses this edit: the key's line passes every line check,
    /// but the value it replaces ends a flow mapping that started on another line.
    @Test func onlyTheReadbackRefusesAMultiLineFlowMapping() {
        let start = "schema: 1\nkind: Project\nrun:\n  network: {\n    mode: allowlist }\n"
        do {
            let text = try AgentPermissionFile.setting(
                "mode", section: "network", to: .string("open"), in: start, path: Self.file)
            Issue.record("the edit was returned: \(text.debugDescription)")
        } catch {
            #expect(
                error.message
                    == "The project file has a layout Aviary cannot edit. Set run.network.mode "
                    + "in the file by hand.")
        }
    }

    /// Guard: the form check of folders in `ProjectSettingInput.scalar`, before any file is
    /// read (the schema would refuse most of these later, so the API test does not pin it).
    @Test func theInputCheckRefusesFoldersByForm() {
        for bad in ["relative", "/", "", "/a\u{202E}b", "/" + String(repeating: "a", count: 1024)] {
            #expect(throws: AviaryError.self, "\(bad.debugDescription)") {
                try ProjectSettingInput.scalar(
                    key: .filesystemVolumes, value: nil, values: ["/Users/a", bad],
                    agent: Self.modelOptions)
            }
        }
        #expect(
            (try? ProjectSettingInput.scalar(
                key: .filesystemVolumes, value: nil, values: ["/Users/a"], agent: Self.modelOptions))
                == .list(["/Users/a"]))
    }

    /// Guard: the readback's comparison of the rest of the tree. The edit parses and the key is
    /// gone, but a plain scalar's continuation line would become the value of `run`.
    @Test func onlyTheReadbackRefusesAnEditThatChangesAnotherKey() {
        let start = "schema: 1\nkind: Project\nrun:\n  vm:\n    memory: 8GB\n      extra\n"
        do {
            let text = try AgentPermissionFile.setting(
                "memory", section: "vm", to: nil, in: start, path: Self.file)
            Issue.record("the edit was returned: \(text.debugDescription)")
        } catch {
            #expect(
                error.message
                    == "The project file has a layout Aviary cannot edit. Set run.vm.memory "
                    + "in the file by hand.")
        }
    }

    /// Guard: `isVolumeForm` and the quoter together, end to end. Folder names that pass the
    /// form check but are YAML syntax come back from the real loader byte for byte, and no
    /// other key changes.
    @Test func hostileFolderNamesComeBackFromTheLoaderByteForByte() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        let batches = [
            [
                "/Users/test/a\"]\nx".replacingOccurrences(of: "\n", with: " "),
                "/Users/test/- ? | > & * ! % @ { [",
                "/Users/test/yes", "/Users/test/b\\\"c\\", "/Users/test/run: {}",
                "/Users/test/#x # y", "/Users/test/'q'", "/Users/test/پروژه های\u{200C}من",
            ],
            ["/~", "/null", "/0x10", "/1e3", "/Users/test/ lead and trail ", "/Users/test/!!str"],
        ]
        for batch in batches {
            #expect(batch.allSatisfy(ProjectSettingLimits.isVolumeForm))
            _ = try await save(s, "run.filesystem.volumes", values: batch).get()
            let tree = try s.resolved().config.tree
            let read = tree["run"]?["filesystem"]?["volumes"]?.sequence?.map(\.string)
            #expect(read == batch.map { Optional($0) })
            #expect(tree["run"]?["network"]?["mode"]?.string == "allowlist")
        }
    }

    // MARK: Layout gaps (review L7)

    @Test func aNullVolumesKeyCanBeReplacedAndRemoved() throws {
        let url = URL(fileURLWithPath: Self.file)
        for null in ["", " # none yet", " ~", " null"] {
            let start = Self.start + "  filesystem:\n    volumes:\(null)\n    mode: isolated\n"
            let text = try AgentPermissionFile.setting(
                "volumes", section: "filesystem", to: .list(["/Users/a"]), in: start,
                path: Self.file)
            #expect(
                AgentPermissionFile.node("volumes", section: "filesystem", in: text, url: url)?
                    .sequence?.map(\.string) == ["/Users/a"], "\(null.debugDescription)")
            if null.contains("#") { #expect(text.contains("volumes: [\"/Users/a\"] # none yet")) }
            let removed = try AgentPermissionFile.setting(
                "volumes", section: "filesystem", to: nil, in: start, path: Self.file)
            #expect(!removed.contains("volumes"), "\(null.debugDescription)")
            #expect(removed.contains("mode: isolated"))
        }
    }

    @Test func aRemovalThatEmptiesASectionKeepsItsComments() throws {
        let start =
            "schema: 1\nkind: Project\nrun: # the run\n  filesystem: # my folders\n"
            + "    volumes: [\"/Users/a\"]\n"
        let text = try AgentPermissionFile.setting(
            "volumes", section: "filesystem", to: nil, in: start, path: Self.file)
        #expect(text == "schema: 1\nkind: Project\n# the run\n  # my folders\n")
        // Without comments the emptied lines go.
        let plain = try AgentPermissionFile.setting(
            "volumes", section: "filesystem", to: nil,
            in: "schema: 1\nkind: Project\nrun:\n  vm:\n    cpus: 2\n  filesystem:\n"
                + "    volumes: [\"/Users/a\"]\n", path: Self.file)
        #expect(plain == "schema: 1\nkind: Project\nrun:\n  vm:\n    cpus: 2\n")
    }

    // MARK: Rows (review L4)

    @Test func theAllowRowShowsHostAndPortOnly() async throws {
        let config: RecordJSON = .object([
            "run": .object([
                "network": .object([
                    "allow": .array([
                        .object([
                            "host": .string("api.example.com"),
                            "credential": .string("secret-slot"),
                            "methods": .array([.string("GET")]),
                            "paths": .array([.string("/v1/*")]),
                        ]),
                        .object(["host": .string("db.example.com"), "port": .int(5432)]),
                        .object(["host": .string("x.example.com"), "port": .double(8443)]),
                        .object(["name": .string("no host")]),
                    ])
                ])
            ])
        ])
        let s = try setup(effectiveConfig: config)
        defer { Task { await s.close() } }
        let reply = try await settings(s).get()
        let row = try #require(reply.rows.first { $0.key == "run.network.allow" })
        #expect(row.values == ["api.example.com", "db.example.com:5432", "x.example.com:8443"])
        #expect(row.value == "api.example.com, db.example.com:5432, x.example.com:8443")
        #expect(row.value?.contains("secret") == false)
    }

    // MARK: StartRunRequest (rulings L3, L5)

    @Test func theRunLevelBeatsTheProjectForModelEffortAndVolumes() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        _ = try await save(s, "run.agent.model", "sonnet").get()
        _ = try await save(s, "run.agent.effort", "low").get()
        _ = try await save(
            s, "run.filesystem.volumes", values: ["/Users/test/p1", "/Users/test/p2"]
        )
        .get()
        let request = StartRunRequest(
            agentId: "claude-code", projectRoot: "/Users/test/Projects/web-app",
            workingFolder: "/Users/test/Projects/web-app", columns: 80, rows: 24,
            environment: [:], arguments: [], stdin: .pipe, volumes: ["/Users/test/r1"],
            model: "opus", effort: "high")
        let resolved = try s.resolved(request)
        let tree = resolved.config.tree
        #expect(tree["run"]?["agent"]?["model"]?.string == "opus")
        #expect(tree["run"]?["agent"]?["effort"]?.string == "high")
        // The Run level's list replaces the Project's.
        #expect(
            tree["run"]?["filesystem"]?["volumes"]?.sequence?.map(\.string) == ["/Users/test/r1"])
        for key in ["run.agent.model", "run.agent.effort", "run.filesystem.volumes"] {
            #expect(resolved.config.origins[key]?.origin.level == .run, "\(key)")
        }
        // Without the fields the project's values hold.
        let plain = try s.resolved(
            StartRunRequest(
                agentId: "claude-code", projectRoot: "/Users/test/Projects/web-app",
                workingFolder: "/Users/test/Projects/web-app", columns: 80, rows: 24,
                environment: [:], arguments: [], stdin: .pipe))
        #expect(plain.config.tree["run"]?["agent"]?["model"]?.string == "sonnet")
        #expect(plain.config.origins["run.agent.model"]?.origin.level == .project)
    }

    @Test func aStartRequestWithBadRunLevelFieldsIsRefused() throws {
        func request(volumes: [String]? = nil, model: String? = nil, effort: String? = nil)
            -> Data
        {
            try! XPCEnvelope.encode(
                StartRunRequest(
                    agentId: "claude-code", projectRoot: "/tmp/p", workingFolder: "/tmp/p",
                    columns: 80, rows: 24, environment: [:], arguments: [], stdin: .pipe,
                    volumes: volumes, model: model, effort: effort))
        }
        let good = try DaemonAPI.parse(
            startRequest: request(volumes: ["/Users/a"], model: "opus", effort: "high"))
        #expect(good.volumes == ["/Users/a"] && good.model == "opus" && good.effort == "high")
        let bad: [Data] = [
            request(volumes: (0..<9).map { "/v\($0)" }), request(volumes: ["relative"]),
            request(volumes: ["/"]), request(volumes: ["/a\nb"]), request(model: ""),
            request(model: "a\nb"), request(model: String(repeating: "m", count: 65)),
            request(effort: ""), request(effort: "x\u{0}"),
            // Review L3: the form rule of amendment C33.
            request(model: "x y"), request(model: "-rf"), request(model: "a=b"),
            request(model: "opus;rm"), request(model: "ópus"), request(effort: "high now"),
            request(effort: "--effort"), request(effort: "$(x)"),
        ]
        for data in bad {
            #expect(throws: AviaryError.self) { try DaemonAPI.parse(startRequest: data) }
            do {
                _ = try DaemonAPI.parse(startRequest: data)
            } catch {
                for value in ["x y", "-rf", "a=b", "opus;rm", "ópus", "high now", "$(x)"] {
                    #expect(!error.message.contains(value))
                }
            }
        }
        let fine = try DaemonAPI.parse(
            startRequest: request(model: "claude-opus-4.5[1m]", effort: "xhigh"))
        #expect(fine.model == "claude-opus-4.5[1m]" && fine.effort == "xhigh")
    }

    // MARK: Wave 13: ports, firewall, bypass (rulings M1 to M4, M7, M8; protocol 17)

    @Test func theLimitsOfBothEndsAreTheConfigChecksLimits() {
        #expect(ProjectSettingLimits.maxPorts == PortChecks.maxCount)
        #expect(ProjectSettingLimits.maxBlockAddresses == FirewallChecks.maxAddresses)
        #expect(ProjectSettingLimits.maxBlockCountries == FirewallChecks.maxCountries)
        #expect(ProjectSettingLimits.maxHostPatterns == GatewayWire.maxDenyEntries)
        #expect(ProjectSettingLimits.maxHostBytes == GatewayWire.maxHostBytes)
        #expect(PortForwardState.lowestMacPort == PortChecks.lowestMacPort)
    }

    @Test func eachWave13KeyIsWrittenAndReadBackByTheLoader() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        let saves: [(String, [String])] = [
            ("run.ports", ["3000", "8080:3000"]),
            // Review 3, A-L4 refuses `*.com` for the bypass list only; deny still takes it.
            ("run.network.deny", ["evil.example.com", "*.ads.example.net", "*.zip"]),
            ("run.network.blockAddresses", ["203.0.113.0/24", "2001:db8::1", "198.51.100.7"]),
            ("run.network.blockCountries", ["KP", "IR"]),
            ("run.network.tlsPassthrough", ["bank.example.com", "*.pinned.example.org"]),
        ]
        for (key, values) in saves {
            let reply = try await save(s, key, values: values).get()
            #expect(reply.values == values, "\(key)")
            #expect(reply.value == nil, "\(key)")
        }
        let text = try s.text()
        // The file edited as text keeps its comments and other keys.
        #expect(text.hasPrefix("# The Project file of the end-to-end loader test"))
        #expect(text.contains("host: registry.npmjs.org"))
        #expect(text.contains("- .env"))
        let resolved = try s.resolved()
        let tree = resolved.config.tree
        #expect(tree["run"]?["ports"]?.sequence?.map(\.string) == ["3000", "8080:3000"])
        #expect(
            tree["run"]?["network"]?["blockCountries"]?.sequence?.map(\.string) == ["KP", "IR"])
        let deny = tree["run"]?["network"]?["deny"]?.sequence?.compactMap(\.string) ?? []
        #expect(deny.contains("evil.example.com") && deny.contains("*.ads.example.net"))
        let blocked =
            tree["run"]?["network"]?["blockAddresses"]?.sequence?.compactMap(\.string) ?? []
        #expect(Set(blocked).isSuperset(of: ["203.0.113.0/24", "2001:db8::1", "198.51.100.7"]))
        let bypass =
            tree["run"]?["network"]?["tlsPassthrough"]?.sequence?.compactMap(\.string) ?? []
        #expect(bypass.contains("bank.example.com"))
        #expect(resolved.config.origins["run.ports"]?.origin.level == .project)
        #expect(resolved.config.origins["run.network.blockCountries"]?.origin.level == .project)

        // The rows show the project's lists.
        let rows = try await settings(s).get().rows
        for (key, values) in saves {
            let row = rows.first { $0.key == key }
            #expect(row?.savable == true, "\(key)")
            #expect(row?.projectValues == values, "\(key)")
        }
    }

    @Test func anEmptyBlockCountriesListIsWrittenAndLiftsTheDefault() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        let before = try s.resolved().config.tree
        #expect(before["run"]?["network"]?["blockCountries"]?.sequence?.map(\.string) == ["KP"])

        let reply = try await save(s, "run.network.blockCountries", values: []).get()
        #expect(reply.values == [])
        let text = try s.text()
        #expect(text.contains("blockCountries: []"))
        #expect(text.contains("host: registry.npmjs.org"))
        let tree = try s.resolved().config.tree
        #expect(tree["run"]?["network"]?["blockCountries"]?.sequence?.isEmpty == true)
        let row = try await settings(s).get().rows.first {
            $0.key == "run.network.blockCountries"
        }
        #expect(row?.projectValues == [])

        // Nil removes the key, so the default holds again.
        let removed = try await save(s, "run.network.blockCountries").get()
        #expect(removed.values == nil)
        #expect(!(try s.text()).contains("blockCountries"))
        let again = try s.resolved().config.tree
        #expect(again["run"]?["network"]?["blockCountries"]?.sequence?.map(\.string) == ["KP"])

        // For the other list keys an empty list removes the key, as in protocol 16.
        _ = try await save(s, "run.ports", values: ["3000"]).get()
        let gone = try await save(s, "run.ports", values: []).get()
        #expect(gone.values == nil)
        #expect(!(try s.text()).contains("ports"))
    }

    @Test func badEntriesOfEachListKeyAreRefusedAndNothingIsWritten() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        let before = try s.text()
        let many = { (n: Int, f: (Int) -> String) in (0..<n).map(f) }
        let cases: [(String, [String])] = [
            // Ports: a Mac port below 1024, out of range, a leading zero, a wrong form, too
            // many, the same Mac port twice.
            ("run.ports", ["80"]), ("run.ports", ["1023:3000"]), ("run.ports", ["0"]),
            ("run.ports", ["65536"]), ("run.ports", ["8080:70000"]), ("run.ports", ["03000"]),
            ("run.ports", ["3000/tcp"]), ("run.ports", ["1:2:3"]), ("run.ports", ["-3000"]),
            ("run.ports", ["/Users/test/x"]), ("run.ports", many(17) { "\(3000 + $0)" }),
            ("run.ports", ["8080:3000", "8080:4000"]), ("run.ports", ["3000", "3000:4000"]),
            // Blocked domains and bypass hosts: host patterns only.
            ("run.network.deny", ["bad host"]), ("run.network.deny", ["a..b"]),
            ("run.network.deny", ["-a.com"]), ("run.network.deny", ["*.*.a.com"]),
            ("run.network.deny", ["évil.com"]), ("run.network.deny", ["*"]),
            ("run.network.deny", ["a.com:443"]), ("run.network.deny", [""]),
            ("run.network.deny", [String(repeating: "a", count: 64) + ".com"]),
            ("run.network.deny", many(1025) { "h\($0).example.com" }),
            ("run.network.tlsPassthrough", ["https://bank.example.com"]),
            ("run.network.tlsPassthrough", ["bank.example.com/"]),
            // Review 3, A-L4: a bypass base of one label.
            ("run.network.tlsPassthrough", ["*.com"]),
            ("run.network.tlsPassthrough", ["bank.example.com", "*.io"]),
            // Blocked addresses: an address or a CIDR range.
            ("run.network.blockAddresses", ["10.0.0.0/33"]),
            ("run.network.blockAddresses", ["2001:db8::/129"]),
            ("run.network.blockAddresses", ["fe80::1%en0"]),
            ("run.network.blockAddresses", ["example.com"]),
            ("run.network.blockAddresses", ["1.2.3"]),
            ("run.network.blockAddresses", ["1.2.3.4/024"]),
            ("run.network.blockAddresses", ["1.2.3.4/"]),
            ("run.network.blockAddresses", many(257) { "10.0.\($0 / 256).\($0 % 256)" }),
            // Blocked countries: two upper-case letters.
            ("run.network.blockCountries", ["kp"]), ("run.network.blockCountries", ["KPX"]),
            ("run.network.blockCountries", ["K"]), ("run.network.blockCountries", ["Kp"]),
            ("run.network.blockCountries", ["ＫＰ"]), ("run.network.blockCountries", ["KP", "KP"]),
            ("run.network.blockCountries", many(251) { _ in "KP" }),
            // Control and format characters (C37): bidi override, zero width, NUL, line feed.
            ("run.network.deny", ["evil\u{202E}moc.example.com"]),
            ("run.network.tlsPassthrough", ["bank.example.com\u{200B}"]),
            ("run.ports", ["3000\u{0}"]), ("run.network.blockAddresses", ["1.2.3.4\n"]),
            ("run.network.blockCountries", ["K\u{2066}P"]),
            ("run.network.deny", ["a.com\u{2028}b.com"]),
        ]
        for (key, values) in cases {
            let result = await save(s, key, values: values)
            guard case .failure(let error) = result else {
                Issue.record("\(key) saved \(values.prefix(2).debugDescription)")
                continue
            }
            #expect(error.code == .invalidState, "\(key)")
            #expect(error.message.hasPrefix("\(key) was not saved: "), "\(error.message)")
            // The message names the entry by its place and never quotes it. A short number
            // may stand in the message's own example ("such as 3000").
            for value in values where value.count >= 4 && Int(value) == nil {
                #expect(!error.message.contains(value), "\(error.message)")
            }
        }
        // A list key never takes `value`.
        for key in ["run.ports", "run.network.deny", "run.network.blockCountries"] {
            let result = await save(s, key, "3000")
            #expect((try? result.get()) == nil, "\(key)")
        }
        #expect(try s.text() == before)
    }

    @Test func keysOutsideTheListAreRefused() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        let before = try s.text()
        for key in [
            "run.network.allowPrivate", "run.network.quic", "run.network.dropAllow",
            "run.portsx", "run.port", "run.network.blockcountries", "run.network",
            "run.ports.0", "run.network.deny ",
        ] {
            let result = await save(s, key, values: ["3000"])
            guard case .failure(let error) = result else {
                Issue.record("the key \(key.debugDescription) was saved")
                continue
            }
            #expect(error.message == "This setting cannot be saved for the project.")
        }
        #expect(try s.text() == before)
    }

    @Test func theWriterEditsTwoLevelKeysAndRefusesAnAnchorInRun() throws {
        let path = "/tmp/aviary-test-not-written.yaml"
        // Insert into an empty file, into an existing `run`, replace, and remove with `run`.
        let fresh = try AgentPermissionFile.setting(
            keys: ["run", "ports"], to: .list(["3000"]), in: "", path: path)
        #expect(fresh == "run:\n  ports: [\"3000\"]\n")
        let base = "version: 1\n# keep\nrun:\n  network:\n    mode: open\n"
        let added = try AgentPermissionFile.setting(
            keys: ["run", "ports"], to: .list(["3000", "8080:3000"]), in: base, path: path)
        #expect(added.hasPrefix("version: 1\n# keep\nrun:\n"))
        #expect(added.contains("  ports: [\"3000\", \"8080:3000\"]\n"))
        #expect(added.contains("    mode: open\n"))
        let replaced = try AgentPermissionFile.setting(
            keys: ["run", "ports"], to: .list(["4000"]), in: added, path: path)
        #expect(replaced.contains("ports: [\"4000\"]") && !replaced.contains("3000"))
        let removed = try AgentPermissionFile.setting(
            keys: ["run", "ports"], to: nil, in: replaced, path: path)
        #expect(removed == base)
        let only = try AgentPermissionFile.setting(
            keys: ["run", "ports"], to: nil, in: "version: 1\nrun:\n  ports: [\"3000\"]\n",
            path: path)
        #expect(only == "version: 1\n")
        // An anchor or alias anywhere in `run` is refused for a key directly under `run`.
        let anchored = "version: 1\nrun:\n  network: &n\n    mode: open\n"
        #expect(throws: AviaryError.self) {
            try AgentPermissionFile.setting(
                keys: ["run", "ports"], to: .list(["3000"]), in: anchored, path: path)
        }
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    /// Amendment C46: the writer edits `run.agent.mcp.allow`, a key four levels deep, and
    /// refuses an anchor or alias anywhere in `run.agent`.
    @Test func theWriterEditsFourLevelKeysAndRefusesAnAnchorInTheSection() throws {
        let path = "/tmp/aviary-test-not-written.yaml"
        let keys = ["run", "agent", "mcp", "allow"]
        let fresh = try AgentPermissionFile.setting(
            keys: keys, to: .list(["github"]), in: "", path: path)
        #expect(fresh == "run:\n  agent:\n    mcp:\n      allow: [\"github\"]\n")
        let base = "version: 1\nrun:\n  agent:\n    model: opus\n"
        let added = try AgentPermissionFile.setting(
            keys: keys, to: .list(["a", "b"]), in: base, path: path)
        let head = "version: 1\nrun:\n  agent:\n"
        #expect(added == head + "    mcp:\n      allow: [\"a\", \"b\"]\n    model: opus\n")
        let empty = try AgentPermissionFile.setting(
            keys: keys, to: .list([]), in: added, path: path)
        #expect(empty == head + "    mcp:\n      allow: []\n    model: opus\n")
        let removed = try AgentPermissionFile.setting(keys: keys, to: nil, in: empty, path: path)
        #expect(removed == base)
        for anchored in [
            "version: 1\nrun:\n  agent: &a\n    model: opus\n",
            "version: 1\nrun:\n  agent:\n    mcp: &m\n      allow: [\"x\"]\n",
            "version: 1\nrun:\n  agent:\n    args: &g [\"x\"]\n",
        ] {
            #expect(throws: AviaryError.self) {
                try AgentPermissionFile.setting(
                    keys: keys, to: .list(["github"]), in: anchored, path: path)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    /// Review F2: the four-level writer refuses a parent that is a scalar or a flow mapping,
    /// drops empty parents on removal without touching a sibling section, and puts the key
    /// under a parent line that ends in a comment.
    @Test func theWriterEditsFourLevelKeysOnlyUnderABlockParent() throws {
        let path = "/tmp/aviary-test-not-written.yaml"
        let keys = ["run", "agent", "mcp", "allow"]
        // Negative (a): a scalar parent is refused.
        #expect(throws: AviaryError.self) {
            try AgentPermissionFile.setting(
                keys: keys, to: .list(["github"]), in: "run:\n  agent:\n    mcp: x\n",
                path: path)
        }
        // Negative (b): a flow parent is refused, and nothing is written.
        #expect(throws: AviaryError.self) {
            try AgentPermissionFile.setting(
                keys: keys, to: .list(["github"]), in: "run:\n  agent: {model: opus}\n",
                path: path)
        }
        // (c) Removing the only key of `mcp` and `agent` drops both lines, keeps the sibling.
        let only =
            "version: 1\nrun:\n  agent:\n    mcp:\n      allow: [\"x\"]\n"
            + "  context:\n    actAt: 90\n"
        let removed = try AgentPermissionFile.setting(keys: keys, to: nil, in: only, path: path)
        #expect(removed == "version: 1\nrun:\n  context:\n    actAt: 90\n")
        // (d) A parent line with a comment and no value gets the key indented under it.
        let commented = "version: 1\nrun:\n  agent:\n    mcp: # the servers\n"
        let added = try AgentPermissionFile.setting(
            keys: keys, to: .list(["github"]), in: commented, path: path)
        #expect(added.contains("    mcp: # the servers\n      allow: [\"github\"]\n"), "\(added)")
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    /// The country table the app ships, in the repository.
    static var repositoryCountryTable: URL {
        var url = URL(fileURLWithPath: #filePath)
        // Up five: the file, Tests, Daemon, aviaryd, daemon.
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(
            "apps/Aviary/DesignSystem/Colors.xcassets/GeoIP.dataset/geoip.bin")
    }

    /// Ruling M4 (review 2, M-2): a code the country table does not know is refused when it is
    /// saved and in a start request; a missing table refuses a code that cannot be checked; an
    /// empty list needs no table.
    @Test func unknownCountryCodesAreRefusedAtSaveAndStart() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        let before = try s.text()
        for values in [["AA"], ["ZZ"], ["UK"], ["KP", "XX"]] {
            let result = await save(s, "run.network.blockCountries", values: values)
            guard case .failure(let error) = result else {
                Issue.record("saved \(values)")
                continue
            }
            #expect(error.code == .invalidState)
            #expect(error.message.contains("does not know"), "\(error.message)")
            #expect(error.message.contains("entry \(values.count)"), "\(error.message)")
        }
        #expect(try s.text() == before)
        let saved = try await save(s, "run.network.blockCountries", values: ["KP", "IR"]).get()
        #expect(saved.values == ["KP", "IR"])

        func parse(_ request: StartRunRequest) throws -> StartRunRequest {
            try DaemonAPI.parse(startRequest: XPCEnvelope.encode(request))
        }
        #expect(throws: AviaryError.self) { try parse(self.wave13Request(blockCountries: ["AA"])) }
        do {
            _ = try parse(wave13Request(blockCountries: ["KP", "UK"]))
            Issue.record("a start with UK was taken")
        } catch let error as AviaryError {
            #expect(error.message.contains("entry 2 (\"UK\")"), "\(error.message)")
        }
        #expect(try parse(wave13Request(blockCountries: ["KP"])).blockCountries == ["KP"])

        let missing = URL(fileURLWithPath: "/nonexistent-aviary-test/geoip.bin")
        let problem = ProjectSettingInput.listProblem(
            key: .networkBlockCountries, values: ["KP"], table: missing)
        #expect(problem?.contains("missing") == true, "\(problem ?? "nil")")
        #expect(
            ProjectSettingInput.listProblem(
                key: .networkBlockCountries, values: [], table: missing) == nil)
        #expect(
            ProjectSettingInput.listProblem(
                key: .networkBlockCountries, values: ["KP"], table: Self.repositoryCountryTable)
                == nil)
    }

    /// Review 2, L-2 and L-5: an IPv6 range with an end inside ::ffff:0:0/96 and an IPv4 part
    /// with a leading zero are refused when saved, with a plain message; a range that holds
    /// all of the mapped range, or lies inside it, is taken.
    @Test func mappedEdgesAndLeadingZerosAreRefusedAtSave() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        for (entry, words) in [
            ("::/80", "IPv4-mapped"), ("::ffff:0:0/95", "IPv4-mapped"),
            ("010.0.0.1", "leading zero"), ("0177.0.0.1/32", "leading zero"),
            ("10.00.0.1", "leading zero"), ("::ffff:010.0.0.1", "leading zero"),
        ] {
            let result = await save(s, "run.network.blockAddresses", values: [entry])
            guard case .failure(let error) = result else {
                Issue.record("saved \(entry)")
                continue
            }
            #expect(error.message.contains(words), "\(entry): \(error.message)")
            #expect(FirewallChecks.addressProblem(entry) != nil, "\(entry)")
        }
        for entry in ["::/64", "::/0", "::ffff:203.0.113.0/120", "10.0.0.1", "0.0.0.0/0", "::/96"] {
            #expect(
                (try? await save(s, "run.network.blockAddresses", values: [entry]).get()) != nil,
                "\(entry)")
            #expect(FirewallChecks.addressProblem(entry) == nil, "\(entry)")
        }
    }

    private func wave13Request(
        ports: [String]? = nil, deny: [String]? = nil, blockAddresses: [String]? = nil,
        blockCountries: [String]? = nil, bypass: [String]? = nil
    ) -> StartRunRequest {
        StartRunRequest(
            agentId: "claude-code", projectRoot: "/Users/test/Projects/web-app",
            workingFolder: "/Users/test/Projects/web-app", columns: 80, rows: 24,
            environment: [:], arguments: [], stdin: .pipe, ports: ports, deny: deny,
            blockAddresses: blockAddresses, blockCountries: blockCountries, bypass: bypass)
    }

    @Test func aStartRequestWithBadWave13FieldsIsRefusedNamingTheEntry() throws {
        func parse(_ request: StartRunRequest) throws -> StartRunRequest {
            try DaemonAPI.parse(startRequest: XPCEnvelope.encode(request))
        }
        let good = try parse(
            wave13Request(
                ports: ["3000", "8080:3000"], deny: ["evil.example.com"],
                blockAddresses: ["203.0.113.0/24", "2001:db8::/32"], blockCountries: [],
                bypass: ["*.bank.example.com"]))
        #expect(good.ports == ["3000", "8080:3000"] && good.blockCountries == [])
        #expect(
            try parse(wave13Request(ports: [], deny: [], blockAddresses: [], bypass: [])).ports
                == [])

        let bad: [(StartRunRequest, String)] = [
            (wave13Request(ports: ["3000", "80"]), "entry 2 (\"80\")"),
            (wave13Request(ports: ["443:3000"]), "\"443:3000\""),
            (wave13Request(ports: ["8080:3000", "8080:3001"]), "Mac port 8080"),
            (wave13Request(ports: (0..<17).map { "\(3000 + $0)" }), "at most 16"),
            (wave13Request(blockAddresses: ["10.0.0.0/40"]), "\"10.0.0.0/40\""),
            (wave13Request(blockAddresses: ["not-an-ip"]), "\"not-an-ip\""),
            (wave13Request(blockCountries: ["XYZ"]), "\"XYZ\""),
            (wave13Request(blockCountries: ["kp"]), "\"kp\""),
            (wave13Request(deny: ["bad host"]), "\"bad host\""),
            (wave13Request(bypass: ["*.*.x.com"]), "\"*.*.x.com\""),
        ]
        for (request, named) in bad {
            do {
                _ = try parse(request)
                Issue.record("accepted \(named)")
            } catch let error as AviaryError {
                #expect(error.code == .invalidState)
                #expect(error.message.hasPrefix("The request is not valid: "), "\(error.message)")
                #expect(error.message.contains(named), "\(error.message)")
            }
        }
        // A control or format character is refused and never echoed.
        for request in [
            wave13Request(deny: ["evil\u{202E}moc.com"]), wave13Request(ports: ["3000\u{1B}"]),
            wave13Request(blockCountries: ["K\u{200B}P"]),
            wave13Request(bypass: ["a.com\u{2029}"]),
        ] {
            do {
                _ = try parse(request)
                Issue.record("accepted a control character")
            } catch let error as AviaryError {
                #expect(error.message.contains("control or format character"))
                #expect(!ProjectSettingLimits.hasControl(error.message))
            }
        }
    }

    @Test func theRunLevelListsReachTheResolvedConfiguration() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        _ = try await save(s, "run.ports", values: ["3000"]).get()
        _ = try await save(s, "run.network.deny", values: ["p.example.com"]).get()
        _ = try await save(s, "run.network.blockCountries", values: ["IR"]).get()
        let resolved = try s.resolved(
            wave13Request(
                ports: ["9000:9000"], deny: ["r.example.com"], blockAddresses: ["192.0.2.1"],
                blockCountries: [], bypass: ["b.example.com"]))
        let tree = resolved.config.tree
        // `ports` and `blockCountries` replace the project's; the others are a union.
        #expect(tree["run"]?["ports"]?.sequence?.map(\.string) == ["9000:9000"])
        #expect(tree["run"]?["network"]?["blockCountries"]?.sequence?.isEmpty == true)
        let deny = tree["run"]?["network"]?["deny"]?.sequence?.compactMap(\.string) ?? []
        #expect(deny.contains("p.example.com") && deny.contains("r.example.com"))
        #expect(
            tree["run"]?["network"]?["blockAddresses"]?.sequence?.compactMap(\.string)
                .contains("192.0.2.1") == true)
        #expect(
            tree["run"]?["network"]?["tlsPassthrough"]?.sequence?.compactMap(\.string)
                .contains("b.example.com") == true)
        #expect(resolved.config.origins["run.ports"]?.origin.level == .run)
        #expect(resolved.config.origins["run.network.blockCountries"]?.origin.level == .run)

        // Absent fields change nothing.
        let plain = try s.resolved(wave13Request()).config.tree
        #expect(plain["run"]?["ports"]?.sequence?.map(\.string) == ["3000"])
        #expect(plain["run"]?["network"]?["blockCountries"]?.sequence?.map(\.string) == ["IR"])
    }

    // MARK: listImages (ruling L8)

    @Test(arguments: [true, false])
    func theImageListCarriesAutoRebuild(_ flag: Bool) async throws {
        let s = try setup(autoRebuild: flag)
        defer { Task { await s.close() } }
        let reply = decode(ImageListReply.self, await raw { s.api.listImages(reply: $0) })
        #expect(try reply.get().autoRebuild == flag)
    }

    /// Review L6: a configuration that does not load turns no automatic build on, and the
    /// list still answers with the default age limit.
    @Test func anUnloadableConfigurationAnswersNoAutoRebuild() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        var services = s.fixture.services
        services.globalImageSettings = { nil }
        let ages = Shared<[Int]>([])
        services.listImages = { age in
            ages.withLock { $0.append(age) }
            return []
        }
        let api = DaemonAPI(services: services, state: ServeState())
        let reply = decode(ImageListReply.self, await raw { api.listImages(reply: $0) })
        #expect(try reply.get().autoRebuild == false)
        #expect(ages.withLock { $0 } == [ImageSettings.defaultMaxAgeDays])
    }
}

// MARK: Context and auto keys (amendment C45)

extension ProjectSettingsTests {
    private static let sizedOptions: AgentModelOptions = {
        var options = modelOptions
        options.contextSizeRange = 150_000...900_000
        return options
    }()

    private func expectRefused(
        _ s: Setup, _ key: String, _ value: String, mentioning text: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        guard case .failure(let error) = await save(s, key, value) else {
            Issue.record("\(key) = \(value) was saved", sourceLocation: sourceLocation)
            return
        }
        #expect(error.message.contains(text), "\(error.message)", sourceLocation: sourceLocation)
    }

    @Test func eachContextKeyIsWrittenAndReadBackByTheLoader() async throws {
        let s = try setup(agentOptions: Self.sizedOptions)
        defer { Task { await s.close() } }
        let saves = [
            ("run.context.size", "200000"), ("run.context.warnAt", "75"),
            ("run.context.actAt", "85"), ("run.context.atAct", "notify"),
            ("auto.context", "suggest"), ("auto.memory", "off"), ("auto.model", "suggest"),
            ("auto.provider", "rules"),
        ]
        for (key, value) in saves {
            let reply = try await save(s, key, value).get()
            #expect(reply.value == value, "\(key)")
        }
        let tree = try s.resolved().config.tree
        #expect(tree["run"]?["context"]?["size"]?.string == "200000")
        #expect(tree["run"]?["context"]?["warnAt"]?.int == 75)
        #expect(tree["run"]?["context"]?["actAt"]?.int == 85)
        #expect(tree["run"]?["context"]?["atAct"]?.string == "notify")
        #expect(tree["auto"]?["context"]?.string == "suggest")
        #expect(tree["auto"]?["provider"]?.string == "rules")
        // `auto` too, and the Run level's size reaches the resolved configuration.
        _ = try await save(s, "run.context.size", "auto").get()
        #expect(try s.resolved().config.tree["run"]?["context"]?["size"]?.string == "auto")
        var request = StartRunRequest(
            agentId: "claude-code", projectRoot: "/p", workingFolder: "/p", environment: [:],
            arguments: [])
        request.contextSize = "300000"
        #expect(try s.resolved(request).config.tree["run"]?["context"]?["size"]?.string == "300000")
    }

    @Test func theRowsCarryTheLimitsAndTheUnavailableValues() async throws {
        let s = try setup(agentOptions: Self.sizedOptions)
        defer { Task { await s.close() } }
        let rows = try await settings(s).get().rows
        func limits(_ key: String) -> RunSettingLimits? { rows.first { $0.key == key }?.limits }
        #expect(
            limits("run.context.size")
                == RunSettingLimits(minimum: 150_000, maximum: 900_000, choices: ["auto"]))
        #expect(limits("run.context.warnAt") == RunSettingLimits(minimum: 50, maximum: 95))
        #expect(limits("run.context.actAt") == RunSettingLimits(minimum: 60, maximum: 99))
        // Amendment C47: compact and pause are no longer refused.
        #expect(limits("run.context.atAct")?.unavailable == [])
        #expect(limits("run.context.atAct")?.choices == ["notify", "compact", "pause"])
        // Stage 4, ruling B7: apply of the context and local-model are no longer refused.
        #expect(limits("auto.context")?.unavailable == [])
        #expect(limits("auto.provider")?.unavailable == [])
        #expect(limits("run.vm.cpus") == nil)
        #expect(rows.first { $0.key == "run.context.size" }?.savable == true)
    }

    /// Security negative test: a size the config's code refuses is not written, nor quoted.
    @Test func aBadSizeIsRefusedAndNotWritten() async throws {
        let s = try setup(agentOptions: Self.sizedOptions)
        defer { Task { await s.close() } }
        let before = try s.text()
        for bad in [
            "200 000", "+200000", "-200000", "200000.0", "0x30d40",
            String(repeating: "9", count: 30), "auto ", "--foo", "1;rm", "99999", "1000001",
            "149999", "900001", "Auto",
        ] {
            guard case .failure(let error) = await save(s, "run.context.size", bad) else {
                Issue.record("\(bad.debugDescription) was saved")
                continue
            }
            #expect(error.message.contains("run.context.size"))
            if bad.count > 5, bad != "auto " { #expect(!error.message.contains(bad)) }
        }
        // An empty value removes the key, as for every other key.
        #expect(try s.text() == before)
    }

    /// Security negative test: an agent with no size setting takes `auto` only.
    @Test func anAgentWithoutASizeSettingRefusesANumber() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        await expectRefused(s, "run.context.size", "200000", mentioning: "no context size setting")
        _ = try await save(s, "run.context.size", "auto").get()
    }

    /// Security negative test: actAt must stay above warnAt, in both orders of writing, and
    /// against the default of the other mark.
    @Test func actAtNotAboveWarnAtIsRefusedInBothOrders() async throws {
        do {
            let s = try setup()
            defer { Task { await s.close() } }
            _ = try await save(s, "run.context.warnAt", "80").get()
            await expectRefused(s, "run.context.actAt", "80", mentioning: "not above")
            _ = try await save(s, "run.context.actAt", "81").get()
        }
        do {
            let s = try setup()
            defer { Task { await s.close() } }
            _ = try await save(s, "run.context.actAt", "75").get()
            await expectRefused(s, "run.context.warnAt", "75", mentioning: "not above")
            await expectRefused(s, "run.context.warnAt", "90", mentioning: "not above")
            _ = try await save(s, "run.context.warnAt", "74").get()
        }
        do {
            let s = try setup()
            defer { Task { await s.close() } }
            // The default warnAt is 70.
            await expectRefused(s, "run.context.actAt", "65", mentioning: "not above")
            // The default actAt is 90.
            await expectRefused(s, "run.context.warnAt", "92", mentioning: "not above")
            let before = try s.text()
            await expectRefused(s, "run.context.warnAt", "49", mentioning: "run.context.warnAt")
            await expectRefused(s, "run.context.actAt", "100", mentioning: "run.context.actAt")
            await expectRefused(s, "run.context.actAt", "+95", mentioning: "run.context.actAt")
            #expect(try s.text() == before)
        }
    }

    /// Security negative test: each value the version gate refuses is refused at save too.
    @Test func eachGatedValueIsRefused() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        let before = try s.text()
        // Amendment C69: auto.model apply is accepted; memory has no rules yet.
        for (key, value) in [
            ("auto.memory", "apply")
        ] {
            await expectRefused(s, key, value, mentioning: "not available in this version")
        }
        for (key, value) in [
            ("run.context.atAct", "Notify"), ("auto.context", "on"), ("auto.provider", "x;y"),
        ] {
            await expectRefused(s, key, value, mentioning: key)
        }
        #expect(try s.text() == before)
    }

    /// Amendment C47: compact and pause at the act mark are saved.
    @Test func compactAndPauseAtTheActMarkAreSaved() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        for value in ["compact", "pause", "notify"] {
            let reply = try await save(s, "run.context.atAct", value).get()
            #expect(reply.value == value)
            #expect(try s.resolved().config.tree["run"]?["context"]?["atAct"]?.string == value)
        }
    }

    /// Amendment C46: the MCP allowlist is saved, an empty list is kept (no server) and nil
    /// removes it (no change).
    @Test func theMcpAllowlistIsSavedAndAnEmptyListIsKept() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        #expect(try s.resolved().config.tree["run"]?["agent"]?["mcp"]?["allow"] == nil)

        let reply = try await save(s, "run.agent.mcp.allow", values: ["github", "my_db-2"]).get()
        #expect(reply.values == ["github", "my_db-2"])
        func allow() throws -> [String?]? {
            try s.resolved().config.tree["run"]?["agent"]?["mcp"]?["allow"]?.sequence?
                .map(\.string)
        }
        #expect(try allow() == ["github", "my_db-2"])
        let row = try await settings(s).get().rows.first { $0.key == "run.agent.mcp.allow" }
        #expect(row?.savable == true)
        #expect(row?.projectValues == ["github", "my_db-2"])

        let empty = try await save(s, "run.agent.mcp.allow", values: []).get()
        #expect(empty.values == [])
        #expect(try allow() == [])

        let removed = try await save(s, "run.agent.mcp.allow").get()
        #expect(removed.values == nil)
        #expect(try s.resolved().config.tree["run"]?["agent"]?["mcp"]?["allow"] == nil)
    }

    /// Security negative test: a bad MCP allowlist is refused and nothing is written.
    @Test func aBadMcpAllowlistIsRefusedAndNotWritten() async throws {
        let s = try setup()
        defer { Task { await s.close() } }
        let before = try s.text()
        for values in [
            ["git.hub"], [""], ["my server"], ["caf\u{00E9}"], ["a\u{0000}b"], ["x\u{202E}y"],
            ["a!"], ["a/b"],
            [String(repeating: "a", count: 65)], (0..<33).map { "s\($0)" }, ["a", "a"],
            ["a:b"], ["a\nb"],
        ] {
            guard case .failure(let error) = await save(s, "run.agent.mcp.allow", values: values)
            else {
                Issue.record("\(values) was saved")
                continue
            }
            #expect(error.message.contains("run.agent.mcp.allow"), "\(values)")
        }
        // A value instead of a list is refused too.
        await expectRefused(s, "run.agent.mcp.allow", "github", mentioning: "run.agent.mcp.allow")
        #expect(try s.text() == before)
        // 32 names and a name of 64 bytes are the limits.
        let longest = (0..<31).map { "s\($0)" } + [String(repeating: "a", count: 64)]
        _ = try await save(s, "run.agent.mcp.allow", values: longest).get()
    }

    /// Sets `run.context.<name>` in the sandbox's Global file, as a person would by hand.
    private func setGlobal(_ s: Setup, _ name: String, _ value: Int) throws {
        let path = s.sandbox.globalPath
        let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        let edited = try AgentPermissionFile.setting(
            keys: ["run", "context", name], to: .int(value), in: text, path: path)
        try edited.write(toFile: path, atomically: true, encoding: .utf8)
    }

    /// Review L2: the other mark is the one the next start folds, from the Global file as it
    /// is on disk now, not a default or the run's stored value.
    @Test func theOrderCheckReadsTheGlobalFileAsItIsNow() async throws {
        do {
            // Global actAt 80 is set after the run started: a Project warnAt of 85 is refused.
            let s = try setup()
            defer { Task { await s.close() } }
            try setGlobal(s, "actAt", 80)
            await expectRefused(s, "run.context.warnAt", "85", mentioning: "not above")
            _ = try await save(s, "run.context.warnAt", "79").get()
        }
        do {
            // Global warnAt 88: a Project actAt of 85 is refused, 89 is saved.
            let s = try setup()
            defer { Task { await s.close() } }
            try setGlobal(s, "warnAt", 88)
            await expectRefused(s, "run.context.actAt", "85", mentioning: "not above")
            _ = try await save(s, "run.context.actAt", "89").get()
        }
        do {
            // The review's input 1: removing the Project actAt falls back to Global 80, not 90.
            let s = try setup()
            defer { Task { await s.close() } }
            try setGlobal(s, "actAt", 80)
            _ = try await save(s, "run.context.actAt", "95").get()
            _ = try await save(s, "run.context.warnAt", "85").get()
            await expectRefused(s, "run.context.actAt", "", mentioning: "not above")
            #expect(try s.text().contains("actAt: 95"))
        }
    }

    /// Review L4: a key path of another shape is an error, not a crash.
    @Test func theWriterRefusesAnUnsupportedKeyPath() {
        for keys in [["image", "x"], ["run"], ["auto", "a", "b"], ["run", "a", "b", "c", "d"]] {
            #expect(throws: AviaryError.self) {
                _ = try AgentPermissionFile.setting(
                    keys: keys, to: .int(1), in: "", path: "/nonexistent/config.yaml")
            }
        }
    }
}
