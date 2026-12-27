import AviaryImages
import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// The read-only notebook copy a run of a linked pair gets at start.
@Suite struct RunMemoryCopyTests {
    static let managedPath = "/etc/claude-code/managed-settings.d/50-aviary-run.json"
    static let context = AgentDefinition.Context(managedSettings: managedPath)

    static let baseImage = RunImage(
        id: .base(BaseImageID(generator: ULIDGenerator())), version: 1, digest: "sha256:abcd",
        disk: URL(fileURLWithPath: "/nonexistent/base.raw"))

    private func world(
        protocolNumber: Int = 6, image: RunImage = RunMemoryCopyTests.baseImage,
        notebook:
            @escaping @Sendable (String, String) async -> (
                notebook: (text: String, cut: Bool)?, note: String?
            )
    ) -> World {
        let w = World(
            context: Self.context, mcpFolder: "/nonexistent-aviary-test",
            memoryNotebook: notebook)
        w.config.set(FrozenRunConfig(configHash: "h"))
        w.images.decide(.boot(image, warning: nil))
        w.vms.onStart.withLock { slot in
            slot = { channels in channels.helloProtocol.withLock { $0 = protocolNumber } }
        }
        return w
    }

    /// The guide of a run with the world's defaults (allow list, a copy, no ports).
    static func guide(_ run: ConfigureRun) -> String {
        AgentGuide.text(
            AgentGuide.Facts(
                network: .allowList, workspaceIsCopy: true, projectPath: run.mountPath,
                // `run.filesystem.syncFromMac` is on by default for an isolated run.
                filesSyncFromMac: true, cpus: 4, memoryBytes: 8 << 30))
    }

    private func configure(_ w: World) throws -> ConfigureRun {
        let sent = try #require(w.vms.firstChannels).sent
        for message in sent { if case .configureRun(let run) = message { return run } }
        throw AviaryError(.internal, message: "no configureRun")
    }

