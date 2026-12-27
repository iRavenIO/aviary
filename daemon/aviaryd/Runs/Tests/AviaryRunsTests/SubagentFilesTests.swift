import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// The subagent definitions of a run.
@Suite struct SubagentFilesTests {
    static func facts(
        network: AgentGuide.Network = .allowList, request: Bool = true
    ) -> AgentGuide.Facts {
        AgentGuide.Facts(
            network: network, workspaceIsCopy: true, projectPath: "/work/proj",
            forwardedPorts: [3000, 8080, 5432], furtherFolders: ["/ref/a", "/ref/b"],
            hasRequestCommand: request, filesSyncFromMac: true, hasContainers: true,
            isDirect: true, skipPermissions: true, cpus: 8, memoryBytes: 17_179_869_184,
            hasSubagents: true, savesOutput: true, hasReadGate: true)
    }

    /// The front matter as key and value pairs, and the body.
    static func parse(_ text: String) -> (front: [String: String], lines: [String], body: String) {
        let all = text.components(separatedBy: "\n")
        #expect(all.first == "---")
        let end = all.dropFirst().firstIndex(of: "---") ?? 0
        let lines = Array(all[1..<end])
        var front: [String: String] = [:]
        for line in lines {
            guard !line.hasPrefix(" "), let colon = line.firstIndex(of: ":") else { continue }
            front[String(line[..<colon])] = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
        }
        return (front, lines, all[(end + 1)...].joined(separator: "\n"))
    }

    static let system = RunSystemFile(
        path: "/etc/claude-code/managed-settings.d/50-aviary-run.json", mode: "0644",
        data: Array(repeating: 0x20, count: 1_500))

