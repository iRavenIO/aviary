import AviaryConfig
import AviaryImages
import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// `run.context.sift` in the run's managed settings, and the guest it needs.
@Suite struct ManagedSiftTests {
    typealias Level = ConfigRun.Context.Sift

    static let path = "/etc/claude-code/managed-settings.d/50-aviary-run.json"
    /// The bytes of `apps/Aviary/Resources/hook-sets/claude-code/aviary-context.json`.
    static let hookSet =
        #"{"hooks":{"PostToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"#
        + #""/usr/local/libexec/aviary-guest hook cap-output","timeout":10}]}]}}"# + "\n"

    // What the renderer wrote before this change (taken from it, not from the new code).
    private static func hook(_ command: String, _ timeout: Int) -> String {
        #"{"command":"/usr/local/libexec/aviary-guest hook "# + command
            + #"","timeout":"# + String(timeout) + #","type":"command"}"#
    }
    private static let cap = hook("cap-output", 10)
    private static let report = hook("report-mode", 5)
    private static let ends =
        #""Stop":[{"hooks":["# + report + #"]}],"UserPromptSubmit":[{"hooks":["# + report
        + #"]}]"#
    static let todayNoSetBase = #"{"permissions":{"disableAutoMode":"disable"}}"# + "\n"
    static let todayNoSetReport =
        #"{"hooks":{"PostToolUse":[{"hooks":["# + report + #"],"matcher":"*"}],"# + ends
        + #"},"permissions":{"disableAutoMode":"disable"}}"# + "\n"
    static let todaySetBase =
        #"{"hooks":{"PostToolUse":[{"hooks":["# + cap
        + #"],"matcher":"*"}]},"permissions":{"disableAutoMode":"disable"}}"#
        + "\n"
    static let todaySetReport =
        #"{"hooks":{"PostToolUse":[{"hooks":["# + cap + #"],"matcher":"*"},{"hooks":["#
        + report + #"],"matcher":"*"}],"# + ends
        + #"},"permissions":{"disableAutoMode":"disable"}}"#
        + "\n"

    static func context(_ attach: AgentDefinition.Context.SiftAttach?) -> AgentDefinition.Context {
        AgentDefinition.Context(
            hookSets: ["aviary-context"], managedSettings: path, sift: attach)
    }

    private func launch(_ attach: AgentDefinition.Context.SiftAttach? = .post) -> RunAgentLaunch {
        RunAgentLaunch(
            displayName: "Claude Code", argv: ["claude"], resumeArgs: [], continueArgs: [],
            context: Self.context(attach), hooks: ShippedAgents.hooks("claude-code"))
    }

    private func text(_ file: RunSystemFile?) -> String? {
        file.map { String(decoding: $0.data, as: UTF8.self) }
    }

    /// The three files of a run start: for an old guest, for protocol 8, for protocol 15.
    private func files(
        _ hookSet: String?, _ sift: Level?, attach: AgentDefinition.Context.SiftAttach? = .post
    ) throws -> (base: String?, report: String?, sift: String?) {
        let load: (String) throws(AviaryError) -> Data = { _ in Data(Self.hookSet.utf8) }
        let agent = launch(attach)
        let base = try agent.managedSettingsStart(
            hookSet: hookSet, allow: nil, sift: sift, loadHookSet: load)
        let report = agent.managedSettingsWithReport(
            hookSet: hookSet, allow: nil, sift: sift, loadHookSet: load)
        let sifted = agent.managedSettingsWithSift(
            hookSet: hookSet, allow: nil, sift: sift, loadHookSet: load)
        #expect(report.note == nil && sifted.note == nil)
        return (text(base), text(report.file), text(sifted.file))
    }

    @Test func absentOffAndTheHookSetAloneAreByteForByteAsBefore() throws {
        for sift in [Level?.none, .off] {
            let out = try files(nil, sift)
            #expect(out.base == Self.todayNoSetBase)
            #expect(out.report == Self.todayNoSetReport)
            #expect(out.sift == nil)
        }
        let set = try files("aviary-context", nil)
        #expect(set.base == Self.todaySetBase)
        #expect(set.report == Self.todaySetReport)
        #expect(set.sift == nil)
    }

