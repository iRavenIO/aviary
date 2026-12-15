import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// Amendments C74 and C83: the guide an agent gets at start.
@Suite struct AgentGuideTests {
    static let managedPath = "/etc/claude-code/managed-settings.d/50-aviary-run.json"
    static let codexPath = "~/.codex/AGENTS.md"

    static func facts(
        _ network: AgentGuide.Network = .allowList, copy: Bool = true,
        ports: [Int] = [], folders: [String] = []
    ) -> AgentGuide.Facts {
        AgentGuide.Facts(
            network: network, workspaceIsCopy: copy, projectPath: "/work/proj",
            forwardedPorts: ports, furtherFolders: folders)
    }

    @Test func aDirectRunGetsTheSharedFolderParagraph() {
        var facts = Self.facts(copy: false)
        facts.isDirect = true
        facts.hasRequestCommand = true
        let text = AgentGuide.text(facts)
        #expect(text.contains("shared with the Mac"))
        #expect(text.contains(".git/hooks"))
        #expect(text.contains("`aviary-request path <path in the project>"))
        #expect(text.contains("no force push"))
        #expect(text.split(separator: "\n").count <= 60)
    }

    @Test func anIsolatedRunGetsNoSharedFolderParagraph() {
        var facts = Self.facts(copy: true)
        facts.hasRequestCommand = true
        let text = AgentGuide.text(facts)
        #expect(!text.contains("shared with the Mac"))
        #expect(!text.contains("aviary-request path"))
    }

    @Test func theAllowListSaysAHostIsARule() {
        let text = AgentGuide.text(Self.facts(.allowList))
        #expect(text.contains("Only allowed hosts answer."))
        #expect(text.contains("It is a rule, not a fault."))
        #expect(!text.contains("There is no network."))
    }

    @Test func theOpenModeSaysSomeHostsAreBlocked() {
        let text = AgentGuide.text(Self.facts(.openWithBlockList))
        #expect(text.contains("Most hosts answer; some are blocked."))
        #expect(!text.contains("Only allowed hosts answer."))
    }

    @Test func theBlockedModeSaysThereIsNoNetwork() {
        let text = AgentGuide.text(Self.facts(.blocked))
        #expect(text.contains("There is no network."))
        #expect(!text.contains("Only allowed hosts answer."))
    }

    @Test func theRunsModeMapsToTheGuideMode() {
        #expect(AgentGuide.Network(.allowlist) == .allowList)
        #expect(AgentGuide.Network(.open) == .openWithBlockList)
        #expect(AgentGuide.Network(.blocked) == .blocked)
    }

    @Test func aCopyRunNamesTheCopy() {
        let text = AgentGuide.text(Self.facts())
        #expect(text.contains("/work/proj"))
        #expect(text.contains("copy of the person's project"))
        #expect(text.contains("reviews your changes"))
        #expect(!text.contains("appear here by themselves"))
        #expect(text.contains("Git over SSH has no key here. Use HTTPS remotes."))
        #expect(text.contains("say which host and why"))
        #expect(!text.contains("aviary-request"))
    }

    @Test func aSharedFolderRunSaysChangesLandOnTheMac() {
        let text = AgentGuide.text(Self.facts(copy: false))
        #expect(text.contains("own folder on the Mac"))
        #expect(!text.contains("copy of the person's project"))
    }

    @Test func theLaterStagesAddTheirSentences() {
        var facts = Self.facts()
        facts.filesSyncFromMac = true
        facts.hasRequestCommand = true
        let text = AgentGuide.text(facts)
        #expect(text.contains("appear here by themselves"))
        #expect(text.contains("aviary-request host"))
        #expect(!text.contains("say which host and why"))
    }