    @Test func sixFilesWithTheRightNamesAndPaths() {
        let files = SubagentFiles.files(Self.facts())
        #expect(
            files.map(\.path)
                == [
                    "reader", "runner", "builder", "reviewer", "builder-long", "reviewer-long",
                ].map { "/etc/claude-code/.claude/agents/\($0).md" })
        for file in files {
            let name = file.path.split(separator: "/").last!.dropLast(3)
            #expect(Self.parse(file.text).front["name"] == String(name))
        }
    }

    @Test func everyFrontMatterHasToolsModelAndEffortNotAboveMedium() {
        let models = [
            "reader": "haiku", "runner": "haiku", "builder": "sonnet", "reviewer": "opus",
        ]
        for file in SubagentFiles.files(Self.facts()) {
            let parsed = Self.parse(file.text)
            #expect(parsed.front["tools"]?.isEmpty == false)
            #expect(parsed.front["description"]?.isEmpty == false)
            #expect(["low", "medium"].contains(parsed.front["effort"] ?? "high"))
            let base = parsed.front["name"]!.replacingOccurrences(of: "-long", with: "")
            #expect(parsed.front["model"] == models[base])
        }
        let byName = Dictionary(
            uniqueKeysWithValues: SubagentFiles.files(Self.facts()).map {
                (Self.parse($0.text).front["name"]!, Self.parse($0.text).front)
            })
        #expect(byName["reader"]?["tools"] == "Read, Grep, Glob, Write")
        #expect(byName["runner"]?["tools"] == "Bash, Read, Grep, Glob, Write")
        #expect(byName["builder"]?["tools"] == "Read, Edit, Write, Grep, Glob, Bash")
        #expect(byName["reviewer"]?["tools"] == "Read, Grep, Glob, Bash")
        #expect(byName["reader"]?["effort"] == "low")
        #expect(byName["runner"]?["effort"] == "low")
        #expect(byName["builder"]?["effort"] == "medium")
        #expect(byName["reviewer"]?["effort"] == "medium")
    }

    @Test func longFormsDifferOnlyByTheNameAndTheCacheLines() {
        let files = Dictionary(
            uniqueKeysWithValues: SubagentFiles.files(Self.facts()).map {
                (String($0.path.split(separator: "/").last!), $0.text)
            })
        for base in ["builder", "reviewer"] {
            let short = files["\(base).md"]!.components(separatedBy: "\n")
            let long = files["\(base)-long.md"]!.components(separatedBy: "\n")
            let stripped = long.filter {
                $0 != "experimental:" && $0 != "  cacheTtl: 1h" && $0 != "name: \(base)-long"
            }
            #expect(stripped == short.filter { $0 != "name: \(base)" })
            #expect(long.contains("experimental:"))
            #expect(long.contains("  cacheTtl: 1h"))
            #expect(!short.contains("  cacheTtl: 1h"))
        }
        #expect(!files["reader.md"]!.contains("cacheTtl"))
        #expect(!files["runner.md"]!.contains("cacheTtl"))
    }

    @Test func builderAndReviewerCarryTheGuideSectionsAndTheOthersDoNot() {
        let facts = Self.facts()
        let guide = AgentGuide.text(facts)
        let sections = AgentGuide.subagentSections(facts)
        #expect(
            guide.contains(
                "## What you may do\n\n" + AgentGuide.whatYouMayDo(facts).joined(separator: "\n")))
        #expect(
            guide.contains(
                "## How to ask\n\n" + AgentGuide.howToAsk(facts).joined(separator: "\n")))
        let files = Dictionary(
            uniqueKeysWithValues: SubagentFiles.files(facts).map {
                (String($0.path.split(separator: "/").last!), $0.text)
            })
        for name in ["builder", "reviewer", "builder-long", "reviewer-long"] {
            #expect(files["\(name).md"]!.contains(sections))
        }
        for name in ["reader", "runner"] {
            #expect(!files["\(name).md"]!.contains("## What you may do"))
        }
        // The body follows the facts: no request command, no `aviary-request` line.
        let none = SubagentFiles.files(Self.facts(request: false))
        #expect(!none[2].text.contains("aviary-request host"))
        #expect(files["builder.md"]!.contains("aviary-request host"))
    }

    @Test func theBodiesStateWhatEachMayNotChange() {
        let files = SubagentFiles.files(Self.facts())
        #expect(files[0].text.contains("Do not change any project file"))
        #expect(files[1].text.contains("Change nothing except the output files you write"))
        #expect(files[3].text.contains("Change no project file"))
        for file in files where !file.path.contains("/reviewer") {
            #expect(file.text.contains("`/tmp`"))
            #expect(file.text.contains("200 words") || file.text.contains("15 lines"))
        }
    }

    @Test func theReviewerReportIsItsWholeAnswerAndMentionsNoFile() {
        for file in SubagentFiles.files(Self.facts()) where file.path.contains("/reviewer") {
            let body = Self.parse(file.text).body.lowercased()
            #expect(!body.contains("/tmp"))
            #expect(!body.contains("write a file") && !body.contains("write files"))
            #expect(!body.contains("writing") && !body.contains("to a file"))
            #expect(!body.contains("a file whose path"))
            #expect(body.contains("at most 300 words"))
            #expect(body.contains("most serious first"))
            #expect(body.contains("change no project file"))
        }
    }

    @Test func builderAndReviewerCarryTheProjectPathTheSecretsLineAndTheDirectRules() {
        var direct = Self.facts()
        direct.isDirect = true
        direct.workspaceIsCopy = false
        var copy = Self.facts()
        copy.isDirect = false
        copy.workspaceIsCopy = true
        for (facts, isDirect) in [(direct, true), (copy, false)] {
            for file in SubagentFiles.files(facts)
            where file.path.contains("/builder") || file.path.contains("/reviewer") {
                #expect(file.text.contains("The project is at /work/proj"))
                #expect(file.text.contains("An API key you see here is a placeholder"))
                #expect(file.text.contains("no force push") == isDirect)
                #expect(file.text.contains(".git/hooks") == isDirect)
            }
            for file in SubagentFiles.files(facts) where file.path.contains("/reader") {
                #expect(!file.text.contains("An API key"))
            }
        }
        #expect(SubagentFiles.files(copy)[2].text.contains("reach the Mac"))
    }

    @Test func theGroupIsUnder17KiBForTheLargestFacts() {
        let total = SubagentFiles.systemFiles(Self.facts()).reduce(0) { $0 + $1.data.count }
        #expect(total < 17 * 1024)
    }

    @Test func theSkillIsPartOfTheGroupWithinItsLimits() throws {
        let group = SubagentFiles.systemFiles(Self.facts())
        #expect(group.count == SubagentFiles.names.count + 1)
        let skill = try #require(group.first { $0.path == SubagentFiles.skillPath })
        #expect(skill.mode == "0644")
        #expect(
            SubagentFiles.skillPath == "/etc/claude-code/.claude/skills/aviary-work/SKILL.md")
        let text = String(decoding: skill.data, as: UTF8.self)
        #expect(text.split(separator: "\n", omittingEmptySubsequences: false).count <= 61)
        #expect(skill.data.count <= 3 * 1024)
        // The front matter holds the two keys and nothing else.
        let head = try #require(text.components(separatedBy: "---\n").dropFirst().first)
        let keys = head.split(separator: "\n").compactMap { $0.split(separator: ":").first }
        #expect(keys.map(String.init) == ["name", "description"])
        #expect(text.hasPrefix("---\nname: aviary-work\ndescription: How to split a task, "))
        for heading in ["## Split", "## Brief", "## Read and run", "## Review", "## Test"] {
            #expect(text.contains(heading))
        }
        #expect(text.contains("`SendMessage`"))
        // No data of a run: the text is the same for every facts value.
        var other = Self.facts()
        other.isDirect.toggle()
        let again = SubagentFiles.systemFiles(other).first { $0.path == SubagentFiles.skillPath }
        #expect(again?.data == skill.data)
        #expect(!text.contains("/work/proj"))
        #expect(text.contains("output of a command that succeeds is saved to a file by itself"))
        #expect(text.contains("Only `reader` may read a long file whole."))
        let files = SubagentFiles.files(Self.facts())
        let runner = try #require(files.first { $0.path.hasSuffix("/runner.md") })
        let reader = try #require(files.first { $0.path.hasSuffix("/reader.md") })
        #expect(runner.text.contains("Search that file"))
        #expect(runner.text.contains("(`cmd > file 2>&1`)"))
        #expect(
            runner.text.contains("with grep for the failures; report the path, the status line,"))
        #expect(reader.text.contains("You may read whole files"))
    }

    /// Without the hook set the skill and the two bodies say nothing of saved output or of a
    /// refused read.
    @Test func theHookSentencesLeaveWithTheHookSet() throws {
        var facts = Self.facts()
        facts.savesOutput = false
        facts.hasReadGate = false
        let group = SubagentFiles.systemFiles(facts)
        for file in group {
            let text = String(decoding: file.data, as: UTF8.self)
            #expect(!text.contains("saved"), "\(file.path)")
            #expect(!text.contains("read a long file whole"), "\(file.path)")
            #expect(!text.contains("whole files"), "\(file.path)")
        }
        #expect(group.count == SubagentFiles.names.count + 1)
    }

    /// The guest learns the folder from the same definition (`GuestAgentFormTests`).
    @Test func everyFileIsInTheAgentsManagedFolder() {
        for file in SubagentFiles.systemFiles(Self.facts()).dropLast() {
            #expect(file.path.hasPrefix("/etc/claude-code/.claude/agents/"))
        }
    }

    // MARK: sending

    static func decide(
        agent: String = "claude-code", own: Bool = true,
        proto: Int = GuestProtocol.firstLargeSystemFilesProtocol,
        managed: RunSystemFile? = system, notebook: String? = nil, enabled: Bool = true
    ) -> (files: [RunSystemFile], guide: String, sent: Bool) {
        let result = RunMemoryCopy.filesDecidingSubagents(
            places: ShippedAgents.files(agent), notebook: notebook.map { ($0, false) },
            managed: managed,
            systemFiles: true, ownImage: own,
            guidePath: RunMemoryCopy.claudeManagedMemoryPath, guestProtocol: proto,
            subagents: SubagentFiles.systemFiles(facts()), enabled: enabled,
            guide: { with in
                var f = facts()
                f.hasSubagents = with
                return AgentGuide.text(f)
            })
        let guide =
            result.system.first { $0.path == RunMemoryCopy.claudeManagedMemoryPath }
            .map { String(decoding: $0.data, as: UTF8.self) } ?? ""
        return (result.system, guide, result.subagentsSent)
    }

    static func send(
        agent: String = "claude-code", own: Bool = true,
        proto: Int = GuestProtocol.firstLargeSystemFilesProtocol,
        managed: RunSystemFile? = system, notebook: String? = nil
    ) -> [RunSystemFile] {
        decide(agent: agent, own: own, proto: proto, managed: managed, notebook: notebook).files
    }

    @Test func protocol13SendsTheGuideAndTheSixFilesWithin16EntriesAnd32KiB() {
        let out = Self.send(notebook: "A note.\n")
        let paths = out.map(\.path)
        #expect(paths.contains(RunMemoryCopy.claudeManagedMemoryPath))
        #expect(paths.contains(RunMemoryCopy.claudeNotebookPath))
        #expect(SubagentFiles.names.allSatisfy { paths.contains(SubagentFiles.path($0)) })
        #expect(out.allSatisfy { $0.mode == "0644" })
        #expect(
            out.count + 1
                <= GuestLimits.systemFiles(forProtocol: GuestProtocol.firstLargeSystemFilesProtocol)
        )
        let bytes = out.reduce(Self.system.data.count) { $0 + $1.data.count }
        #expect(
            bytes
                <= GuestLimits.systemFilesBytes(
                    forProtocol: GuestProtocol.firstLargeSystemFilesProtocol))
    }

    @Test func nothingIsSentForProtocol12ForAnotherAgentOrAForeignImage() {
        #expect(Self.send(proto: 15).filter { $0.path.contains("/agents/") }.isEmpty)
        #expect(Self.send(agent: "codex").filter { $0.path.contains("/agents/") }.isEmpty)
        #expect(Self.send(own: false).filter { $0.path.contains("/agents/") }.isEmpty)
        // The old guest still gets its guide and stays within 8 KiB.
        let old = Self.send(proto: 15)
        #expect(old.contains { $0.path == RunMemoryCopy.claudeManagedMemoryPath })
        #expect(
            old.reduce(Self.system.data.count) { $0 + $1.data.count }
                <= GuestLimits.systemFilesBytes(forProtocol: 15))
    }

    @Test func aFullNotebookKeepsTheGuideAndLeavesTheSubagentsOutAsAGroup() {
        let big = String(repeating: "line of the notebook\n", count: 4_000)
        let out = Self.send(notebook: big)
        let paths = out.map(\.path)
        #expect(paths.contains(RunMemoryCopy.claudeManagedMemoryPath))
        #expect(paths.contains(RunMemoryCopy.claudeNotebookPath))
        #expect(paths.filter { $0.contains("/agents/") }.isEmpty)
        #expect(!paths.contains(SubagentFiles.skillPath))
        let bytes = out.reduce(Self.system.data.count) { $0 + $1.data.count }
        #expect(
            bytes
                <= GuestLimits.systemFilesBytes(
                    forProtocol: GuestProtocol.firstLargeSystemFilesProtocol))
        let decided = Self.decide(notebook: big)
        #expect(!decided.sent)
        #expect(!decided.guide.contains("## How to work"))
    }

    @Test func theGuideNamesTheSubagentsOnlyWhenTheirFilesAreSent() {
        let fits = Self.decide(notebook: "A note.\n")
        #expect(fits.sent)
        #expect(fits.guide.contains("## How to work"))
        #expect(fits.guide.contains("The skill `aviary-work` has the details."))
        #expect(fits.files.contains { $0.path == SubagentFiles.skillPath })
        #expect(fits.files.contains { $0.path == SubagentFiles.path("builder") })
        // Another agent, a foreign image and an old guest: no group, no section.
        for other in [
            Self.decide(agent: "codex"), Self.decide(own: false), Self.decide(proto: 15),
        ] {
            #expect(!other.sent)
            #expect(!other.guide.contains("## How to work"))
            #expect(!other.guide.contains("aviary-work"))
            #expect(!other.files.contains { $0.path == SubagentFiles.skillPath })
        }
    }

    @Test func theSettingOffSendsNoSubagentFileAndNoWorkSection() {
        let off = Self.decide(notebook: "A note.\n", enabled: false)
        #expect(!off.sent)
        #expect(off.files.filter { $0.path.contains("/agents/") }.isEmpty)
        #expect(!off.files.contains { $0.path == SubagentFiles.skillPath })
        #expect(!off.guide.contains("## How to work"))
        #expect(off.files.contains { $0.path == RunMemoryCopy.claudeManagedMemoryPath })
        // On, and the default, behave as before.
        let on = Self.decide(notebook: "A note.\n", enabled: true)
        #expect(on.sent && on.guide.contains("## How to work"))
        #expect(Self.decide(notebook: "A note.\n").sent)
    }

    @Test func tooManyEntriesLeaveTheSubagentsOut() {
        let files = RunMemoryCopy.files(
            agentId: "claude-code", notebook: ("n\n", false), managed: Self.system,
            systemFiles: true, ownImage: true, guide: "g\n",
            guidePath: RunMemoryCopy.claudeManagedMemoryPath,
            guestProtocol: GuestProtocol.firstLargeSystemFilesProtocol,
            subagents: (0..<14).map {
                RunSystemFile(path: "/etc/x\($0).md", mode: "0644", data: [0x61])
            })
        // managed + notebook + memory + 14 = 17 entries, one over the limit.
        #expect(files.system.count == 2)
    }
}
