import AviaryKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// A checkpointing fake that only records the calls about the live change record and the
/// single-root list.
final class LiveRecordCheckpoints: RunCheckpointing {
    struct Calls: Sendable {
        var starts: [[String]] = []
        var ends: [Bool] = []
        var directEnds = 0
    }
    let calls = Mutex(Calls())
    let failStart: Bool

    init(failStart: Bool = false) { self.failStart = failStart }

    func capture(
        run: RunID, vm: VMID, stopped: Bool, vmStopped: Bool, cause: String?,
        guestProtocol: Int?,
        send: @escaping @Sendable (HostControlMessage) async throws(AviaryError) -> Void,
        messages: AsyncStream<GuestControlMessage>
    ) async -> [String] { [] }
    func makeChangeSet(run: RunID) async -> [String] { [] }
    func recover(run: RunID) async -> [String] { [] }
    func directEnd(run: RunID, projectRoot: URL) async -> [String] {
        calls.withLock { $0.directEnds += 1 }
        return []
    }
    func directRootsStart(run: RunID, roots: [URL]) async -> String? {
        calls.withLock { $0.starts.append(roots.map(\.path)) }
        return failStart
            ? "No record of the changes: the shared folders could not be watched." : nil
    }
    func directRootsEnd(run: RunID, report: Bool) async -> [String] {
        calls.withLock { $0.ends.append(report) }
        return report ? ["Shared folders: 0 files changed (no undo for this run)."] : []
    }
}

/// Desktop SSH plan, section 9.3: the live record starts and stops with a run of several roots.
@Suite(.serialized) struct DesktopLiveRecordWiringTests {
    private func world(_ home: DesktopRunTests.Home, _ fake: LiveRecordCheckpoints) -> World {
        let w = World(
            checkpoints: fake, sshPublicKey: { RunSSHTests.key },
            desktop: DesktopRunTests.setup(home), projectPath: home.path + "/Documents")
        var config = FrozenRunConfig(configHash: "hash-1")
        config.filesystemMode = .direct
        w.config.set(config)
        w.vms.onStart.withLock { slot in
            slot = { channels in
                channels.helloProtocol.withLock { $0 = GuestProtocol.firstSSHProtocol }
            }
        }
        return w
    }

    private func finish(_ w: World, _ id: RunID) async {
        for guest in w.vms.firstChannels?.sshGuests.withLock({ $0 }) ?? [] { Darwin.close(guest) }
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    @Test func theRecordStartsWithTheRunAndEndsWithItsList() async throws {
        let home = try DesktopRunTests.Home(folders: ["Sites", "Documents"])
        let fake = LiveRecordCheckpoints()
        let w = world(home, fake)
        let id = try await w.coordinator.ensureDesktopRun()
        let starts = fake.calls.withLock { $0.starts }
        #expect(starts.count == 1)
        #expect(starts.first?.count == 2)
        #expect(fake.calls.withLock { $0.ends }.isEmpty)
        await finish(w, id)
        #expect(fake.calls.withLock { $0.ends } == [true])
        #expect(fake.calls.withLock { $0.directEnds } == 0)
        let notes = await w.coordinator.notes(for: id)
        #expect(notes.contains { $0.contains("no undo for this run") }, "\(notes)")
    }

    /// Negative: a record that could not start is said, and the run still starts and ends.
    @Test func aRecordThatCannotStartIsSaid() async throws {
        let home = try DesktopRunTests.Home(folders: ["Documents"])
        let fake = LiveRecordCheckpoints(failStart: true)
        let w = world(home, fake)
        let id = try await w.coordinator.ensureDesktopRun()
        let notes = await w.coordinator.notes(for: id)
        #expect(notes.contains { $0.contains("could not be watched") }, "\(notes)")
        await finish(w, id)
        // The record is stopped whatever happened.
        #expect(fake.calls.withLock { $0.ends }.count == 1)
    }

    /// The single-root Direct run of W keeps its own snapshot and list, and no record.
    @Test func aSingleRootDirectRunIsUntouched() async throws {
        let fake = LiveRecordCheckpoints()
        let w = World(checkpoints: fake)
        w.config.set(FrozenRunConfig(filesystemMode: .direct, configHash: "h"))
        w.vms.onStart.withLock { slot in
            slot = { channels in
                channels.helloProtocol.withLock { $0 = GuestProtocol.current }
            }
        }
        let started = try await w.startRunning()
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
        let calls = fake.calls.withLock { $0 }
        #expect(calls.starts.isEmpty)
        #expect(calls.ends.isEmpty)
        #expect(calls.directEnds == 1)
    }
}
