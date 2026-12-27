import AviaryKit
import AviaryStorage
import AviaryVM
import AviaryWorkspace
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// A run marked to keep running comes back after a restart of the
/// daemon, once, and never more open or against the person's stop.
@Suite struct RunRestartTests {
    static let config: FrozenRunConfig = {
        var config = FrozenRunConfig(configHash: "hash-1")
        config.keepRunning = true
        config.restartRule = "after-restart"
        return config
    }()

    static func world(
        sleep: (@Sendable (Duration) async throws -> Void)? = nil,
        now: (@Sendable () -> EpochMicroseconds)? = nil
    ) -> World {
        let w = World(
            persist: ["~/.claude"], sleep: sleep, resumeArgs: ["--resume", "{session}"],
            continueArgs: ["--continue"], now: now)
        w.config.set(config)
        return w
    }

    /// The row a real start writes, taken out of the store again.
    static func template(_ w: World) async throws -> Run {
        var request = w.request(arguments: [])
        request.detached = true
        let started = try await w.coordinator.start(request)
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
        let row = try #require(w.records.run(started.runId))
        #expect(!row.keepRunning, "an agent that exits ends the mark")
        w.records.forget(started.runId)
        return row
    }

    /// Puts a run into the store as a daemon that died left it, with its VM's disk.
    @discardableResult
    static func leave(
        _ w: World, _ template: Run, vm: Int?, disk: Bool = true,
        _ edit: (inout Run) -> Void = { _ in }
    ) throws -> Run {
        var run = template
        run.id = RunID(generator: RunCoordinator.idGenerator)
        run.state = .running
        run.startedAt = 1
        run.endedAt = nil
        run.exitCode = nil
        run.keepRunning = true
        run.restartRule = "after-restart"
        run.vmId = vm.flatMap { VMID(number: $0) }
        edit(&run)
        w.records.seed(run)
        if let id = run.vmId {
            let share = w.root.appendingPathComponent("vms/\(id.rawValue)/share/workspace")
            try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
            if disk { w.vms.disks.withLock { _ = $0.insert(id) } }
        }
        return run
    }

    /// The start of a new daemon.
    static func boot(_ w: World) async throws {
        try await w.coordinator.recover()
        await w.coordinator.restartKept()
        await w.coordinator.restartsEnded()
    }

    static func live(_ w: World) -> [Run] {
        w.records.runs.filter { $0.state == .running }.sorted { $0.id.rawValue < $1.id.rawValue }
    }

    static func end(_ w: World) async throws {
        for run in live(w) { try await w.coordinator.stop(run.id) }
    }

    /// Waits for `done`, for a bounded number of short sleeps, so a fault fails and never hangs.
    static func until(_ done: @Sendable () -> Bool) async throws {
        for _ in 0..<6000 where !done() { try await Task.sleep(for: .milliseconds(5)) }
        try #require(done())
    }

    static func notes(_ w: World, _ id: RunID) async -> String {
        await w.coordinator.notes(for: id).joined(separator: "\n")
    }

    // MARK: Coming back

