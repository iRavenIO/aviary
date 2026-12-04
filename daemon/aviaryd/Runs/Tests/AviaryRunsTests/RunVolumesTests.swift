import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// Ruling L5: the further folders are checked before the VM boots, cloned beside the workspace
/// and sent in `configureRun` to a guest of protocol 4.
@Suite struct RunVolumesTests {
    static let paths = ["/Users/dev/shared/lib", "/Volumes/data/ref"]

    static func world(protocolNumber: Int = GuestProtocol.current) -> World {
        let w = World()
        w.config.set(FrozenRunConfig(configHash: "h", volumes: paths))
        w.vms.onStart.withLock { slot in
            slot = { channels in channels.helloProtocol.withLock { $0 = protocolNumber } }
        }
        return w
    }

    @Test func theVolumesReachConfigureRun() async throws {
        let w = Self.world()
        _ = try await w.startRunning()
        let channels = try #require(w.vms.firstChannels)
        guard case .configureRun(let configure)? = channels.sent.first else {
            Issue.record("expected configureRun")
            return
        }
        #expect(
            configure.volumes == [
                RunVolume(subpath: "volumes/1", mountPath: Self.paths[0]),
                RunVolume(subpath: "volumes/2", mountPath: Self.paths[1]),
            ])
        // The check comes before the VM boots, the clone after the workspace.
        let check = try #require(w.log.index(of: "workspaces.checkVolumes"))
        let start = try #require(w.log.index(of: "vms.start"))
        let build = try #require(w.log.index(of: "workspaces.build"))
        let clone = try #require(w.log.index(of: "workspaces.buildVolumes"))
        #expect(check < start && build < clone)
        w.agentExits()
    }

    @Test func noVolumesMeansNoCheckAndNoField() async throws {
        let w = World()
        _ = try await w.startRunning()
        #expect(!w.log.has("workspaces.checkVolumes"))
        #expect(!w.log.has("workspaces.buildVolumes"))
        let channels = try #require(w.vms.firstChannels)
        guard case .configureRun(let configure)? = channels.sent.first else {
            Issue.record("expected configureRun")
            return
        }
        #expect(configure.volumes.isEmpty)
        w.agentExits()
    }

    /// Security negative test: a refused folder stops the start before any VM boots, with the
    /// refusal's own words, and leaves no run folder.
    @Test func aRefusedFolderStopsTheStartBeforeTheVMBoots() async throws {
        let w = Self.world()
        let refusal = AviaryError(
            .shareRefused,
            message: "The further folder /Users/dev/proj/x (run.filesystem.volumes) can't be "
                + "shared: it lies inside the project folder.")
        w.workspaces.failCheckVolumes.withLock { $0 = refusal }
        await #expect(throws: refusal) { _ = try await w.startRunning() }
        #expect(!w.log.has("vms.start"))
        #expect(!w.log.has("workspaces.buildVolumes"))
        #expect(w.entries("runs").isEmpty)
    }

    /// A failed clone fails the start; the VM's folder and the run's folder go.
    @Test func aFailedCloneLeavesNothingBehind() async throws {
        let w = Self.world()
        w.workspaces.failBuildVolumes.withLock {
            $0 = AviaryError(.shareRefused, message: "changed identity")
        }
        await #expect(throws: AviaryError.self) { _ = try await w.startRunning() }
        #expect(w.log.has("workspaces.discardVM"))
        #expect(w.log.has("workspaces.discardRun"))
        #expect(w.entries("runs").isEmpty)
        #expect(w.entries("vms").isEmpty)
    }

    /// Security negative test: a guest of protocol 3 can't bind further folders, so the start
    /// fails with the rebuild message and `configureRun` is never sent.
    @Test func aProtocolThreeGuestIsRefusedWithVolumes() async throws {
        let w = Self.world(protocolNumber: 3)
        await #expect(
            throws: AviaryError(.invalidState, message: GuestProtocol.noVolumesMessage)
        ) { _ = try await w.startRunning() }
        let sent = w.vms.firstChannels?.sent ?? []
        #expect(!sent.contains { if case .configureRun = $0 { true } else { false } })
    }

    /// A guest of protocol 3 still runs a run without further folders.
    @Test func aProtocolThreeGuestRunsWithoutVolumes() async throws {
        let w = World()
        w.vms.onStart.withLock { slot in
            slot = { channels in channels.helloProtocol.withLock { $0 = 3 } }
        }
        _ = try await w.startRunning()
        w.agentExits()
    }

    /// Review M2: the volume build gets what the workspace build copied, for one copy limit.
    @Test func theVolumeBuildGetsTheWorkspacesCopiedBytes() async throws {
        let w = Self.world()
        w.workspaces.outcome.withLock { $0.copiedBytes = 123_456 }
        _ = try await w.startRunning()
        #expect(w.workspaces.volumesCopiedBytes.withLock { $0 } == 123_456)
        w.agentExits()
    }

    /// Review L6: when the workspace can't be moved out, the VM folder is kept for the sweep,
    /// but the clones of the further folders are deleted.
    @Test func aKeptVMFolderLosesItsVolumes() async throws {
        let w = Self.world()
        let started = try await w.startRunning()
        let vm = try #require(w.records.run(started.runId)?.vmId)
        #expect(w.entries("vms/\(vm.rawValue)/share").contains("volumes"))
        w.workspaces.failFinish.withLock { $0 = AviaryError(.shareRefused, message: "link") }
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
        #expect(w.log.has("workspaces.discardVolumes"))
        #expect(w.entries("vms/\(vm.rawValue)/share").contains("workspace"))
        #expect(!w.entries("vms/\(vm.rawValue)/share").contains("volumes"))
    }
}
