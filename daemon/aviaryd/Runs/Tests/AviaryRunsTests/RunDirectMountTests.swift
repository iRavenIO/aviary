import AviaryKit
import AviaryVM
import Foundation
import Testing

@testable import AviaryRuns

/// Direct mount: the coordinator's side.
@Suite(.serialized) struct RunDirectMountTests {
    static func world(protocolNumber: Int = GuestProtocol.current, volumes: [String] = []) -> World
    {
        let w = World()
        w.config.set(FrozenRunConfig(filesystemMode: .direct, configHash: "h", volumes: volumes))
        w.vms.onStart.withLock { slot in
            slot = { channels in channels.helloProtocol.withLock { $0 = protocolNumber } }
        }
        return w
    }

    static func configure(_ w: World) -> ConfigureRun? {
        for message in w.vms.firstChannels?.sent ?? [] {
            if case .configureRun(let configure) = message { return configure }
        }
        return nil
    }

    @Test func aDirectRunSharesTheProjectAndMakesNoCopy() async throws {
        let w = Self.world()
        let started = try await w.startRunning()
        let configure = try #require(Self.configure(w))
        #expect(configure.filesystemMode == .direct)
        #expect(configure.workspaceSubpath == "workspace")
        #expect(configure.vmLocalFolders.isEmpty)
        #expect(configure.protectedPaths == RunCoordinator.directProtectedPaths)
        #expect(w.vms.directRoots.withLock { $0 }.first??.path == World.projectPath)
        #expect(!w.log.has("workspaces.build"))
        #expect(w.workspaces.macCopyAsked.withLock { $0 } == 0)
        #expect(w.records.run(started.runId)?.changeStatus == .direct)
        // The project is guarded against every delete while the run is going.
        #expect(ProtectedRoots.shared.current.contains { $0.hasSuffix("/test/proj") })
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
        #expect(!w.log.has("workspaces.finish"))
        #expect(!w.log.has("workspaces.discardRun"))
        #expect(!ProtectedRoots.shared.current.contains { $0.hasSuffix("/test/proj") })
    }

