import AviaryConfig
import AviaryImages
import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// Amendment C46: `run.agent.mcp.allow` reaches the agent as the definition's `mcpArgs` and a
/// file of the agent's home, read from the project's `.mcp.json` by the real reader.
@Suite struct RunMcpAllowTests {
    static let mcpArgs = ["--strict-mcp-config", "--mcp-config={file}"]
    static let context = AgentDefinition.Context(
        sizeArgs: ["--autocompact", "{size}"], sizeRange: 150_000...900_000, mcpArgs: mcpArgs)
    static let withoutMcp = AgentDefinition.Context(
        sizeArgs: ["--autocompact", "{size}"], sizeRange: 150_000...900_000)
    static let passed = ["--strict-mcp-config", "--mcp-config=/home/agent/.aviary/mcp.json"]

    /// A world whose `.mcp.json` lies in a temporary folder that the world removes.
    private func world(
        _ context: AgentDefinition.Context? = Self.context, file: String? = nil
    ) throws -> World {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-mcp-run-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let file {
            try Data(file.utf8).write(to: folder.appendingPathComponent(".mcp.json"))
        }
        let w = World(
            modelOptions: RunAgentModelTests.options, context: context, mcpFolder: folder.path)
        cleanups.append(folder)
        return w
    }

    private let cleanups = Cleanups()

    final class Cleanups: @unchecked Sendable {
        var folders: [URL] = []
        func append(_ url: URL) { folders.append(url) }
        deinit { for url in folders { try? FileManager.default.removeItem(at: url) } }
    }

    private func configure(_ w: World) throws -> ConfigureRun {
        let channels = try #require(w.vms.firstChannels)
        guard case .configureRun(let configure)? = channels.sent.first else {
            Issue.record("expected configureRun")
            throw AviaryError(.internal, message: "no configureRun")
        }
        return configure
    }