    @Test func aKeptRunComesBackFromItsDiskWithoutTheSavedStateOverIt() async throws {
        let w = Self.world()
        // The project has a saved state, older than the disk.
        w.vms.script.withLock {
            $0.collectFrames = RunResumeTests.frames([
                ".claude/projects/-work/\(RunResumeTests.session).jsonl"
            ])
        }
        let old = try Self.leave(w, try await Self.template(w), vm: 901)
        try await Self.boot(w)

        let new = try #require(Self.live(w).first)
        #expect(Self.live(w).count == 1 && new.resumeOf == old.id.rawValue)
        #expect(new.keepRunning && new.restartRule == "after-restart" && new.restartCount == 1)
        #expect(new.restartWindowStart != nil)
        let before = try #require(w.records.run(old.id))
        #expect(before.state == .interrupted && !before.keepRunning && !before.vmDiskKept)
        #expect(w.vms.keptCalls.withLock { $0 } == [[old.id]])
        #expect(
            w.vms.takeOvers.withLock { $0.last }
                == KeptDisk(vm: try #require(old.vmId), run: old.id))
        #expect(try RunResumeTests.argv(w, new.id) == ["claude", "--continue"])
        let vm = try #require(new.vmId)
        #expect(w.vms.channels(vm)?.bulkOpens.contains(.toGuest) == false)
        #expect(await Self.notes(w, old.id).contains("Continued in run \(new.id.rawValue)"))
        #expect(await Self.notes(w, new.id).contains("Continues run \(old.id.rawValue)"))
        #expect(w.records.restarts.withLock { $0.count } == 2)
        // The old VM's folder went; the mark and the disk were set before the sweep.
        #expect(!w.entries("vms").contains(try #require(old.vmId).rawValue))
        let marked = try #require(w.log.index(of: "records.diskKept.true"))
        #expect(marked < (try #require(w.log.index(of: "vms.recover"))))
        try await Self.end(w)
    }

    /// The base beside the old disk is the base of the run that goes on from it. Without it
    /// the two changes would stand one after the other, and the first line twice.
    @Test func aRunOnAKeptDiskJoinsByTheBaseOfThatDisk() async throws {
        let w = World(
            persist: ["~/.claude"], resumeArgs: ["--resume", "{session}"],
            continueArgs: ["--continue"], context: RunStateTests.memoryContext)
        w.config.set(Self.config)
        let path = ".claude/projects/web/memory/a.md"
        w.vms.script.withLock { $0.collectFrames = RunStateTests.frames([(path, "1\n2\n3\n")]) }
        let template = try await Self.template(w)
        let old = try Self.leave(w, template, vm: 901)
        let vm = try #require(old.vmId)
        let store = try #require(w.workspaces.agentStates)
        try FileManager.default.createDirectory(
            atPath: store.storageRoot + "/vms/" + vm.rawValue, withIntermediateDirectories: true)
        guard
            case .ready(let given) = try store.load(
                projectID: old.projectId, agentID: old.agentId, persist: ["~/.claude"],
                memoryPaths: [".claude/projects"])
        else { throw AviaryError(.internal, message: "no state") }
        store.keepBase(given.base, vm: vm.rawValue)
        // Another run saves while the disk waits.
        let save = try store.beginSave(
            projectID: old.projectId, agentID: old.agentId, persist: ["~/.claude"],
            base: given.base, memoryPaths: [".claude/projects"], runID: "run_other")
        try save.file(.init(path: path, mode: 0o600, byteCount: 8))
        try save.bytes(Data("ONE\n2\n3\n".utf8))
        try save.finish(count: 1, totalBytes: 8)

        w.vms.script.withLock { $0.collectFrames = RunStateTests.frames([(path, "1\n2\nTHREE\n")]) }
        try await Self.boot(w)
        try await Self.end(w)
        let new = try #require(w.records.runs.first { $0.resumeOf == old.id.rawValue })
        _ = await w.coordinator.end(of: new.id)
        guard
            case .ready(let stored) = try store.load(
                projectID: old.projectId, agentID: old.agentId, persist: ["~/.claude"])
        else { throw AviaryError(.internal, message: "no state") }
        var text = ""
        try stored.send {
            if case .bytes(let data) = $0 { text += String(decoding: data, as: UTF8.self) }
        }
        #expect(text == "ONE\n2\nTHREE\n")
    }

    @Test func twoKeptRunsBothComeBack() async throws {
        let w = Self.world()
        let template = try await Self.template(w)
        let one = try Self.leave(w, template, vm: 901)
        let two = try Self.leave(w, template, vm: 902)
        try await Self.boot(w)
        #expect(Self.live(w).map(\.resumeOf) == [one.id.rawValue, two.id.rawValue])
        try await Self.end(w)
    }

    @Test func aRefusedDiskFallsBackOnceToAnOrdinaryResume() async throws {
        let w = Self.world()
        w.vms.script.withLock {
            $0.collectFrames = RunResumeTests.frames([
                ".claude/projects/-work/\(RunResumeTests.session).jsonl"
            ])
        }
        let template = try await Self.template(w)
        w.vms.failTakeOver.withLock {
            $0 = AviaryError(.invalidState, message: "Its image is another one.")
        }
        let old = try Self.leave(w, template, vm: 901)
        try await Self.boot(w)
        let new = try #require(Self.live(w).first)
        #expect(w.vms.takeOvers.withLock { $0.map { $0 != nil } } == [false, true, false])
        #expect(
            try RunResumeTests.argv(w, new.id) == ["claude", "--resume", RunResumeTests.session])
        #expect(w.vms.channels(try #require(new.vmId))?.bulkOpens.contains(.toGuest) == true)
        #expect(await Self.notes(w, new.id).contains("another one"))
        #expect(new.keepRunning && w.records.run(old.id)?.keepRunning == false)
        try await Self.end(w)
    }