    /// Stage R: a guest of protocol 9 asks the person for root through `sudo`; an older guest
    /// keeps the no-sudo sentences.
    @Test func rootOnRequestReplacesTheNoSudoSentences() {
        var facts = Self.facts()
        facts.hasRequestCommand = true
        let asking = AgentGuide.text(facts).replacingOccurrences(of: "\n", with: " ")
        #expect(
            asking.contains(
                "You have no root by default. `sudo <command>` asks the person; when allowed, "
                    + "the command runs as root."))
        #expect(!asking.contains("no sudo"))
        #expect(asking.contains("Nothing you install reaches the Mac."))
        let older = AgentGuide.text(Self.facts()).replacingOccurrences(of: "\n", with: " ")
        #expect(older.contains("you have no sudo and no root password"))
        #expect(!older.contains("`sudo <command>`"))
    }

    @Test func portsAndFurtherFoldersAppear() {
        let text = AgentGuide.text(Self.facts(ports: [3000, 5173], folders: ["/ref/a", "/ref/b"]))
        #expect(text.contains("/ref/a is a further folder of the person, read-only."))
        #expect(text.contains("/ref/b is a further folder of the person, read-only."))
        #expect(text.contains("3000, 5173"))
        #expect(!AgentGuide.text(Self.facts()).contains("forwarded"))
    }

    /// Stage K: a guest of protocol 10 or later has `docker` and `docker compose`.
    @Test func aGuestWithContainersSaysDockerWorks() {
        var facts = Self.facts(ports: [8080])
        facts.hasContainers = true
        let text = AgentGuide.text(facts)
        #expect(text.contains("`docker` and `docker compose` work here (Podman, no root needed)."))
        #expect(
            text.contains(
                "Published ports are reached from the Mac through the run's port forwarding."))
    }

    @Test func anOlderGuestSaysNothingOfDocker() {
        let text = AgentGuide.text(Self.facts())
        #expect(!text.contains("docker"))
        #expect(!text.contains("Podman"))
    }

    @Test func theTextKeepsToItsLimits() {
        let all = AgentGuide.text(
            AgentGuide.Facts(
                network: .allowList, workspaceIsCopy: true, projectPath: "/work/proj",
                forwardedPorts: [1, 2, 3], furtherFolders: ["/a", "/b", "/c"],
                hasRequestCommand: true, filesSyncFromMac: true, hasContainers: true))
        for text in [all, AgentGuide.text(Self.facts(.blocked, copy: false))] {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            #expect(lines.count <= 61)
            #expect(lines.allSatisfy { $0.count <= 120 })
            #expect(!text.contains("shared with the Mac"))
        }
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

    static let guide = AgentGuide.text(facts())

    static func files(
        _ agent: String, path: String? = RunMemoryCopy.claudeManagedMemoryPath,
        notebook: (text: String, cut: Bool)? = nil, systemFiles: Bool = true,
        ownImage: Bool = true, managed: RunSystemFile? = nil
    ) -> (system: [RunSystemFile], home: [RunHomeFile], note: String?) {
        RunMemoryCopy.files(
            agentId: agent, notebook: notebook, managed: managed, systemFiles: systemFiles,
            ownImage: ownImage, guide: guide, guidePath: path)
    }

    /// A Claude Code run's guide is a system file at its path, on its own image, within the bound.
    @Test func aClaudeRunHoldsTheGuideAtItsPath() {
        let run = Self.files("claude-code")
        #expect(run.system.map(\.path) == [RunMemoryCopy.claudeManagedMemoryPath])
        #expect(run.system.first?.mode == "0644")
        #expect(run.system.first.map { String(decoding: $0.data, as: UTF8.self) } == Self.guide)
        #expect(Self.files("claude-code", systemFiles: false).system.isEmpty)
        #expect(Self.files("claude-code", ownImage: false).system.isEmpty)
        let full = RunSystemFile(
            path: Self.managedPath, mode: "0644",
            data: Array(repeating: 0x7B, count: GuestLimits.systemFilesBytes - 100))
        #expect(Self.files("claude-code", managed: full).system.isEmpty)
    }

    /// A Codex run's guide is a home file, with the notebook after it when there is one.
    @Test func aCodexRunHoldsTheGuideInItsHomeFile() throws {
        let alone = Self.files("codex", path: Self.codexPath)
        #expect(alone.system.isEmpty)
        let file = try #require(alone.home.first)
        #expect(alone.home.count == 1)
        #expect(file.path == ".codex/AGENTS.md")
        #expect(file.mode == "0444")
        #expect(String(decoding: file.data, as: UTF8.self) == Self.guide)

        let both = Self.files("codex", path: Self.codexPath, notebook: ("use pnpm\n", false))
        #expect(both.home.count == 1)
        let text = String(decoding: try #require(both.home.first).data, as: UTF8.self)
        #expect(text.hasPrefix(Self.guide))
        #expect(text.contains("use pnpm"))
        #expect(Self.files("codex", path: Self.codexPath, ownImage: false).home.isEmpty)

        let big = String(repeating: "x\n", count: 40_000)
        let cut = Self.files("codex", path: Self.codexPath, notebook: (big, false))
        #expect(try #require(cut.home.first).data.count <= MemoryLimits.maxNotebookCopyBytes)
        #expect(cut.note != nil)
    }

    /// An agent without `guidePath` gets no guide; another path holds the guide alone.
    @Test func theGuideFollowsTheDefinition() throws {
        let none = Self.files("claude-code", path: nil)
        #expect(none.system.isEmpty && none.home.isEmpty)
        let none2 = Self.files("codex", path: nil, notebook: ("a\n", false))
        #expect(
            !String(decoding: try #require(none2.home.first).data, as: UTF8.self).contains(
                "Where you run"))
        let other = Self.files("other", path: "/etc/other/GUIDE.md")
        #expect(other.system.map(\.path) == ["/etc/other/GUIDE.md"])
        let home = Self.files("other", path: "~/.other/GUIDE.md")
        #expect(home.home.map(\.path) == [".other/GUIDE.md"])
    }

    /// A notebook too large to fit beside the managed settings still leaves the guide.
    @Test func aNotebookThatDoesNotFitKeepsTheGuide() {
        let guide = Self.guide
        let managed = RunSystemFile(
            path: Self.managedPath, mode: "0644",
            data: Array(
                repeating: 0x7B,
                count: GuestLimits.systemFilesBytes - guide.utf8.count
                    - RunMemoryCopy.claudeImportLine.utf8.count - 10))
        let copy = Self.files(
            "claude-code", notebook: ("use pnpm", false), managed: managed)
        #expect(copy.system.map(\.path) == [RunMemoryCopy.claudeManagedMemoryPath])
        #expect(copy.system.first.map { String(decoding: $0.data, as: UTF8.self) } == guide)
        #expect(copy.note != nil)
    }
}