    private func expectRefused(
        _ w: World, code: AviaryError.Code, request: StartRunRequest? = nil, naming: String? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        do {
            _ = try await w.coordinator.start(request ?? w.request()) { _ in }
            Issue.record("the run started", sourceLocation: sourceLocation)
            w.agentExits()
        } catch let error as AviaryError {
            #expect(error.code == code, sourceLocation: sourceLocation)
            if let naming {
                #expect(
                    error.message.contains(naming), "\(error.message)",
                    sourceLocation: sourceLocation)
            }
        } catch {
            Issue.record("unexpected \(error)", sourceLocation: sourceLocation)
        }
        #expect(w.records.runs.isEmpty, sourceLocation: sourceLocation)
        #expect(w.vms.firstChannels == nil, sourceLocation: sourceLocation)
    }

    static let source = #"{"mcpServers":{"github":{"command":"gh-mcp"},"other":{"m":"LEAK"}}}"#

    /// The argv order: the agent's own, the model, the context size, the MCP arguments, then
    /// the configuration's arguments and the person's. The home file is the filtered file.
    @Test func aListAddsTheArgumentsAfterTheContextSizeAndSendsTheFile() async throws {
        let w = try world(file: Self.source)
        w.config.set(
            FrozenRunConfig(
                agentArguments: ["--verbose"], configHash: "h", agentModel: "opus",
                contextSize: "250000", mcpAllow: ["github"]))
        _ = try await w.startRunning()
        let configure = try configure(w)
        #expect(
            configure.argv == [
                "claude", "--model", "opus", "--autocompact", "250000",
            ] + Self.passed + ["--verbose", "--version"])
        #expect(
            configure.homeFiles == [
                RunHomeFile(
                    path: ".aviary/mcp.json", mode: "0644",
                    data: Array(#"{"mcpServers":{"github":{"command":"gh-mcp"}}}"#.utf8) + [0x0A])
            ])
        // The path in the argv is the home file's path in the guest user's home.
        #expect(
            "--mcp-config=" + configure.guestUser.home + "/" + configure.homeFiles[0].path
                == Self.passed[1])
        w.agentExits()
    }

    @Test func anEmptyListSendsAFileWithNoServer() async throws {
        let w = try world(file: Self.source)
        w.config.set(FrozenRunConfig(configHash: "h", mcpAllow: []))
        let started = try await w.startRunning()
        let configure = try configure(w)
        #expect(configure.argv == ["claude"] + Self.passed + ["--version"])
        #expect(configure.homeFiles.map(\.data) == [Array("{\"mcpServers\":{}}\n".utf8)])
        #expect(started.warnings.isEmpty)
        w.agentExits()
    }

    /// Not set: the same argv and no home file as an agent without `mcpArgs`, and the
    /// person's own MCP switches pass unchanged.
    @Test func notSetChangesNothing() async throws {
        for arguments in [["--version"], ["--mcp-config", "x.json", "--strict-mcp-config=x"]] {
            var argvs: [[String]] = []
            for context in [Self.context, Self.withoutMcp] {
                let w = try world(context, file: Self.source)
                w.config.set(FrozenRunConfig(configHash: "h", agentModel: "opus"))
                let request = w.request(arguments: arguments)
                let started = try await w.coordinator.start(request) { _ in }
                let configure = try configure(w)
                #expect(configure.homeFiles.isEmpty)
                #expect(started.warnings.isEmpty)
                argvs.append(configure.argv)
                w.agentExits()
            }
            #expect(argvs[0] == argvs[1])
            #expect(argvs[0] == ["claude", "--model", "opus"] + arguments)
        }
    }

    /// Security negative test: with a list set, the person's own arguments may not hold a
    /// switch of `mcpArgs`, in either form, from the request or from `run.agent.args`.
    @Test func thePersonsOwnMcpSwitchesAreRefusedWithAList() async throws {
        let cases: [([String], [String], String)] = [
            ([], ["--mcp-config", "x.json"], "--mcp-config"),
            ([], ["--strict-mcp-config=x"], "--strict-mcp-config"),
            ([], ["--strict-mcp-config"], "--strict-mcp-config"),
            ([], ["--mcp-config=/tmp/a.json"], "--mcp-config"),
            (["--mcp-config", "y"], ["--version"], "--mcp-config"),
            (["--strict-mcp-config"], [], "--strict-mcp-config"),
        ]
        for (configArgs, requestArgs, name) in cases {
            for allow in [["github"], []] {
                let w = try world(file: Self.source)
                w.config.set(
                    FrozenRunConfig(agentArguments: configArgs, configHash: "h", mcpAllow: allow))
                await expectRefused(
                    w, code: .invalidState, request: w.request(arguments: requestArgs),
                    naming: name)
            }
        }
        // A similar but different switch is not refused.
        let w = try world(file: Self.source)
        w.config.set(FrozenRunConfig(configHash: "h", mcpAllow: ["github"]))
        _ = try await w.coordinator.start(w.request(arguments: ["--mcp-configs", "--mcp"])) { _ in }
        #expect(try configure(w).argv == ["claude"] + Self.passed + ["--mcp-configs", "--mcp"])
        w.agentExits()
    }

    /// Security negative test (review N5): an agent without `mcpArgs` cannot limit its MCP
    /// servers, so a list set, also an empty one, refuses the start and creates no run.
    @Test func anAgentWithoutMcpArgsRefusesTheStart() async throws {
        for context in [nil, Self.withoutMcp] {
            for allow in [["github"], []] {
                let w = try world(context, file: Self.source)
                w.config.set(FrozenRunConfig(configHash: "h", mcpAllow: allow))
                await expectRefused(
                    w, code: .invalidState, request: w.request(arguments: ["--version"]),
                    naming: "cannot limit its MCP servers")
            }
        }
    }

    /// Security negative test (review N4): with the `=` form in `mcpArgs`, the person's
    /// `--mcp-config` is still refused in both its forms.
    @Test func bothFormsOfThePersonsMcpConfigAreRefusedWithTheEqualsForm() async throws {
        for arguments in [["--mcp-config=x"], ["--mcp-config", "x"]] {
            let w = try world(file: Self.source)
            w.config.set(FrozenRunConfig(configHash: "h", mcpAllow: ["github"]))
            await expectRefused(
                w, code: .invalidState, request: w.request(arguments: arguments),
                naming: "--mcp-config")
        }
    }

    /// A name the project does not define, and a project file that is a link: the run starts,
    /// with a note, and the file has only what was found.
    @Test func missingNamesAndABadFileGiveNotes() async throws {
        let w = try world(file: Self.source)
        w.config.set(FrozenRunConfig(configHash: "h", mcpAllow: ["github", "jira"]))
        let started = try await w.startRunning()
        #expect(started.warnings.count == 1 && started.warnings[0].contains("left out: jira."))
        #expect(
            try configure(w).homeFiles.map(\.data) == [
                Array(#"{"mcpServers":{"github":{"command":"gh-mcp"}}}"#.utf8) + [0x0A]
            ])
        w.agentExits()

        let linked = try world()
        let folder = try #require(cleanups.folders.last)
        let target = folder.appendingPathComponent("real.json")
        try Data(Self.source.utf8).write(to: target)
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent(".mcp.json"), withDestinationURL: target)
        linked.config.set(FrozenRunConfig(configHash: "h", mcpAllow: ["github"]))
        let second = try await linked.startRunning()
        #expect(second.warnings.count == 1 && second.warnings[0].contains("is a link"))
        #expect(
            try configure(linked).homeFiles.map(\.data) == [Array("{\"mcpServers\":{}}\n".utf8)])
        linked.agentExits()
    }

    /// Security negative test: a project file over the bound refuses the start before a run.
    @Test func aTooLargeProjectFileIsRefusedBeforeTheVM() async throws {
        let w = try world(
            file: String(repeating: " ", count: McpConfig.maxProjectFileBytes + 1))
        w.config.set(FrozenRunConfig(configHash: "h", mcpAllow: ["github"]))
        await expectRefused(w, code: .invalidState, naming: ".mcp.json is larger")
    }

    /// Security negative test: a list that did not pass the configuration (too many names, a
    /// bad name) is refused before the VM, without quoting it.
    @Test func aBadFrozenListIsRefused() async throws {
        let many = (0...McpChecks.maxCount).map { "s\($0)" }
        for allow in [many, ["../x"], ["a b"], ["a\nb"], [""]] {
            let w = try world(file: Self.source)
            w.config.set(FrozenRunConfig(configHash: "h", mcpAllow: allow))
            await expectRefused(w, code: .configInvalid)
        }
    }

    /// Security negative test: a definition built without the parser with an unsafe
    /// `mcpArgs` is refused at launch.
    @Test func anUnsafeMcpArgsEntryIsRefusedAtLaunch() async throws {
        for args in [
            ["--mcp-config", "{file}", "$(x)"], ["{file}", "{file}"], ["--mcp-config"],
            ["--settings=/x", "{file}"], ["-x", "{file}"], ["--mcp-config", "{size}"],
        ] {
            let w = try world(.init(mcpArgs: args), file: Self.source)
            w.config.set(FrozenRunConfig(configHash: "h", mcpAllow: ["github"]))
            await expectRefused(w, code: .internal)
        }
    }

    // MARK: The fold (live resolver)

    /// The list as the real loader and resolver fold it with the request's overrides
    /// (`LiveRunConfigResolver.overrides`), with an empty home.
    private func resolve(_ allow: [String]?) throws -> [String]? {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-mcp-home-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let loader = ConfigLoader(
            homeDirectory: home.path, fileSystem: LocalConfigFileSystem(),
            physicalMemory: 16 << 30, clock: { Date(timeIntervalSince1970: 0) })
        var request = StartRunRequest(
            agentId: "claude-code", projectRoot: home.path, workingFolder: home.path,
            environment: [:], arguments: [])
        request.mcpAllow = allow
        let resolved = try RunConfigResolver(physicalMemory: 16 << 30).resolve(
            loader.load(), projectFolder: nil,
            runOverrides: LiveRunConfigResolver.overrides(request))
        return resolved.config.run.agent?.mcp?.allow
    }

    @Test func theRunLevelListReachesTheFrozenConfig() async throws {
        #expect(try resolve(nil) == nil)
        #expect(try resolve([]) == [])
        #expect(try resolve(["github", "jira"]) == ["github", "jira"])
    }

    /// Security negative test: 33 names, or a bad name, from the request are refused by the
    /// configuration before any run part sees them.
    @Test func aBadRunLevelListIsRefusedByTheConfig() async throws {
        for allow in [(0...McpChecks.maxCount).map { "s\($0)" }, ["../x"], ["a\u{7}"]] {
            do {
                _ = try resolve(allow)
                Issue.record("accepted \(allow.count) names")
            } catch let error as AviaryError {
                #expect(error.code == .configInvalid)
            }
        }
    }
}