    // MARK: The person's word (negative)

    @Test(arguments: ["never", "rule-of-a-later-version"])
    func anotherRuleNeverComesBack(_ rule: String) async throws {
        let w = Self.world()
        let old = try Self.leave(w, try await Self.template(w), vm: 901) { $0.restartRule = rule }
        try await Self.boot(w)
        #expect(Self.live(w).isEmpty && w.records.run(old.id)?.keepRunning == false)
        #expect(w.vms.keptCalls.withLock { $0 } == [[]])
    }

    @Test func theDesktopRunIsIgnored() async throws {
        let w = Self.world()
        try Self.leave(w, try await Self.template(w), vm: 901) { $0.title = DesktopRun.label }
        try await Self.boot(w)
        #expect(Self.live(w).isEmpty)
    }

    @Test func aRunThePersonStopsStaysEndedAndTheDaemonsStopKeepsIt() async throws {
        for person in [true, false] {
            let w = Self.world()
            var request = w.request(arguments: [])
            request.detached = true
            let started = try await w.coordinator.start(request)
            #expect(w.records.run(started.runId)?.keepRunning == true)
            if person {
                try await w.coordinator.stop(started.runId)
            } else {
                await w.coordinator.stopRestarts()
                try await w.coordinator.stopForShutdown(started.runId)
            }
            let row = try #require(w.records.run(started.runId))
            #expect(row.state == .interrupted)
            #expect(row.keepRunning == !person && row.vmDiskKept == !person)
            #expect(w.entries("vms").isEmpty == person, "the disk's folder")
        }
    }

    /// A run that waits for its restart can still be stopped or deleted; the disk goes too.
    @Test func aWaitingRunThatIsStoppedOrDeletedNeverComesBack() async throws {
        for stopped in [true, false] {
            let w = Self.world()
            let old = try Self.leave(w, try await Self.template(w), vm: 901)
            try await w.coordinator.recover()
            #expect(w.records.run(old.id)?.vmDiskKept == true)
            if stopped {
                try await w.coordinator.stop(old.id)
            } else {
                w.records.forget(old.id)
                await w.coordinator.runDeleted(old.id)
            }
            await w.coordinator.restartKept()
            await w.coordinator.restartsEnded()
            #expect(Self.live(w).isEmpty && w.entries("vms").isEmpty)
        }
    }

    /// The stop comes while the new run starts: neither run of the chain is left marked.
    @Test func aStopOfTheNewRunWhileItStartsEndsTheChain() async throws {
        let w = Self.world()
        let old = try Self.leave(w, try await Self.template(w), vm: 901)
        try await w.coordinator.recover()
        w.vms.waitForMemory.withLock { $0 = true }
        await w.coordinator.restartKept()
        try await Self.until { w.vms.takeOvers.withLock { $0.count } == 2 }
        let new = try #require(w.records.runs.first { $0.resumeOf == old.id.rawValue })
        let coordinator = w.coordinator
        let stop = Task { try? await coordinator.stop(new.id) }
        try? await Self.until { w.records.run(new.id)?.keepRunning == false }
        w.vms.waitForMemory.withLock { $0 = false }
        await stop.value
        await w.coordinator.restartsEnded()
        #expect(try await w.records.keptRuns().isEmpty && Self.live(w).isEmpty)
    }

