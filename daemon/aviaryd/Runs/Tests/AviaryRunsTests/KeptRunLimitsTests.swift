import AviaryConfig
import AviaryKit
import AviaryStorage
import Foundation
import Testing

@testable import AviaryRuns

/// The settings of a restarted run are never more open than those the
/// run had. The real resolver on files in a temporary home.
@Suite struct KeptRunLimitsTests {
    /// Runs `after` once the files were read, as a person's change during the start does.
    private struct LateResolver: RunConfigResolving {
        let inner: LiveRunConfigResolver
        let after: @Sendable () -> Void

        func resolve(
            _ request: StartRunRequest, projectFolder: String
        ) async throws(AviaryError) -> FrozenRunConfig {
            try await resolve(request, projectFolder: projectFolder, pins: [])
        }

        func resolve(
            _ request: StartRunRequest, projectFolder: String, pins: [KeptRunPin]
        ) async throws(AviaryError) -> FrozenRunConfig {
            defer { after() }
            return try await inner.resolve(request, projectFolder: projectFolder, pins: pins)
        }
    }

    /// The configuration of a run started with `old`, brought back with `new` in the file.
    private func back(
        old: String, new: String, mode: String? = nil, person: [RecordJSON] = [],
        personMode: String? = nil, lastMode: NetworkMode? = nil, late: [RecordJSON] = [],
        _ edit: (inout StartRunRequest) -> Void = { _ in }
    ) async throws -> FrozenRunConfig {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-kept-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appendingPathComponent(ConfigRoot.folderName, isDirectory: true)
        let project = root.appendingPathComponent("projects/work-a1b2c3", isDirectory: true)
        let work = home.appendingPathComponent("work", isDirectory: true)
        for folder in [project, work] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let folder = work.resolvingSymlinksInPath().path
        func write(_ body: String) throws {
            let head = "schema: 1\nkind: Project\nproject:\n  id: work-a1b2c3\n  name: work\n"
            try (head + "  path: \(folder)\n" + body).write(
                to: project.appendingPathComponent(ConfigRoot.fileName), atomically: true,
                encoding: .utf8)
        }
        try "schema: 1\nkind: Global\n".write(
            to: root.appendingPathComponent(ConfigRoot.fileName), atomically: true,
            encoding: .utf8)
        try write(old)
        let loader = ConfigLoader(
            homeDirectory: home.path, fileSystem: LocalConfigFileSystem(),
            physicalMemory: 16 << 30, clock: { Date(timeIntervalSince1970: 0) })
        let resolver = LiveRunConfigResolver(
            snapshot: { loader.load() }, resolver: RunConfigResolver(physicalMemory: 16 << 30),
            memoryLimit: 16 << 30)
        var request = StartRunRequest(
            agentId: "claude-code", projectRoot: folder, workingFolder: folder,
            environment: [:], arguments: [])
        request.keepRunning = true
        var first = request
        edit(&first)
        let was = try await resolver.resolve(first, projectFolder: folder)
        var run = Run(
            id: RunID(generator: ULIDGenerator()), projectId: "work-a1b2c3",
            agentId: "claude-code", state: .interrupted, cwd: folder, argv: ["claude"],
            profile: was.profile, filesystemMode: was.filesystemMode, guestUser: was.guestUser,
            networkMode: was.networkMode, changeApply: was.changeApply,
            effectiveConfig: was.effectiveConfig, configOrigins: was.configOrigins,
            configHash: was.configHash,
            stats: was.failClosed ? nil : .object(["failClosed": .bool(false)]))
        if let mode {
            run.stats = .object([
                "failClosed": .bool(was.failClosed), KeptRunLimits.modeMember: .string(mode),
            ])
        }
        if !person.isEmpty { run.stats = .object([KeptRunLimits.rulesMember: .array(person)]) }
        if let personMode {
            run.stats = .object([KeptRunLimits.networkMember: .string(personMode)])
        }
        try write(new)
        #expect(loader.load().isValid, "\(loader.load().renderedDiagnostics())")
        let w = World()
        var parts = await w.coordinator.parts
        let stored = run
        parts.lastNetworkMode = { id in id == stored.id ? lastMode : nil }
        parts.config = LateResolver(inner: resolver) { [records = w.records] in
            guard !late.isEmpty else { return }
            var row = stored
            row.stats = .object([KeptRunLimits.rulesMember: .array(late)])
            records.seed(row)
        }
        return try await RunCoordinator(parts: parts).keptConfig(
            request, projectFolder: folder, old: run)
    }