    /// Security negative: the copy is a root-owned file below `/etc/` (the agent user can read
    /// and not write it), and no path of it is in `persist`, so a change never comes back.
    @Test func aLinkedRunGetsARootOwnedCopy() async throws {
        let w = world { project, agent in
            #expect(agent == "claude-code")
            return (("## MEMORY.md\n\nuse pnpm\n", false), nil)
        }
        _ = try await w.startRunning()
        let run = try configure(w)
        let paths = run.systemFiles.map(\.path)
        #expect(
            paths == [
                Self.managedPath, RunMemoryCopy.claudeNotebookPath,
                RunMemoryCopy.claudeManagedMemoryPath,
            ])
        let copy = try #require(
            run.systemFiles.first { $0.path == RunMemoryCopy.claudeNotebookPath })
        #expect(copy.mode == "0644")
        #expect(String(decoding: copy.data, as: UTF8.self).contains("use pnpm"))
        let line = try #require(run.systemFiles.last)
        #expect(
            String(decoding: line.data, as: UTF8.self)
                == Self.guide(run) + "@/etc/claude-code/aviary-memory.md\n")
        // No home file and no persist entry holds the copy.
        #expect(!run.homeFiles.contains { $0.path.contains("memory") })
        #expect(!run.persist.contains { $0.contains("etc") || $0.contains("aviary-memory") })
        w.agentExits()
    }

    /// The frozen `run.agent.subagents` reaches `memoryCopy`.
    /// On a protocol 16 guest the group and the "How to work" section go together, or neither.
    @Test(arguments: [true, false])
    func theFrozenSubagentsSettingDecidesTheGroupAndTheSection(on: Bool) async throws {
        let w = world(protocolNumber: GuestProtocol.firstLargeSystemFilesProtocol) { _, _ in
            (nil, nil)
        }
        var config = FrozenRunConfig(configHash: "h")
        config.agentSubagents = on
        w.config.set(config)
        _ = try await w.startRunning()
        let run = try configure(w)
        let paths = run.systemFiles.map(\.path)
        let guide = try #require(
            run.systemFiles.first { $0.path == RunMemoryCopy.claudeManagedMemoryPath })
        let text = String(decoding: guide.data, as: UTF8.self)
        #expect(paths.contains { $0.contains("/claude-code/.claude/agents/") } == on)
        #expect(paths.contains(SubagentFiles.skillPath) == on)
        #expect(text.contains("## How to work") == on)
        w.agentExits()
    }

    /// No link, no notebook: only the agent guide is in the managed memory.
    @Test func noNotebookWithoutALink() async throws {
        let w = world { _, _ in (nil, nil) }
        _ = try await w.startRunning()
        let run = try configure(w)
        #expect(
            run.systemFiles.map(\.path) == [
                Self.managedPath, RunMemoryCopy.claudeManagedMemoryPath,
            ])
        let memory = try #require(run.systemFiles.last)
        #expect(String(decoding: memory.data, as: UTF8.self) == Self.guide(run))
        w.agentExits()
    }

    /// A failure to read the notebook does not stop the run; it is noted.
    @Test func aFailureIsNotedAndTheRunStarts() async throws {
        let w = world { _, _ in
            (nil, "The shared memory could not be read; the run starts without it.")
        }
        let started = try await w.startRunning()
        _ = started
        let run = try configure(w)
        #expect(
            run.systemFiles.map(\.path) == [
                Self.managedPath, RunMemoryCopy.claudeManagedMemoryPath,
            ])
        w.agentExits()
    }

    /// The cap holds: all system files together stay within the guest's bound, a cut copy says
    /// so, and Codex gets a home file without write bits capped at 32 KiB.
    @Test func theCapHolds() throws {
        let big = String(repeating: "x", count: 40_000)
        let managed = RunSystemFile(
            path: Self.managedPath, mode: "0644", data: Array(repeating: 0x7B, count: 3_000))
        let claude = RunMemoryCopy.files(
            agentId: "claude-code", notebook: (big, false), managed: managed, systemFiles: true,
            ownImage: true)
        let total = claude.system.reduce(managed.data.count) { $0 + $1.data.count }
        #expect(total <= RunMemoryCopy.claudeSystemFilesBytes)
        #expect(claude.note != nil)
        #expect(
            String(decoding: claude.system[0].data, as: UTF8.self).hasSuffix(
                "the rest is left out.)\n"))

        let codex = RunMemoryCopy.files(
            agentId: "codex", notebook: (big, false), managed: nil, systemFiles: true,
            ownImage: true)
        let file = try #require(codex.home.first)
        #expect(file.path == ".codex/AGENTS.md")
        #expect(file.mode == "0444")
        #expect(file.data.count <= MemoryLimits.maxNotebookCopyBytes)
        #expect(codex.system.isEmpty)

        // An old guest, an unknown agent and no notebook send nothing.
        #expect(
            RunMemoryCopy.files(
                agentId: "claude-code", notebook: ("a", false), managed: nil, systemFiles: false,
                ownImage: true
            ).system.isEmpty)
        #expect(
            RunMemoryCopy.files(
                agentId: "other", notebook: ("a", false), managed: nil, systemFiles: true,
                ownImage: true
            ).home.isEmpty)
        #expect(
            RunMemoryCopy.files(
                agentId: "codex", notebook: nil, managed: nil, systemFiles: true, ownImage: true
            )
            .home.isEmpty)
    }

    /// Security negative: a run on a project or custom image gets no copy, so managed memory the
    /// image may hold at `/etc/claude-code/CLAUDE.md` is not replaced; the run says why.
    @Test(arguments: [
        AnyImageID.custom(CustomImageID(generator: ULIDGenerator())),
        AnyImageID.golden(ImageID(generator: ULIDGenerator())),
    ])
    func aCustomImageGetsNoCopy(_ id: AnyImageID) async throws {
        let image = RunImage(
            id: id, version: nil, digest: "sha256:abcd",
            disk: URL(fileURLWithPath: "/nonexistent/custom.raw"))
        let w = world(image: image) { _, _ in (("## MEMORY.md\n\nuse pnpm\n", false), nil) }
        let started = try await w.startRunning()
        let run = try configure(w)
        #expect(run.systemFiles.map(\.path) == [Self.managedPath])
        #expect(run.homeFiles.isEmpty)
        #expect(started.warnings.contains(RunMemoryCopy.notOwnImage))
        w.agentExits()
        let codex = RunMemoryCopy.files(
            agentId: "codex", notebook: ("a", false), managed: nil, systemFiles: true,
            ownImage: false)
        #expect(codex.home.isEmpty && codex.note == RunMemoryCopy.notOwnImage)
    }

    /// A cut copy ends at a line end, says it was cut, and keeps to the named bound.
    @Test func aCutCopyEndsAtALine() throws {
        let line = String(repeating: "y", count: 99) + "\n"
        let text = String(repeating: line, count: 200)
        let claude = RunMemoryCopy.files(
            agentId: "claude-code", notebook: (text, false), managed: nil, systemFiles: true,
            ownImage: true)
        let copy = String(decoding: claude.system[0].data, as: UTF8.self)
        #expect(copy.hasSuffix("y\n" + RunMemoryCopy.cutNote))
        #expect(
            claude.system[0].data.count
                <= RunMemoryCopy.copyBytes(
                    managed: nil, importLine: RunMemoryCopy.claudeImportLine))
        let kept = copy.dropFirst(RunMemoryCopy.heading.count).dropLast(RunMemoryCopy.cutNote.count)
        #expect(kept.split(separator: "\n").allSatisfy { $0.count == 99 })
        #expect(claude.note != nil)
    }

    /// Lean context: a guest of protocol 15 takes 4 system files and 8 KiB, one of
    /// protocol 16 takes 16 and 32 KiB. The copy, which is not told the protocol, keeps the
    /// 8 KiB every guest with system files takes, and never sends more than 4 files.
    @Test func systemFilesBoundFollowsTheGuestProtocol() {
        #expect(RunMemoryCopy.systemFilesBytes(forProtocol: 15) == 8_192)
        #expect(
            RunMemoryCopy.systemFilesBytes(
                forProtocol: GuestProtocol.firstLargeSystemFilesProtocol) == 32_768)
        #expect(GuestLimits.systemFiles(forProtocol: 15) == 4)
        #expect(
            GuestLimits.systemFiles(forProtocol: GuestProtocol.firstLargeSystemFilesProtocol) == 16)
        #expect(RunMemoryCopy.claudeSystemFilesBytes == 8_192)
        let text = String(repeating: String(repeating: "z", count: 99) + "\n", count: 400)
        let managed = RunSystemFile(path: Self.managedPath, mode: "0644", data: Array("{}".utf8))
        let claude = RunMemoryCopy.files(
            agentId: "claude-code", notebook: (text, false), managed: managed, systemFiles: true,
            ownImage: true, guide: "guide\n", guidePath: "/etc/claude-code/CLAUDE.md")
        let total = claude.system.reduce(managed.data.count) { $0 + $1.data.count }
        #expect(total <= 8_192, "\(total) bytes")
        #expect(claude.system.count + 1 <= GuestLimits.systemFiles(forProtocol: 15))
    }
}
