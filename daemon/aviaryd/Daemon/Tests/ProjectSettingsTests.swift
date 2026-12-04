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
        autoRebuild: Bool = true
    ) throws -> Setup {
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
            gateways: NoGateway(), database: database, agentOptions: { _ in agentOptions })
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
        for key in RunSettingKey.savable {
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