    private let strict = """
        run:
          filesystem: {mode: isolated, syncFromMac: false}
          network:
            mode: allowlist
            allow: [{id: a, host: a.example}]
            deny: [bad.example]
          agent:
            skipPermissions: false
            mcp: {allow: [one]}

        """

    /// A run switched away from Allow all while it lived does not come back with it, also when
    /// the person's own flag had asked for it. A run that kept it to the end does.
    @Test(arguments: [
        ("bypassPermissions", true), ("default", false), ("acceptEdits", false), ("plan", false),
        (KeptRunLimits.unknownMode, false),
    ])
    func theLivePermissionModeHolds(_ mode: String, _ skips: Bool) async throws {
        let open = "run: {agent: {skipPermissions: true}}\n"
        let config = try await back(old: open, new: open, mode: mode)
        #expect(config.skipPermissions == skips)
        #expect(config.notices.contains(RunCoordinator.asksNow) == !skips)
        let closed = "run: {agent: {skipPermissions: false}}\n"
        #expect(try await !back(old: closed, new: open, mode: mode).skipPermissions)
    }

    /// Every key opened since then keeps its old value.
    @Test func aProjectOpenedSinceThenDoesNotOpenTheRun() async throws {
        let config = try await back(
            old: strict,
            new: """
                failClosed: false
                run:
                  filesystem: {mode: direct, syncFromMac: true}
                  network:
                    mode: open
                    allow: [{id: a, host: a.example}, {id: b, host: b.example}]
                  agent:
                    skipPermissions: true

                """)
        #expect(config.networkMode == .allowlist && config.filesystemMode == .isolated)
        #expect(!config.skipPermissions && !config.syncFromMac && config.failClosed)
        #expect(config.network.allow?.map(\.id) == ["a"])
        #expect(config.network.deny?.contains("bad.example") == true)
        #expect(config.mcpAllow == ["one"])
        #expect(config.keepRunning)
    }

    /// Negative first: only the rule the person added after the run ended comes with it, and
    /// only as they wrote it.
    @Test func onlyTheHostThePersonAddedComesBack() async throws {
        let person = [RecordJSON.object(["id": .string("b"), "host": .string("b.example")])]
        func file(_ rules: String) -> String {
            "run: {network: {mode: allowlist, allow: [{id: a, host: a.example}, \(rules)]}}\n"
        }
        let old = file("{id: z, host: z.example}")
        let added = try await back(
            old: old, new: file("{id: b, host: b.example}, {id: c, host: c.example}"),
            person: person)
        #expect(Set(added.network.allow?.map(\.id) ?? []) == ["a", "b"])
        let widened = try await back(
            old: old, new: file("{id: b, host: b.example, port: 8443}"),
            person: person)
        #expect(widened.network.allow?.map(\.id) == ["a"])
    }

    /// The person adds a host while the run is already on its way back: the row read before the
    /// start does not have it yet.
    @Test func aHostAddedDuringTheReturnIsTaken() async throws {
        let rule = RecordJSON.object(["id": .string("b"), "host": .string("b.example")])
        func file(_ rules: String) -> String {
            "run: {network: {mode: allowlist, allow: [\(rules)]}}\n"
        }
        for late in [[], [rule]] {
            let config = try await back(
                old: file("{id: a, host: a.example}"),
                new: file("{id: a, host: a.example}, {id: b, host: b.example}"), late: late)
            #expect(config.network.allow?.map(\.id) == (late.isEmpty ? ["a"] : ["a", "b"]))
        }
    }

