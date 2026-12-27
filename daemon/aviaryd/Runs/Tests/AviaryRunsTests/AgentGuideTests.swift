import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// The guide an agent gets at start.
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
        #expect(text.split(separator: "\n").count <= 90)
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
        #expect(text.contains("only allowed hosts answer."))
        #expect(text.contains("It is a rule, not a fault."))
        #expect(!text.contains("there is no network."))
    }

    @Test func theOpenModeSaysSomeHostsAreBlocked() {
        let text = AgentGuide.text(Self.facts(.openWithBlockList))
        #expect(text.contains("most hosts answer; some are blocked."))
        #expect(!text.contains("only allowed hosts answer."))
    }

    @Test func theBlockedModeSaysThereIsNoNetwork() {
        let text = AgentGuide.text(Self.facts(.blocked))
        #expect(text.contains("there is no network."))
        #expect(!text.contains("only allowed hosts answer."))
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
        #expect(!text.contains("Git over SSH has no key here"))
        #expect(text.contains("No SSH key is available in this run; use HTTPS for Git."))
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

    /// A guest of protocol 9 asks the person for root through `sudo`; an older guest
    /// keeps the no-sudo sentences.
    @Test func rootOnRequestReplacesTheNoSudoSentences() {
        var facts = Self.facts()
        facts.hasRequestCommand = true
        let asking = AgentGuide.text(facts).replacingOccurrences(of: "\n", with: " ")
        #expect(
            asking.contains(
                "you have no root by default. `sudo <command>` asks the person; when allowed, "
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

    /// A guest of protocol 10 or later has `docker` and `docker compose`.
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

    @Test(arguments: [true, false])
    func theSSHSentencesFollowTheSocket(hasKey: Bool) {
        var facts = Self.facts()
        facts.hasSSHKey = hasKey
        for text in [AgentGuide.text(facts), AgentGuide.subagentSections(facts)] {
            #expect(text.contains("Git over SSH works") == hasKey)
            #expect(text.contains("do not repeat it after a refusal") == hasKey)
            #expect(text.contains("use HTTPS for Git") == !hasKey)
        }
        facts = Self.facts(.blocked)
        #expect(!AgentGuide.text(facts).contains("HTTPS for Git"))
    }

    @Test func theTextKeepsToItsLimits() {
        let all = AgentGuide.text(
            AgentGuide.Facts(
                network: .allowList, workspaceIsCopy: true, projectPath: "/work/proj",
                forwardedPorts: [1, 2, 3], furtherFolders: ["/a", "/b", "/c"],
                hasRequestCommand: true, filesSyncFromMac: true, hasContainers: true,
                skipPermissions: true, cpus: 4, memoryBytes: 8 << 30, hasSubagents: true,
                savesOutput: true, hasReadGate: true, foldMode: "model", hasSSHKey: true))
        for text in [all, AgentGuide.text(Self.facts(.blocked, copy: false))] {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            #expect(lines.count <= 91)
            #expect(lines.allSatisfy { $0.count <= 120 })
            #expect(!text.contains("shared with the Mac"))
        }
    }

    @Test func theGuideStaysUnderSixKiB() {
        var facts = AgentGuide.Facts(
            network: .allowList, workspaceIsCopy: true, projectPath: "/work/proj",
            forwardedPorts: [1, 2, 3], furtherFolders: ["/a", "/b", "/c"],
            hasRequestCommand: true, filesSyncFromMac: true, hasContainers: true,
            skipPermissions: true, cpus: 4, memoryBytes: 8 << 30, hasSubagents: true,
            savesOutput: true, hasReadGate: true, foldMode: "model", hasSSHKey: true)
        #expect(AgentGuide.text(facts).utf8.count < 6 * 1024)
        facts.workspaceIsCopy = false
        facts.isDirect = true
        #expect(AgentGuide.text(facts).utf8.count < 6 * 1024)
    }

    @Test func theGuideHasItsHeadings() {
        var facts = Self.facts()
        facts.hasRequestCommand = true
        let text = AgentGuide.text(facts)
        for heading in [
            "## What you may do", "## Where the files are", "## How to ask", "## Secrets",
        ] {
            #expect(text.contains(heading))
        }
    }

    @Test func theGuideStatesCpusAndMemory() {
        var facts = Self.facts()
        facts.cpus = 4
        facts.memoryBytes = 8 << 30
        #expect(AgentGuide.text(facts).contains("This VM has 4 CPUs and 8 GiB of memory."))
        facts.cpus = 1
        facts.memoryBytes = 3 << 29
        #expect(AgentGuide.text(facts).contains("This VM has 1 CPU and 1.5 GiB of memory."))
        #expect(!AgentGuide.text(Self.facts()).contains("This VM has"))
    }

    @Test func theGuideSaysWhetherToolCallsAsk() {
        var facts = Self.facts()
        #expect(AgentGuide.text(facts).contains("Tool calls ask the person first"))
        facts.skipPermissions = true
        let text = AgentGuide.text(facts)
        #expect(text.contains("Tool calls run without asking the person."))
        #expect(!text.contains("Tool calls ask the person first"))
    }

    @Test func aRunWithSubagentsGetsHowToWork() {
        var facts = Self.facts()
        facts.hasSubagents = true
        let text = AgentGuide.text(facts)
        let section = text.components(separatedBy: "## How to work").last ?? ""
        #expect(text.contains("## How to work"))
        for name in [
            "`reader`", "`runner`", "`builder`", "`reviewer`", "`builder-long`",
            "`reviewer-long`", "`SendMessage`",
        ] {
            #expect(section.contains(name))
        }
        #expect(section.split(separator: "\n").count <= 14)
        #expect(text.hasSuffix("The skill `aviary-work` has the details.\n"))
    }

    /// The saved-output sentence follows `savesOutput`, the read rule `hasReadGate` and the
    /// subagents.
    @Test(arguments: [false, true], [0, 1, 2, 3])
    func theHookSentencesFollowTheHooksAndTheSubagents(subagents: Bool, hooks: Int) {
        var facts = Self.facts()
        facts.hasSubagents = subagents
        facts.savesOutput = hooks & 1 != 0
        facts.hasReadGate = hooks & 2 != 0
        let text = AgentGuide.text(facts)
        let saved = "A long output of a command that succeeds is saved to a file;"
        let refused = "A whole-file read of a long file is refused: read a range, or ask `reader`."
        #expect(text.contains(saved) == facts.savesOutput)
        #expect(text.contains(refused) == (facts.hasReadGate && subagents))
        #expect(text.contains("## How to work") == subagents)
    }

    /// The fold sentence for `rules` and `model`, the
    /// `## Turn summary` section for `model` only.
    @Test(arguments: ["off", "rules", "model", "bogus"])
    func theFoldModeDecidesTheFoldSentenceAndTheTurnSummarySection(mode: String) {
        var facts = Self.facts()
        facts.foldMode = mode
        let text = AgentGuide.text(facts)
        let folds = mode == "rules" || mode == "model"
        #expect(
            text.contains("Aviary may replace finished turns of this conversation with a summary.")
                == folds)
        #expect(text.contains("`~/.aviary/task/state.md`") == folds)
        #expect(text.contains("\n## Turn summary\n") == (mode == "model"))
        #expect(text.contains("\nTurn summary:") == false)
        #expect(text.contains("starts with the line `Turn summary:`") == (mode == "model"))
        #expect(text.hasSuffix("Aviary uses it as the summary of the turn.\n") == (mode == "model"))
    }

    @Test func aRunWithoutSubagentsGetsNoHowToWork() {
        let text = AgentGuide.text(Self.facts())
        #expect(!text.contains("## How to work"))
        #expect(!text.contains("SendMessage"))
        #expect(!text.contains("aviary-work"))
    }

    /// A Claude Code run sends no side requests.
    @Test func theQuietSwitchesStopTheSideRequests() {
        // No other switch: none may turn off work the person asked for.
        #expect(
            ShippedAgents.definition("claude-code")?.launch?.environment == [
                "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
                "CLAUDE_CODE_DISABLE_OFFICIAL_MARKETPLACE_AUTOINSTALL": "1",
                // The gateway checks and records a request only when it can read it.
                "CLAUDE_CODE_GZIP_REQUEST_BODIES": "0",
                "CLAUDE_CODE_ZSTD_REQUEST_BODIES": "0",
            ])
    }

    static let guide = AgentGuide.text(facts())

    static func files(
        _ agent: String, path: String? = RunMemoryCopy.claudeManagedMemoryPath,
        notebook: (text: String, cut: Bool)? = nil, systemFiles: Bool = true,
        ownImage: Bool = true, managed: RunSystemFile? = nil
    ) -> (system: [RunSystemFile], home: [RunHomeFile], note: String?) {
        let out = RunMemoryCopy.files(
            agentId: agent, notebook: notebook, managed: managed, systemFiles: systemFiles,
            ownImage: ownImage, guide: guide, guidePath: path)
        return (out.system, out.home, out.note)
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
            data: Array(repeating: 0x7B, count: RunMemoryCopy.claudeSystemFilesBytes - 100))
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
                count: RunMemoryCopy.claudeSystemFilesBytes - guide.utf8.count
                    - RunMemoryCopy.claudeImportLine.utf8.count - 10))
        let copy = Self.files(
            "claude-code", notebook: ("use pnpm", false), managed: managed)
        #expect(copy.system.map(\.path) == [RunMemoryCopy.claudeManagedMemoryPath])
        #expect(copy.system.first.map { String(decoding: $0.data, as: UTF8.self) } == guide)
        #expect(copy.note != nil)
    }
}