    /// A resume by hand takes the chain over: its later stop is final.
    @Test func aResumeByHandTakesTheMarkOffTheOldRun() async throws {
        let w = Self.world()
        w.vms.script.withLock {
            $0.collectFrames = RunResumeTests.frames([
                ".claude/projects/-work/\(RunResumeTests.session).jsonl"
            ])
        }
        let old = try Self.leave(w, try await Self.template(w), vm: 901)
        try await w.coordinator.recover()
        var request = w.request(arguments: [])
        request.resumeOf = old.id.rawValue
        let new = try await w.coordinator.start(request)
        #expect(w.records.run(old.id)?.keepRunning == false)
        try await w.coordinator.stop(new.runId)
        await w.coordinator.restartKept()
        await w.coordinator.restartsEnded()
        #expect(Self.live(w).isEmpty)
    }

    // MARK: Refusals (negative)

    @Test func anotherProjectFolderIsRefused() async throws {
        let w = Self.world()
        let old = try Self.leave(w, try await Self.template(w), vm: 901) { run in
            var facts = RunStartFacts(run)!
            facts.file += 1
            run.stats = facts.stats
        }
        try await Self.boot(w)
        #expect(Self.live(w).isEmpty && w.records.run(old.id)?.keepRunning == false)
        #expect(await Self.notes(w, old.id).contains("is not the one the run had"))
    }

    @Test func argumentsThatAreNotStoredAreRefused() async throws {
        let w = Self.world()
        let old = try Self.leave(w, try await Self.template(w), vm: 901) { run in
            var facts = RunStartFacts(run)!
            facts.hasArguments = true
            run.stats = facts.stats
        }
        let unknown = try Self.leave(w, w.records.run(old.id)!, vm: 902) { $0.stats = nil }
        try await Self.boot(w)
        #expect(Self.live(w).isEmpty)
        #expect(await Self.notes(w, old.id).contains("arguments"))
        #expect(await Self.notes(w, unknown.id).contains("not known"))
    }

    @Test func aPolicyThatTakesTheMarkAwayWins() async throws {
        let w = Self.world()
        let old = try Self.leave(w, try await Self.template(w), vm: 901)
        var locked = Self.config
        locked.keepRunning = false
        w.config.set(locked)
        try await Self.boot(w)
        #expect(Self.live(w).isEmpty)
        #expect(await Self.notes(w, old.id).contains("policy"))
    }

    /// The run's columns are checked whatever the configuration's hash says.
    @Test func aMoreOpenNetworkOrMountIsRefused() async throws {
        for open in [true, false] {
            let w = Self.world()
            try Self.leave(w, try await Self.template(w), vm: 901) { $0.networkMode = .blocked }
            var config = Self.config
            if open { config.networkMode = .open } else { config.filesystemMode = .direct }
            w.config.set(config)
            try await Self.boot(w)
            #expect(Self.live(w).isEmpty)
        }
    }

    @Test func aRunWhoseWorkCouldNotBeSavedIsRefused() async throws {
        let w = Self.world()
        let old = try Self.leave(w, try await Self.template(w), vm: 901)
        w.workspaces.failFinish.withLock { $0 = AviaryError(.internal, message: "no") }
        try await Self.boot(w)
        #expect(Self.live(w).isEmpty)
        #expect(await Self.notes(w, old.id).contains(RunCoordinator.workNotSaved))
        #expect(w.entries("vms") == ["vm-901"], "the work stays for the sweep")
    }

    // MARK: Limits

    @Test func theSixthRestartInTenMinutesIsRefused() async throws {
        let minute: EpochMicroseconds = 60_000_000
        for (count, start, comesBack) in [
            (4, 0, true), (5, 0, false), (5, -10 * minute, true), (5, 60 * minute, false),
        ] {
            let base: EpochMicroseconds = 1_000_000_000_000
            let w = Self.world(now: { base })
            let old = try Self.leave(w, try await Self.template(w), vm: 901) {
                $0.restartCount = count
                $0.restartWindowStart = base + start
            }
            try await Self.boot(w)
            #expect(Self.live(w).count == (comesBack ? 1 : 0), "\(count) \(start)")
            if comesBack {
                #expect(Self.live(w).first?.restartCount == (count == 4 ? 5 : 1))
            } else {
                #expect(await Self.notes(w, old.id).contains("restarted too often"))
                #expect(w.records.run(old.id)?.keepRunning == false)
            }
            try await Self.end(w)
        }
    }

