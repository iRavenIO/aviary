import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// Amendment C74: the guide Claude Code gets at start and the subagent model with Auto.
@Suite struct AgentGuideTests {
    static let managedPath = "/etc/claude-code/managed-settings.d/50-aviary-run.json"

    /// Amendment C77: every Claude Code run gets the habits, with or without Auto.
    @Test func onlyClaudeCodeGetsTheGuideAndEveryRunGetsTheHabits() {
        #expect(AgentGuide.text(agentId: "codex", auto: true) == nil)
        let plain = AgentGuide.text(agentId: "claude-code", auto: false) ?? ""
        #expect(plain.hasPrefix(AgentGuide.sandboxNote))
        #expect(plain.contains(AgentGuide.autoHabits))
        let auto = AgentGuide.text(agentId: "claude-code", auto: true) ?? ""
        #expect(auto.hasPrefix(AgentGuide.sandboxNote))
        #expect(auto.contains(AgentGuide.autoHabits))
        // Short enough to cost little and to leave room for a notebook copy.
        #expect(auto.utf8.count < 1_600)
    }

    /// Owner's request, 7 December 2026: a Claude Code run sends no side requests.
    @Test func theQuietSwitchesStopTheSideRequests() {
        #expect(AgentGuide.quietEnvironment["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] == "1")
        #expect(
            AgentGuide.quietEnvironment["CLAUDE_CODE_DISABLE_OFFICIAL_MARKETPLACE_AUTOINSTALL"]
                == "1")
        // No switch may turn off work the person asked for.
        #expect(AgentGuide.quietEnvironment.count == 2)
    }

    @Test func theSubagentModelIsOneStepSmaller() {
        #expect(AgentGuide.subagentModel(for: "fable") == "opus")
        #expect(AgentGuide.subagentModel(for: "claude-opus-5-5") == "sonnet")
        #expect(AgentGuide.subagentModel(for: "Sonnet") == "haiku")
        #expect(AgentGuide.subagentModel(for: "haiku") == "haiku")
        #expect(AgentGuide.subagentModel(for: "gpt-5") == nil)
        #expect(AgentGuide.subagentModel(for: nil) == nil)
    }

    /// The guide goes only to Claude Code on Aviary's own image with system files, and never
    /// past the guest's bound.
    @Test func theGuideKeepsToItsPlace() {
        let guide = AgentGuide.sandboxNote
        func files(
            _ agent: String, systemFiles: Bool = true, ownImage: Bool = true,
            managed: RunSystemFile? = nil
        ) -> [RunSystemFile] {
            RunMemoryCopy.files(
                agentId: agent, notebook: nil, managed: managed, systemFiles: systemFiles,
                ownImage: ownImage, guide: guide
            ).system
        }
        #expect(files("claude-code").map(\.path) == [RunMemoryCopy.claudeManagedMemoryPath])
        #expect(files("codex").isEmpty)
        #expect(files("claude-code", systemFiles: false).isEmpty)
        #expect(files("claude-code", ownImage: false).isEmpty)
        let full = RunSystemFile(
            path: Self.managedPath, mode: "0644",
            data: Array(repeating: 0x7B, count: GuestLimits.systemFilesBytes - 100))
        #expect(files("claude-code", managed: full).isEmpty)
    }

    /// A notebook too large to fit beside the managed settings still leaves the guide.
    @Test func aNotebookThatDoesNotFitKeepsTheGuide() {
        let guide = AgentGuide.sandboxNote
        let managed = RunSystemFile(
            path: Self.managedPath, mode: "0644",
            data: Array(
                repeating: 0x7B,
                count: GuestLimits.systemFilesBytes - guide.utf8.count
                    - RunMemoryCopy.claudeImportLine.utf8.count - 10))
        let copy = RunMemoryCopy.files(
            agentId: "claude-code", notebook: ("use pnpm", false), managed: managed,
            systemFiles: true, ownImage: true, guide: guide)
        #expect(copy.system.map(\.path) == [RunMemoryCopy.claudeManagedMemoryPath])
        #expect(copy.system.first.map { String(decoding: $0.data, as: UTF8.self) } == guide)
        #expect(copy.note != nil)
    }
}
