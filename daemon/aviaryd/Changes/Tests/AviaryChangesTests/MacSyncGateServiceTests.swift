import AviaryKit
import AviaryStorage
import AviaryWorkspace
import Foundation
import GRDB
import Synchronization
import Testing

@testable import AviaryChanges

// Stage E review, S1: the Mac sync of a run and the change service's Undo of a live apply. The
// watcher runs on the fixture's temporary folders and shares the service's gate; a pass is
// forced before every SafeFS call of the Undo, so one runs between the project write and the
// base's move. Nothing reads the real `~/.aviary` or Application Support.

private final class StepTimer: MacCopyTimer, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [@Sendable () -> Void] = []
    func now() -> Double { 0 }
    func after(_ seconds: Double, _ work: @escaping @Sendable () -> Void) {
        lock.withLock { waiting.append(work) }
    }
    func fire(_ watcher: MacCopyWatcher) {
        let work = lock.withLock {
            let list = waiting
            waiting = []
            return list
        }
        for item in work { item() }
        watcher.waitIdle()
    }
}

@Suite(.serialized) struct MacSyncGateServiceTests {
    private let vm: VMID = "vm-001"

    /// Security negative test: an Undo of a live apply with the sync running never lets a pass
    /// bring the restored Mac file over the agent's file in the workspace.
    @Test(.enabled(if: ServiceFixture.helperBuilt))
    func anUndoOfALiveApplyKeepsTheAgentsFileInTheWorkspace() async throws {
        let watcherBox = Mutex<MacCopyWatcher?>(nil)
        let timer = StepTimer()
        let undoing = Mutex(false)
        let passes = Mutex(0)
        let project = Mutex("")
        let force = FaultPoint { _, _ in
            guard undoing.withLock({ $0 }), let watcher = watcherBox.withLock({ $0 }) else {
                return nil
            }
            watcher.note(eventPath: project.withLock { $0 } + "/a.txt")
            watcher.waitIdle()
            timer.fire(watcher)
            passes.withLock { $0 += 1 }
            return nil
        }
        let f = try await ServiceFixture(
            faults: ApplyFaults(safeFS: force, undoSafeFS: force), helper: true)
        project.withLock { $0 = f.project }
        let run = f.run
        let vm = vm
        try await f.database.write { db in
            try db.execute(
                sql: "UPDATE runs SET state = 'running', vmId = ? WHERE id = ?",
                arguments: [vm.rawValue, run.rawValue])
        }
        let head = try f.data.shareWorkspace(vm).path
        try FileManager.default.createDirectory(atPath: head, withIntermediateDirectories: true)
        await f.service.setLiveGap(.zero)
        for side in [f.baseline, f.project, head] { f.put("a.txt", "base\n", in: side) }
        f.put("a.txt", "agent\n", in: head)
        f.service.applyGate.turnBegan(run: run)
        f.service.applyGate.turnEnded(run: run)
        f.service.applyGate.turnNumbered(run: run, turn: 1)
        #expect(await f.service.refreshLive(run: run, turn: 1) == nil)
        let live = try #require(
            try await f.service.changeSets(run: run).first { $0.changeSet.isLive })
        let applied = try await f.service.apply(
            ApplyChangesRequest(
                runId: run.rawValue, changeSetId: live.changeSet.id, selections: ["a.txt"],
                resolutions: [:], liveTurn: 1))
        #expect(applied.status == .applied && f.read("a.txt") == "agent\n")

        let watcher = MacCopyWatcher(
            runId: run,
            folders: [
                MacCopyFolder(
                    mac: f.project, baseline: URL(fileURLWithPath: f.baseline),
                    workspace: URL(fileURLWithPath: head))
            ],
            exclusions: Exclusions(extraPatterns: []), timer: timer,
            gate: f.service.macSyncGate, sink: { _ in })
        try watcher.start(watchFileSystem: false)
        defer { watcher.stop() }
        watcherBox.withLock { $0 = watcher }
        undoing.withLock { $0 = true }
        let undo = try await f.service.undo(ApplyRef(runId: run.rawValue, applyId: applied.applyId))
        undoing.withLock { $0 = false }
        #expect(undo.status == .undone && f.read("a.txt") == "base\n")
        #expect(passes.withLock { $0 } > 0)
        #expect(!f.service.macSyncGate.isHeld(run))
        // The passes left for after the Undo find the baseline equal to the Mac.
        watcher.note(eventPath: f.project + "/a.txt")
        watcher.waitIdle()
        timer.fire(watcher)
        let text = FileManager.default.contents(atPath: head + "/a.txt").map {
            String(decoding: $0, as: UTF8.self)
        }
        #expect(text == "agent\n")
        #expect(watcher.notice().conflicts.isEmpty && watcher.notice().synced == 0)
    }
}