    @Test func offWinsOverTheHookSet() throws {
        let out = try files("aviary-context", .off)
        #expect(out.base == Self.todayNoSetBase)
        #expect(out.report == Self.todayNoSetReport)
        #expect(out.sift == nil)
    }

    @Test func capAndSmartRenderOneHookWithTheirLevel() throws {
        for level in [Level.cap, .smart] {
            for hookSet in [String?.none, "aviary-context"] {
                let out = try files(hookSet, level)
                let sifted = try #require(out.sift)
                let command = "aviary-guest hook sift --level \(level.rawValue)\""
                #expect(sifted.components(separatedBy: "hook sift").count == 2)
                #expect(sifted.contains(command))
                // With the hook set, `cap-output` stays for the `Agent` tool only.
                let agentOnly =
                    #"{"hooks":[{"command":"/usr/local/libexec/aviary-guest hook cap-output","timeout":10,"type":"command"}],"matcher":"Agent"}"#
                #expect(
                    sifted.components(separatedBy: "cap-output").count == (hookSet == nil ? 1 : 2))
                #expect(sifted.contains(agentOnly) == (hookSet != nil))
                #expect(sifted.contains(Self.hook("sift --level \(level.rawValue)", 10)))
                #expect(sifted.contains("report-mode"))
                // An older guest gets no `sift` hook; its files are those of today.
                let set = hookSet != nil
                #expect(out.base == (set ? Self.todaySetBase : Self.todayNoSetBase))
                #expect(out.report == (set ? Self.todaySetReport : Self.todayNoSetReport))
            }
        }
    }

    @Test func anAgentThatIsNotPostGetsNoSiftHook() throws {
        for attach in [AgentDefinition.Context.SiftAttach?.none, .wrap] {
            for sift in [Level.off, .cap, .smart] {
                let out = try files("aviary-context", sift, attach: attach)
                #expect(out.base == Self.todaySetBase)
                #expect(out.report == Self.todaySetReport)
                #expect(out.sift == nil)
            }
        }
    }

    @Test func theHookIsAddedOnce() throws {
        let once = try #require(
            ManagedRunSettings.applyingSift(.smart, to: Data(Self.hookSet.utf8)))
        #expect(ManagedRunSettings.applyingSift(.smart, to: once) == once)
    }

    // MARK: The run start

    private func configured(
        protocolNumber: Int, config: FrozenRunConfig
    ) async throws -> (settings: String, notes: [String]) {
        let w = World(
            context: Self.context(.post), mcpFolder: "/nonexistent-aviary-test",
            hookSets: ["aviary-context": Data(Self.hookSet.utf8)])
        w.config.set(config)
        w.vms.onStart.withLock { slot in
            slot = { channels in channels.helloProtocol.withLock { $0 = protocolNumber } }
        }
        let launched = try await w.startRunning()
        defer { w.agentExits() }
        let notes = await w.coordinator.notes(for: launched.runId)
        let sent = try #require(w.vms.firstChannels).sent
        for message in sent {
            if case .configureRun(let run) = message {
                let data = run.systemFiles.first?.data ?? []
                return (String(decoding: data, as: UTF8.self), notes)
            }
        }
        Issue.record("expected configureRun")
        return ("", notes)
    }

    /// An older guest has no `hook sift`: no hook and one note. Protocol 15 gets the hook.
    @Test func onlyAProtocol15GuestGetsTheHook() async throws {
        #expect(GuestProtocol.firstSiftProtocol == 15)
        var config = FrozenRunConfig(configHash: "h")
        config.contextSift = .smart
        let old = try await configured(protocolNumber: 14, config: config)
        #expect(!old.settings.contains("hook sift"))
        #expect(old.notes.contains(ManagedRunSettings.noSiftNote))
        let new = try await configured(protocolNumber: 15, config: config)
        #expect(new.settings.contains("hook sift --level smart"))
        #expect(!new.notes.contains(ManagedRunSettings.noSiftNote))
        let off = try await configured(
            protocolNumber: 14, config: FrozenRunConfig(configHash: "h"))
        #expect(!off.notes.contains(ManagedRunSettings.noSiftNote))
    }

    // MARK: Codex (`wrap`)

    private func codex(
        _ sift: Level?, skip: Bool = true, number: Int = 15, own: Bool = true,
        attach: AgentDefinition.Context.SiftAttach? = .wrap
    ) -> (file: RunSystemFile?, note: String?) {
        RunAgentLaunch(
            displayName: "Codex", argv: ["codex"], resumeArgs: [], continueArgs: [],
            context: AgentDefinition.Context(sift: attach), hooks: ShippedAgents.hooks("codex")
        ).wrapSift(sift, skipPermissions: skip, guestProtocol: number, ownImage: own)
    }

    @Test func codexGetsTheHookOnlyWhenEveryConditionHolds() throws {
        let file = try #require(codex(.smart).file)
        #expect(file.path == "/etc/codex/hooks.json" && file.mode == "0644")
        #expect(
            String(decoding: file.data, as: UTF8.self)
                == #"{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","#
                + #""command":"/usr/local/libexec/aviary-guest hook sift-rewrite","#
                + #""timeout":10}]}]}}"# + "\n")
        for (out, note) in [
            (codex(.cap), WrapSiftSettings.capNote("Codex")),
            (codex(.smart, skip: false), WrapSiftSettings.asksNote("Codex")),
            (codex(.smart, number: 14), WrapSiftSettings.oldImageNote("Codex")),
            (
                codex(.smart, own: false),
                WrapSiftSettings.otherImageNote("Codex", path: "/etc/codex/hooks.json")
            ),
        ] {
            #expect(out.file == nil)
            #expect(out.note == note)
        }
        for out in [
            codex(nil), codex(.off), codex(.smart, attach: nil), codex(.smart, attach: .post),
        ] {
            #expect(out.file == nil && out.note == nil)
        }
    }

    /// Absent and `off` send what was sent before: no system file.
    @Test func aCodexRunSendsTheFileOnlyWhenItSkipsPermissions() async throws {
        // The guide names whether tool calls ask first, so each value of
        // `skip` has its own files of today.
        var today: [Bool: [RunSystemFile]] = [:]
        for (sift, skip, sent) in [
            (Level?.none, true, false), (.none, false, false), (.off, true, false),
            (.cap, true, false), (.smart, false, false), (.smart, true, true),
        ] {
            let w = World(
                mcpFolder: "/nonexistent-aviary-test",
                agents: FakeAgents(
                    context: AgentDefinition.Context(sift: .wrap), definitionId: "codex",
                    displayName: "Codex"))
            var config = FrozenRunConfig(skipPermissions: skip, configHash: "h")
            config.contextSift = sift
            w.images.decide(.boot(RunMemoryCopyTests.baseImage, warning: nil))
            w.config.set(config)
            w.vms.onStart.withLock { slot in
                slot = { channels in channels.helloProtocol.withLock { $0 = 15 } }
            }
            let launched = try await w.startRunning()
            defer { w.agentExits() }
            let notes = await w.coordinator.notes(for: launched.runId)
            let files = try #require(w.vms.firstChannels).sent.compactMap {
                message -> [RunSystemFile]? in
                if case .configureRun(let run) = message { return run.systemFiles }
                return nil
            }.first
            // The other files (the guide of the run) are those of a run without the setting.
            let all = try #require(files)
            #expect(all.contains { $0.path == "/etc/codex/hooks.json" } == sent)
            let others = all.filter { $0.path != "/etc/codex/hooks.json" }
            if sift == nil { today[skip] = others }
            #expect(others == today[skip])
            let noted = notes.contains { $0.hasPrefix("Output sifting is off for Codex") }
            #expect(noted == (sift == .cap || (sift == .smart && !skip)))
        }
    }

    // MARK: The guide's promises

    /// The guide and the skill promise saved output only when the guest saves it (hook set,
    /// protocol 16, no Sift in the run) and a read gate only when the guest has one.
    @Test(arguments: [Level?.none, .off, .cap, .smart], [nil, 6, 15, 16] as [Int?])
    func theGuideNamesOnlyTheHooksTheRunHas(sift: Level?, proto: Int?) {
        var config = FrozenRunConfig(configHash: "h", agentHookSet: "aviary-context")
        config.contextSift = sift
        let session = RunSession(
            id: RunID(generator: ULIDGenerator()),
            request: StartRunRequest(
                agentId: "claude-code", projectRoot: "/p", workingFolder: "/p", environment: [:],
                arguments: []),
            project: ProjectRecordSnapshot(id: "p", path: "/p", name: "p"), config: config,
            launch: launch(), workingFolder: "/p", phase: .running, progress: { _ in })
        let facts = RunCoordinator.guideFacts(session, guestProtocol: proto, hasSubagents: true)
        let lean = (proto ?? 0) >= 16
        #expect(facts.hasReadGate == lean)
        #expect(facts.savesOutput == (lean && sift == nil))
        let text = AgentGuide.text(facts)
        #expect(text.contains("(`cmd > file 2>&1`), then grep it.") == facts.savesOutput)
        #expect(text.contains("A whole-file read of a long file is refused") == lean)
        let skill = SubagentFiles.skillText(saves: facts.savesOutput, gate: facts.hasReadGate)
        #expect(skill.contains("saved to a file") == facts.savesOutput)
        #expect(skill.contains("Only `reader` may read a long file whole") == lean)
        var none = config
        none.agentHookSet = nil
        let plain = RunSession(
            id: session.id, request: session.request, project: session.project, config: none,
            launch: launch(), workingFolder: "/p", phase: .running, progress: { _ in })
        let without = RunCoordinator.guideFacts(plain, guestProtocol: proto, hasSubagents: true)
        #expect(!without.savesOutput && !without.hasReadGate)
    }

    /// The gateway folds only `anthropic-messages`, so a Codex run is not asked for summaries.
    @Test func onlyAnAgentTheGatewayFoldsIsToldTheFoldMode() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { root.deleteLastPathComponent() }
        for (agent, expected) in [("claude-code", "model"), ("codex", "off")] {
            let definition = try AgentDefinition.load(
                contentsOf: root.appendingPathComponent(
                    "apps/Aviary/Resources/agents/\(agent).json"))
            var config = FrozenRunConfig(configHash: "h")
            config.agentFold = "model"
            let session = RunSession(
                id: RunID(generator: ULIDGenerator()),
                request: StartRunRequest(
                    agentId: agent, projectRoot: "/p", workingFolder: "/p", environment: [:],
                    arguments: []),
                project: ProjectRecordSnapshot(id: "p", path: "/p", name: "p"), config: config,
                launch: RunAgentLaunch(
                    displayName: agent, argv: [agent], resumeArgs: [], continueArgs: [],
                    context: definition.context, decoder: definition.decoder),
                workingFolder: "/p", phase: .running, progress: { _ in })
            #expect(RunCoordinator.guideFacts(session).foldMode == expected, "\(agent)")
        }
    }

    // MARK: The resolved config

    /// The built-in `off` is not a choice; a file's `off` is one.
    @Test func onlyAValueAFileSetReachesTheRun() async throws {
        for (line, expected) in [
            ("", Level?.none), ("run:\n  context:\n    sift: off\n", .off),
            ("run:\n  context:\n    sift: smart\n", .smart),
        ] {
            let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(
                "aviary-sift-\(UUID().uuidString)", isDirectory: true)
            let root = home.appendingPathComponent(ConfigRoot.folderName, isDirectory: true)
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: home) }
            let work = home.appendingPathComponent("work", isDirectory: true)
            let project = root.appendingPathComponent("projects/work-a1b2c3", isDirectory: true)
            for url in [work, project] {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            }
            let folder = work.resolvingSymlinksInPath().path
            try
                ("schema: 1\nkind: Project\nproject:\n  id: work-a1b2c3\n  name: work\n"
                + "  path: \(folder)\n").write(
                    to: project.appendingPathComponent(ConfigRoot.fileName), atomically: true,
                    encoding: .utf8)
            try ("schema: 1\nkind: Global\n" + line).write(
                to: root.appendingPathComponent(ConfigRoot.fileName), atomically: true,
                encoding: .utf8)
            let loader = ConfigLoader(
                homeDirectory: home.path, fileSystem: LocalConfigFileSystem(),
                physicalMemory: 16 << 30, clock: { Date(timeIntervalSince1970: 0) })
            let resolver = LiveRunConfigResolver(
                snapshot: { loader.load() },
                resolver: RunConfigResolver(physicalMemory: 16 << 30), memoryLimit: 16 << 30)
            let request = StartRunRequest(
                agentId: "claude-code", projectRoot: folder, workingFolder: folder,
                environment: [:], arguments: [])
            let frozen = try await resolver.resolve(request, projectFolder: folder)
            #expect(frozen.contextSift == expected, "\(line)")
        }
    }
}
