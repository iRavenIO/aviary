import AviaryImages
import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// Every Claude Code run gets the `report-mode` hook in its managed
/// settings, for a guest of protocol 8 or later only.
@Suite struct ManagedReportModeTests {
    static let path = ManagedRunSettingsTests.path
    static let capOutput =
        #"{"hooks":{"PostToolUse":[{"matcher":"*","hooks":[{"type":"command","#
        + #""command":"/usr/local/libexec/aviary-guest hook cap-output","timeout":10}]}]}}"#

    private func launch(_ context: AgentDefinition.Context?) -> RunAgentLaunch {
        RunAgentLaunch(
            displayName: "Agent", argv: ["agent"], context: context,
            hooks: ShippedAgents.hooks("claude-code"))
    }

    private func claude(hookSets: [String] = ["aviary-context"]) -> RunAgentLaunch {
        launch(AgentDefinition.Context(hookSets: hookSets, managedSettings: Self.path))
    }

    private func hooks(_ file: RunSystemFile?) throws -> [String: Any] {
        let file = try #require(file)
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(file.data)) as? [String: Any])
        return try #require(object["hooks"] as? [String: Any])
    }

    /// The `report-mode` entries of `event`.
    private func reports(_ hooks: [String: Any], _ event: String) -> Int {
        let groups = hooks[event] as? [[String: Any]] ?? []
        return groups.flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
            .filter { $0["command"] as? String == ManagedRunSettings.reportModeCommand }.count
    }

    private func report(
        _ launch: RunAgentLaunch, hookSet: String? = nil, allow: [String]? = nil,
        data: String = capOutput
    ) -> (file: RunSystemFile?, note: String?) {
        launch.managedSettingsWithReport(
            hookSet: hookSet, allow: allow,
            loadHookSet: { (_: String) throws(AviaryError) -> Data in Data(data.utf8) })
    }

    @Test func aRunWithNoHookSetGetsTheReportHookOnThreeEvents() throws {
        let out = report(claude())
        #expect(out.note == nil)
        let h = try hooks(out.file)
        for event in ["PostToolUse", "Stop", "UserPromptSubmit"] { #expect(reports(h, event) == 1) }
        #expect(out.file?.path == Self.path)
        // The base file, for an older guest, has none.
        let base = try claude().managedSettingsStart(
            hookSet: nil, allow: nil,
            loadHookSet: { (_: String) throws(AviaryError) -> Data in Data() })
        #expect(
            base.map { String(decoding: $0.data, as: UTF8.self) }
                == #"{"permissions":{"disableAutoMode":"disable"}}"# + "\n")
    }

    @Test func aHookSetKeepsItsHooksAndGetsTheReportHook() throws {
        let h = try hooks(report(claude(), hookSet: "aviary-context").file)
        let post = try #require(h["PostToolUse"] as? [[String: Any]])
        #expect(post.count == 2)
        #expect(reports(h, "PostToolUse") == 1 && reports(h, "UserPromptSubmit") == 1)
        #expect(reports(h, "Stop") == 1)
        let text = String(
            decoding: try #require(report(claude(), hookSet: "aviary-context").file).data,
            as: UTF8.self)
        #expect(text.contains("hook cap-output"))
    }

    /// No duplicate entry when the hook set already has the hook.
    @Test func aHookSetThatHasTheHookGetsNoSecond() throws {
        let set =
            #"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":""#
            + ManagedRunSettings.reportModeCommand + #"","timeout":5}]}]}}"#
        let h = try hooks(report(claude(), hookSet: "aviary-context", data: set).file)
        #expect(reports(h, "Stop") == 1)
        #expect((h["Stop"] as? [Any])?.count == 1)
        #expect(reports(h, "PostToolUse") == 1 && reports(h, "UserPromptSubmit") == 1)
    }

    /// Codex, or any agent whose definition names no managed settings file, gets nothing.
    @Test func anAgentWithNoManagedSettingsGetsNothing() {
        let codex = launch(AgentDefinition.Context(mcpArgs: ["--x"]))
        let out = report(codex)
        #expect(out.file == nil && out.note == nil)
        let none = report(launch(nil))
        #expect(none.file == nil && none.note == nil)
    }

    /// Over the 6 KiB limit the report hook is left out with a note; the start is not refused.
    @Test func overTheLimitTheHookIsLeftOutWithANote() throws {
        // An allowlist that fits without the hook and not with it.
        var names: [String] = []
        var fits: [String] = []
        while true {
            names.append("server-\(names.count)-" + String(repeating: "x", count: 20))
            guard
                (try? ManagedRunSettings.render(path: Self.path, allow: names, hookSet: nil))
                    != nil
            else { break }
            fits = names
            if report(claude(), allow: fits).file == nil { break }
        }
        let base = try ManagedRunSettings.render(path: Self.path, allow: fits, hookSet: nil)
        #expect(base != nil)
        let out = report(claude(), allow: fits)
        #expect(out.file == nil)
        #expect(out.note == ManagedRunSettings.reportModeTooLongNote)
    }

    @Test func theHookObjectIsMergedNotReplaced() throws {
        let merged = try #require(ManagedRunSettings.addingReportMode(to: nil))
        let again = try #require(ManagedRunSettings.addingReportMode(to: merged))
        #expect(merged == again)
        // A shape the hook set may not have is left to `render`, which refuses it.
        #expect(ManagedRunSettings.addingReportMode(to: Data("[1]".utf8)) == nil)
        #expect(ManagedRunSettings.addingReportMode(to: Data(#"{"hooks":3}"#.utf8)) == nil)
    }

    // MARK: The run start

    private func configure(protocolNumber: Int, config: FrozenRunConfig) async throws -> String? {
        let w = World(
            context: ManagedRunSettingsTests.context, mcpFolder: "/nonexistent-aviary-test",
            hookSets: ["aviary-context": Data(Self.capOutput.utf8)])
        w.config.set(config)
        w.vms.onStart.withLock { slot in
            slot = { channels in channels.helloProtocol.withLock { $0 = protocolNumber } }
        }
        _ = try await w.startRunning()
        defer { w.agentExits() }
        let sent = try #require(w.vms.firstChannels).sent
        for message in sent {
            if case .configureRun(let run) = message {
                return run.systemFiles.first.map { String(decoding: $0.data, as: UTF8.self) }
            }
        }
        Issue.record("expected configureRun")
        return nil
    }

    /// Security negative test: a guest of protocol 6 or 7 has no
    /// `report-mode` command (it exits 2, and a prompt hook that exits 2 blocks every prompt),
    /// so it never gets the hook, with or without a hook set. A guest of protocol 8 gets it.
    @Test func onlyAProtocol8GuestGetsTheHook() async throws {
        for config in [
            FrozenRunConfig(configHash: "h"),
            FrozenRunConfig(configHash: "h", agentHookSet: "aviary-context"),
        ] {
            for number in [6, 7] {
                let text = try #require(try await configure(protocolNumber: number, config: config))
                #expect(!text.contains("report-mode"), "protocol \(number)")
            }
            let text = try #require(try await configure(protocolNumber: 8, config: config))
            #expect(text.contains(ManagedRunSettings.reportModeCommand))
            #expect(text.contains("\"Stop\"") && text.contains("\"UserPromptSubmit\""))
            #expect(text.contains("cap-output") == (config.agentHookSet != nil))
        }
    }
}