    @Test func belowFiveGigabytesTheRunWaitsAndIsTriedAgain() async throws {
        let waits = Mutex(0)
        let box = Mutex<FreeSpaceBox?>(nil)
        let w = Self.world(sleep: { time in
            guard time == RunCoordinator.restartDiskWait else {
                return try await Task.sleep(for: time)
            }
            // The second wait ends with room again.
            if waits.withLock({
                $0 += 1
                return $0
            }) == 2 {
                box.withLock { $0 }?.withLock { $0 = 50 << 30 }
            }
        })
        box.withLock { $0 = w.free }
        let old = try Self.leave(w, try await Self.template(w), vm: 901)
        w.free.withLock { $0 = (5 << 30) - 1 }
        try await Self.boot(w)
        #expect(waits.withLock { $0 } == 2)
        #expect(Self.live(w).count == 1 && Self.live(w).first?.restartCount == 1)
        let said = w.records.restarts.withLock { $0 }
        #expect(said.filter { $0.hasSuffix(RunCoordinator.waitsForDisk) }.count == 1)
        #expect(await Self.notes(w, old.id).contains("waiting for disk space"))
        try await Self.end(w)
    }

    // MARK: A crash at each step

    enum Step: CaseIterable {
        case beforeTheNewRun, newRunStored, markMoved, diskMoved, running
    }

    /// The store as a crash at `step` leaves it. The next start brings back exactly one run,
    /// from the disk where it is, and one mark is left.
    @Test(arguments: Step.allCases)
    func aCrashAtAnyStepLeavesOneRunAndOneMark(_ step: Step) async throws {
        let w = Self.world()
        let template = try await Self.template(w)
        let marked = step == .beforeTheNewRun || step == .newRunStored
        let moved = step == .diskMoved || step == .running
        let old = try Self.leave(w, template, vm: 901, disk: !moved) {
            $0.state = .interrupted
            $0.endedAt = 2
            $0.keepRunning = marked
            $0.vmDiskKept = step != .running
        }
        var disk = KeptDisk(vm: try #require(old.vmId), run: old.id)
        if step != .beforeTheNewRun {
            let new = try Self.leave(w, template, vm: moved ? 902 : nil) {
                $0.state = step == .running ? .running : .starting
                $0.startedAt = step == .running ? 3 : nil
                $0.resumeOf = old.id.rawValue
                $0.keepRunning = !marked
            }
            if moved { disk = KeptDisk(vm: try #require(new.vmId), run: new.id) }
        }
        try await Self.boot(w)
        #expect(Self.live(w).count == 1)
        #expect(w.vms.takeOvers.withLock { $0.last } == disk)
        #expect(try await w.records.keptRuns().map(\.id) == Self.live(w).map(\.id))
        try await Self.end(w)
        #expect(try await w.records.keptRuns().isEmpty)
    }

    /// The daemon stops while a run comes back: the mark stays, on one run.
    @Test func aShutdownDuringARestartKeepsOneMark() async throws {
        let w = Self.world()
        try Self.leave(w, try await Self.template(w), vm: 901)
        try await w.coordinator.recover()
        w.vms.waitForMemory.withLock { $0 = true }
        await w.coordinator.restartKept()
        try await Self.until { w.vms.takeOvers.withLock { $0.count } == 2 }
        await w.coordinator.stopRestarts()
        let id = try #require(await w.coordinator.activeRuns.first)
        let coordinator = w.coordinator
        let stop = Task { try? await coordinator.stopForShutdown(id) }
        w.vms.waitForMemory.withLock { $0 = false }
        await stop.value
        await w.coordinator.restartsEnded()
        #expect(Self.live(w).isEmpty)
        let kept = try await w.records.keptRuns()
        #expect(kept.count == 1 && kept.first?.vmDiskKept == true)
    }
}