    @Test func theProtectedListIsThePlansSeventeenPaths() {
        #expect(
            RunCoordinator.directProtectedPaths == [
                ".git/hooks", ".git/config", ".gitmodules", ".gitattributes", ".claude", ".codex",
                ".cursor", ".factory", ".mcp.json", ".vscode", ".idea", ".zed", ".husky",
                ".pre-commit-config.yaml", "lefthook.yml", ".lefthook.yml", ".envrc",
            ])
    }

    /// Security negative test: a guest older than protocol 11 would take the project for a
    /// copy, so the start fails with the rebuild message and `configureRun` is never sent.
    @Test func anOlderGuestIsRefused() async throws {
        let w = Self.world(protocolNumber: GuestProtocol.firstDirectProtocol - 1)
        await #expect(
            throws: AviaryError(.invalidState, message: RunCoordinator.noDirectMountMessage)
        ) { _ = try await w.startRunning() }
        #expect(Self.configure(w) == nil)
        #expect(!ProtectedRoots.shared.current.contains { $0.hasSuffix("/test/proj") })
    }

    /// Security negative test: a second Direct mount run of the project is refused
    /// with its sentence, before it has a row or a VM.
    @Test(.timeLimit(.minutes(1)))
    func aSecondDirectRunOfTheProjectIsRefused() async throws {
        let w = Self.world()
        let first = try await w.startRunning()
        do {
            let second = try await w.startRunning()
            Issue.record("the second Direct mount run started")
            // Without the check: end both runs by Stop, so the test fails and does not hang.
            try? await w.coordinator.stop(second.runId)
        } catch let error as AviaryError {
            #expect(error.code == .conflict)
            #expect(error.message.contains("is already mounted directly by"))
            #expect(error.message.contains(first.runId.rawValue))
            #expect(error.message.hasSuffix("Use --fs isolated or wait."))
        }
        #expect(w.records.runs.count == 1)
        #expect(w.vms.allVMs.count == 1)
        try await w.coordinator.stop(first.runId)
        _ = await w.coordinator.end(of: first.runId)
    }

    /// A root in a sensitive home folder is refused before any VM.
    @Test(.timeLimit(.minutes(1)))
    func aRootInASensitiveHomeFolderIsRefused() async throws {
        let w = Self.world()
        w.workspaces.sensitiveFolder.withLock { $0 = "~/.ssh" }
        do {
            let started = try await w.startRunning()
            Issue.record("the Direct mount run started")
            try? await w.coordinator.stop(started.runId)
        } catch let error as AviaryError {
            #expect(error.code == .shareRefused)
            #expect(error.message.contains("~/.ssh"))
        }
        #expect(!ProtectedRoots.shared.current.contains { $0.hasSuffix("/test/proj") })
    }

    /// Roots that hold or lie in one another overlap, whatever the case.
    @Test func directRootsThatOverlapAreFound() {
        #expect(DirectRootRules.overlaps("/Users/a/code", "/Users/a/code/app"))
        #expect(DirectRootRules.overlaps("/Users/a/code/app", "/Users/a/code"))
        #expect(DirectRootRules.overlaps("/Users/a/Code", "/users/a/code"))
        #expect(!DirectRootRules.overlaps("/Users/a/code", "/Users/a/code2"))
        #expect(!DirectRootRules.overlaps("/Users/a/x", "/Users/a/y"))
        #expect(DirectRootRules.overlapping("/u/a/b", with: ["/u/c", "/u/a"]) == "/u/a")
        #expect(DirectRootRules.overlapping("/u/a/b", with: ["/u/c"]) == nil)
    }

    /// An Isolated workspace run may start while a Direct mount run is active.
    @Test func anIsolatedRunMayStartBesideADirectRun() async throws {
        let w = Self.world()
        w.config.set(FrozenRunConfig(configHash: "h"))
        let isolated = try await w.startRunning()
        w.config.set(FrozenRunConfig(filesystemMode: .direct, configHash: "h"))
        let direct = try await w.startRunning()
        #expect(w.records.runs.count == 2)
        #expect(w.records.run(direct.runId)?.filesystemMode == .direct)
        #expect(w.records.run(isolated.runId)?.filesystemMode == .isolated)
        try await w.coordinator.stop(direct.runId)
        _ = await w.coordinator.end(of: direct.runId)
    }

    @Test func aDirectRunTakesNoFurtherFolders() async throws {
        let w = Self.world(volumes: ["/Users/dev/shared/lib"])
        await #expect(throws: AviaryError.self) { _ = try await w.startRunning() }
        #expect(!w.log.has("vms.start"))
    }

    @Test func anIsolatedRunIsUnchanged() async throws {
        let w = World()
        let started = try await w.startRunning()
        let configure = try #require(Self.configure(w))
        #expect(configure.filesystemMode == .isolated)
        #expect(configure.protectedPaths.isEmpty)
        #expect(w.vms.directRoots.withLock { $0 } == [nil])
        #expect(w.log.has("workspaces.build"))
        #expect(w.records.run(started.runId)?.changeStatus == RunChangeStatus.none)
        w.agentExits()
    }

    @Test func projectAllowedPathsAreNotSentButTheFixedThreeAre() async throws {
        let w = Self.world()
        w.paths.list.withLock {
            $0 = [".envrc", ".vscode", ".git/hooks", ".git/config", ".claude"]
        }
        _ = try await w.startRunning()
        let sent = try #require(Self.configure(w)).protectedPaths
        #expect(!sent.contains(".envrc"))
        #expect(!sent.contains(".vscode"))
        for fixed in [".git/hooks", ".git/config", ".claude"] { #expect(sent.contains(fixed)) }
        #expect(sent.count == RunCoordinator.directProtectedPaths.count - 2)
    }

    @Test func theFixedPathsSurviveAnyAllowedList() {
        let sent = ProjectAllowedPaths.sent(
            all: RunCoordinator.directProtectedPaths,
            allowed: RunCoordinator.directProtectedPaths)
        #expect(sent == [".git/hooks", ".git/config", ".claude"])
    }

    /// A live copy of a cluster run asks for the same files as the Direct mount protects. `.git` is one thing there.
    @Test func aLiveCopyKnowsTheSameFilesThatStartAProgram() throws {
        let text = try String(
            contentsOf: AgentStartGolden.root.appendingPathComponent("go/files/live/starters.txt"),
            encoding: .utf8)
        let here = RunCoordinator.directProtectedPaths.filter { !$0.hasPrefix(".git/") }
        #expect(text.split(whereSeparator: \.isNewline).map(String.init) == here)
    }
}