    /// A rule held back at one return and then added by the person comes with every return after it.
    /// Negative: another rule, or one the person changed since in the file, stays held back.
    @Test func aRuleThePersonAddsAfterItWasHeldBackIsAllowedAtTheNextReturn() async throws {
        func file(_ allow: String, disable: String = "") -> String {
            "run: {network: {mode: allowlist, allow: [\(allow)], disable: [\(disable)]}}\n"
        }
        let person = [RecordJSON.object(["id": .string("r"), "host": .string("r.example")])]
        let rules = "{id: a, host: a.example}, {id: r, host: r.example}, {id: s, host: s.example}"
        // The run before was brought back with r and s held back.
        let before = file(rules, disable: "r, s")
        let next = try await back(old: before, new: file(rules), person: person)
        #expect(next.network.allow?.map(\.id) == ["a", "r"])
        #expect(next.network.disable == ["s"])
        // The return after it: that run had r, so nothing is needed from the person again.
        let after = try await back(old: file(rules, disable: "s"), new: file(rules))
        #expect(after.network.allow?.map(\.id) == ["a", "r"])
        for (rule, noted) in [
            ("{id: r, host: r.example}", []), ("{id: r, host: r.example, port: 8443}", person),
        ] {
            let held = try await back(
                old: file("{id: a, host: a.example}, \(rule)", disable: "r"),
                new: file("{id: a, host: a.example}, \(rule)"), person: noted)
            #expect(held.network.allow?.map(\.id) == ["a"], "\(rule)")
        }
    }

    /// Negative first: a network mode in the file holds only when it is the one the person chose
    /// for this run after it ended. It wins over the run's own flag too.
    @Test func onlyTheNetworkModeThePersonChoseComesBack() async throws {
        func file(_ mode: String) -> String { "run: {network: {mode: \(mode)}}\n" }
        for chosen in [nil, "allowlist"] {
            let config = try await back(
                old: file("allowlist"), new: file("open"), personMode: chosen)
            #expect(config.networkMode == .allowlist, "\(chosen ?? "none")")
        }
        let config = try await back(
            old: file("allowlist"), new: file("open"), personMode: "open")
        #expect(config.networkMode == .open)
        let flag = try await back(old: "", new: file("allowlist"), personMode: "allowlist") {
            $0.networkMode = .blocked
        }
        #expect(flag.networkMode == .allowlist)
    }

