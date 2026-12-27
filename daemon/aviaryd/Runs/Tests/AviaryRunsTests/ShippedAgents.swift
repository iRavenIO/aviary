import AviaryConfig
import AviaryImages
import AviaryKit
import Foundation

@testable import AviaryRuns

/// The shipped definitions, for the tests that say what a run of one of these agents holds.
enum ShippedAgents {
    static func files(_ agentId: String) -> AgentDefinition.Files {
        definition(agentId)?.files ?? .none
    }

    static func hooks(_ agentId: String) -> AgentDefinition.Hooks? { definition(agentId)?.hooks }

    static func definition(_ agentId: String) -> AgentDefinition? {
        try? AgentDefinition.load(
            contentsOf: AgentStartGolden.resources.appendingPathComponent("agents/\(agentId).json"))
    }
}

extension RunMemoryCopy {
    static let claudeNotebookPath = "/etc/claude-code/aviary-memory.md"
    static let claudeManagedMemoryPath = "/etc/claude-code/CLAUDE.md"
    static let claudeImportLine = "@/etc/claude-code/aviary-memory.md\n"
    static let claudeSystemFilesBytes = systemFilesBytes(
        forProtocol: GuestProtocol.firstSystemFilesProtocol)

    static func files(
        agentId: String, notebook: (text: String, cut: Bool)?, managed: RunSystemFile?,
        systemFiles: Bool, ownImage: Bool, guide: String? = nil, guidePath: String? = nil,
        guestProtocol: Int = GuestProtocol.firstSystemFilesProtocol,
        subagents: [RunSystemFile] = []
    ) -> (system: [RunSystemFile], home: [RunHomeFile], note: String?, subagentsSent: Bool) {
        files(
            places: ShippedAgents.files(agentId), notebook: notebook, managed: managed,
            systemFiles: systemFiles, ownImage: ownImage, guide: guide, guidePath: guidePath,
            guestProtocol: guestProtocol, subagents: subagents)
    }
}

extension SubagentFiles {
    static let managedDirectory = "/etc/claude-code/.claude/agents"
    static let skillPath = "/etc/claude-code/.claude/skills/aviary-work/SKILL.md"

    static func path(_ name: String) -> String { "\(managedDirectory)/\(name).md" }

    static func files(_ facts: AgentGuide.Facts) -> [(path: String, text: String)] {
        files(facts, at: path("{name}"))
    }

    static func systemFiles(_ facts: AgentGuide.Facts) -> [RunSystemFile] {
        systemFiles(facts, places: ShippedAgents.files("claude-code"))
    }
}

extension ManagedRunSettings {
    static func applyingSift(_ level: ConfigRun.Context.Sift?, to hookSet: Data?) -> Data? {
        applyingSift(level, to: hookSet, names: ShippedAgents.hooks("claude-code"))
    }

    static func forGuest(_ file: RunSystemFile?, guestProtocol: Int) -> RunSystemFile? {
        forGuest(file, guestProtocol: guestProtocol, names: ShippedAgents.hooks("claude-code"))
    }

    static func addingReportMode(to hookSet: Data?) -> Data? {
        addingReportMode(to: hookSet, names: ShippedAgents.hooks("claude-code"))
    }
}