    /// Only `agent-mcp` opens ports of the Mac, and it opens fewer hosts than `allowlist` and
    /// `open`: a change between them has no stricter side, so the run does not come back.
    @Test(arguments: [
        ("allowlist", "agent-mcp"), ("open", "agent-mcp"), ("agent-mcp", "allowlist"),
        ("agent-mcp", "open"),
    ])
    func aChangeToOrFromAgentMcpIsRefused(_ old: String, _ new: String) async throws {
        func file(_ mode: String) -> String { "run: {network: {mode: \(mode)}}\n" }
        do {
            let config = try await back(old: file(old), new: file(new))
            Issue.record("came back in mode \(config.networkMode.rawValue)")
        } catch let error as AviaryError {
            #expect(
                error.message.contains("cannot keep the stricter value of run.network.mode"),
                "\(error.message)")
        }
        // The mode the person chose for the run after it ended is still theirs.
        let chosen = try await back(old: file(old), new: file(new), personMode: new)
        #expect(chosen.networkMode.rawValue == new)
    }

    /// Security negative test: the mode the person set while the run lived holds, and a
    /// more open one is not taken.
    @Test(arguments: [
        ("open", NetworkMode.blocked, "open", "blocked"),
        ("open", .allowlist, "open", "allowlist"), ("allowlist", .open, "open", "allowlist"),
        ("allowlist", .open, "allowlist", "allowlist"), ("blocked", .agentMcp, "open", "blocked"),
        ("agent-mcp", .blocked, "agent-mcp", "blocked"), ("open", .open, "open", "open"),
    ])
    func theModeSetWhileTheRunLivedHolds(
        _ old: String, _ last: NetworkMode, _ new: String, _ held: String
    ) async throws {
        func file(_ mode: String) -> String { "run: {network: {mode: \(mode)}}\n" }
        let config = try await back(old: file(old), new: file(new), lastMode: last)
        #expect(config.networkMode.rawValue == held)
        // Also when the start had the mode from a flag.
        let flag = try await back(old: "", new: file(new), lastMode: last) {
            $0.networkMode = NetworkMode(rawValue: old)
        }
        #expect(flag.networkMode.rawValue == held)
        // What the person chose after the end comes last.
        let chosen = try await back(
            old: file(old), new: file(new), personMode: new, lastMode: last)
        #expect(chosen.networkMode.rawValue == new)
    }

    /// Security negative test: two modes with no order leave none to come back with.
    @Test(arguments: [
        ("allowlist", NetworkMode.agentMcp), ("open", .agentMcp), ("agent-mcp", .allowlist),
        ("agent-mcp", .open),
    ])
    func aLiveChangeToOrFromAgentMcpIsRefused(_ old: String, _ last: NetworkMode) async throws {
        func file(_ mode: String) -> String { "run: {network: {mode: \(mode)}}\n" }
        for new in [old, last.rawValue, "blocked"] {
            do {
                let config = try await back(old: file(old), new: file(new), lastMode: last)
                Issue.record("came back in mode \(config.networkMode.rawValue)")
            } catch let error as AviaryError {
                #expect(error.message.contains("run.network.mode"), "\(error.message)")
            }
        }
        let chosen = try await back(
            old: file(old), new: file("open"), personMode: "open", lastMode: last)
        #expect(chosen.networkMode == .open)
    }

    /// Modes in one chain: the stricter of the two holds, whichever side it is on.
    @Test(arguments: [
        ("blocked", "agent-mcp", "blocked"), ("agent-mcp", "blocked", "blocked"),
        ("agent-mcp", "agent-mcp", "agent-mcp"), ("blocked", "allowlist", "blocked"),
        ("open", "allowlist", "allowlist"), ("allowlist", "open", "allowlist"),
    ])
    func theStricterModeOfOneChainHolds(
        _ old: String, _ new: String, _ held: String
    ) async throws {
        func file(_ mode: String) -> String { "run: {network: {mode: \(mode)}}\n" }
        let config = try await back(old: file(old), new: file(new))
        #expect(config.networkMode.rawValue == held)
    }

    /// A stricter file holds, and what says nothing about access follows the file.
    @Test func aProjectClosedSinceThenClosesTheRun() async throws {
        let config = try await back(
            old: strict,
            new: "run:\n  network: {mode: blocked}\n  agent:\n    skipPermissions: false\n"
                + "    model: opus\n    mcp: {allow: []}\n  filesystem: {syncFromMac: false}\n")
        #expect(config.networkMode == .blocked && config.mcpAllow == [])
        #expect(config.network.allow?.isEmpty != false && config.agentModel == "opus")
    }

    /// The person's own flags are in no file, so they are set again.
    @Test func theRunsOwnFlagsHold() async throws {
        let config = try await back(old: "", new: "") {
            $0.networkMode = .blocked
            $0.model = "haiku"
        }
        #expect(config.networkMode == .blocked && config.agentModel == "haiku")
    }

    /// Two values with no order are not decided: the run does not come back.
    @Test func whatCannotBeDecidedIsRefused() async throws {
        for (old, new, key) in [
            ("run:\n  env: {A: \"1\"}\n", "run:\n  env: {A: \"2\"}\n", "run.env"),
            ("", "run:\n  agent:\n    args: [\"--x\"]\n", "run.agent.args"),
        ] {
            do {
                _ = try await back(old: old, new: new)
                Issue.record("\(key) was accepted")
            } catch let error as AviaryError {
                #expect(error.message.contains(key), "\(error.message)")
            }
        }
    }

    @Test func aResolverThatCannotHoldAValueRefuses() async {
        await #expect(throws: AviaryError.self) {
            _ = try await FakeConfig().resolve(
                StartRunRequest(agentId: "a", projectRoot: "/p", workingFolder: "/p"),
                projectFolder: "/p",
                pins: [KeptRunPin(path: ["run", "network", "mode"], value: .string("blocked"))])
        }
    }
}
