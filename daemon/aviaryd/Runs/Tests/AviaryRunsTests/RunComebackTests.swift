import AviaryGateway
import AviaryKit
import AviaryStorage
import AviaryVM
import AviaryWorkspace
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// With `always` a run comes back after its agent ended or its VM
/// crashed, never after an end somebody asked for; and what a kept run does while it lives.
@Suite struct RunComebackTests {
    typealias R = RunRestartTests

    /// The waits between tries, in seconds. A wait of the restart returns at once, or, with
    /// `hold`, only when it is cancelled.
    final class Waits: Sendable {
        let seen = Mutex<[Int]>([])
        let hold = Mutex(false)
        static let known: Set<Int> = [5, 10, 20, 40]

        func sleep(_ time: Duration) async throws {
            let seconds = Int(time.components.seconds)
            guard Self.known.contains(seconds), time == .seconds(seconds) else {
                return try await Task.sleep(for: time)
            }
            seen.withLock { $0.append(seconds) }
            if hold.withLock({ $0 }) { try await Task.sleep(for: .seconds(3600)) }
        }
    }

    static func world(rule: String = "always", waits: Waits = Waits()) -> World {
        // The limit of a save is none of the restart's waits.
        let w = World(
            persist: ["~/.claude"], stateTransfer: .seconds(9),
            sleep: { try await waits.sleep($0) }, resumeArgs: ["--resume", "{session}"],
            continueArgs: ["--continue"], now: { 1_000_000_000_000 })
        var config = R.config
        config.restartRule = rule
        w.config.set(config)
        return w
    }

    static func start(_ w: World) async throws -> Run {
        var request = w.request(arguments: [])
        request.detached = true
        let run = try await w.coordinator.start(request).runId
        return try disk(w, run)
    }

    /// The VM of `id` keeps a disk when it stops, as the real one does.
    @discardableResult
    static func disk(_ w: World, _ id: RunID) throws -> Run {
        let run = try #require(w.records.run(id))
        let vm = try #require(run.vmId)
        w.vms.disks.withLock { _ = $0.insert(vm) }
        return run
    }

    static func exits(_ w: World, _ run: Run, code: Int = 0) throws {
        let vm = try #require(run.vmId)
        let channels = try #require(w.vms.channels(vm))
        channels.post(.agentExited(AgentExited(code: code, signal: 0)))
        w.relays.handlers.withLock { $0 }?.exitDelivered(code, 0)
    }

    /// The run that continues `id`, once it is Running.
    static func next(_ w: World, _ id: RunID) async throws -> Run {
        try await R.until { R.live(w).contains { $0.resumeOf == id.rawValue } }
        return try disk(w, try #require(R.live(w).first { $0.resumeOf == id.rawValue }).id)
    }

    /// The run ended and nothing of it comes back.
    static func expectOver(_ w: World, _ id: RunID, _ why: Comment? = nil) async throws {
        _ = await w.coordinator.end(of: id)
        await w.coordinator.restartsEnded()
        #expect(R.live(w).isEmpty, why)
        #expect(!w.records.runs.contains { $0.resumeOf == id.rawValue && $0.vmId != nil }, why)
        #expect(try await w.records.keptRuns().isEmpty, why)
        #expect(await !R.notes(w, id).contains("started again as"), why)
    }

    // MARK: Ends that must not bring the run back (negative)

    enum Ending: CaseIterable {
        case anotherRule, personsStop, markOff, terminalFailed, guestBrokeProtocol, vmNotStopped
    }

    @Test(arguments: Ending.allCases)
    func anEndSomebodyOrSomethingElseMadeIsFinal(_ ending: Ending) async throws {
        let w = Self.world(rule: ending == .anotherRule ? "after-restart" : "always")
        let run = try await Self.start(w)
        switch ending {
        case .anotherRule: try Self.exits(w, run)
        case .personsStop: try await w.coordinator.stop(run.id)
        case .markOff:
            try await w.records.clearKept(run.id)
            try Self.exits(w, run)
        case .terminalFailed: w.relays.handlers.withLock { $0 }?.failed("The terminal broke.")
        case .guestBrokeProtocol: w.vms.channels(try #require(run.vmId))?.post(.ready)
        case .vmNotStopped:
            w.vms.failStop.withLock { $0 = AviaryError(.internal, message: "It runs on.") }
            try Self.exits(w, run)
        }
        try await Self.expectOver(w, run.id, "\(ending)")
    }

    enum GatewayEnd: CaseIterable { case withTheVM, beforeTheAgent, whileTheAgentEnds }

    /// The gateway failed closed. Its event may come after the VM's stop, or when the agent has
    /// ended already and the run waits for its terminal.
    @Test(arguments: GatewayEnd.allCases)
    func aGatewayThatEndedIsFinal(_ end: GatewayEnd) async throws {
        let rig = try await GatewayRig()
        defer { Task { await rig.remove() } }
        rig.configure()
        var config = R.config
        config.restartRule = "always"
        rig.world.config.set(config)
        let run = try await rig.world.startRunning().runId
        let vm = try #require(rig.world.vms.firstVM)
        #expect(rig.world.records.run(run)?.keepRunning == true)
        if end == .whileTheAgentEnds {
            rig.world.vms.firstChannels?.post(.agentExited(AgentExited(code: 0, signal: 0)))
            // Shorter than the wait for the terminal (300 ms). If the gateway is faster, the
            // run ends as in the other cases.
            try await Task.sleep(for: .milliseconds(60))
        }
        rig.plans.gatewayStopped(vm: vm, message: RunGateway.stoppedMessage)
        if end == .withTheVM { rig.world.vms.halt(vm) }
        if end == .beforeTheAgent { rig.world.agentExits() }
        try await Self.expectOver(rig.world, run)
    }

    @Test func aRunThatNeverReachedRunningIsFinal() async throws {
        let w = Self.world()
        w.vms.script.withLock { $0.answer = .status("refused") }
        var request = w.request(arguments: [])
        request.detached = true
        await #expect(throws: AviaryError.self) { try await w.coordinator.start(request) }
        try await Self.expectOver(w, try #require(w.records.runs.first).id)
    }

    /// The Stop comes when the agent has ended by itself and the VM is being stopped.
    @Test func aStopWhileTheRunEndsIsFinal() async throws {
        let w = Self.world()
        let run = try await Self.start(w)
        w.vms.holdStop.withLock { $0 = true }
        try Self.exits(w, run)
        try await R.until { w.log.has("vms.stop") }
        #expect(w.records.run(run.id)?.vmDiskKept == true)
        let coordinator = w.coordinator
        let stop = Task { try? await coordinator.stop(run.id) }
        try await R.until { w.records.run(run.id)?.keepRunning == false }
        w.vms.holdStop.withLock { $0 = false }
        await stop.value
        try await Self.expectOver(w, run.id)
        #expect(w.entries("vms").isEmpty, "the disk went too")
    }

    /// Stop, Delete and the daemon's stop end a wait between two tries; only the daemon's stop
    /// leaves the mark.
    @Test(arguments: ["stop", "delete", "daemon"])
    func aWaitBetweenTriesCanBeCancelled(_ by: String) async throws {
        let waits = Waits()
        waits.hold.withLock { $0 = true }
        let w = Self.world(waits: waits)
        let first = try await Self.start(w)
        try Self.exits(w, first)
        let second = try await Self.next(w, first.id)
        try Self.exits(w, second)
        try await R.until { waits.seen.withLock { $0 } == [5] }
        switch by {
        case "stop": try await w.coordinator.stop(second.id)
        case "delete":
            w.records.forget(second.id)
            await w.coordinator.runDeleted(second.id)
        default: await w.coordinator.stopRestarts()
        }
        await w.coordinator.restartsEnded()
        #expect(R.live(w).isEmpty)
        let kept = try await w.records.keptRuns()
        #expect(kept.map(\.id) == (by == "daemon" ? [second.id] : []))
        #expect(w.entries("vms").isEmpty == (by != "daemon"))
    }

    // MARK: Coming back

    @Test(arguments: [true, false])
    func anExitAndACrashBringTheRunBack(_ crash: Bool) async throws {
        let w = Self.world()
        let old = try await Self.start(w)
        if crash { w.vms.halt(try #require(old.vmId)) } else { try Self.exits(w, old, code: 3) }
        let new = try await Self.next(w, old.id)
        let said = "The run will be started again as \(new.id.rawValue)."
        #expect(await R.notes(w, old.id).contains(said))
        #expect(
            w.vms.takeOvers.withLock { $0.last }
                == KeptDisk(vm: try #require(old.vmId), run: old.id))
        #expect(try RunResumeTests.argv(w, new.id) == ["claude", "--continue"])
        let row = try #require(w.records.run(old.id))
        #expect(row.state == (crash ? .failed : .completed) && !row.keepRunning && !row.vmDiskKept)
        #expect(new.keepRunning && new.restartRule == "always" && new.restartCount == 1)
        try await R.end(w)
        try await Self.expectOver(w, new.id)
    }

    @Test func theWaitsGrowAndTheSixthTryIsRefused() async throws {
        let waits = Waits()
        let w = Self.world(waits: waits)
        var run = try await Self.start(w)
        for _ in 0..<RunCoordinator.restartLimit {
            try Self.exits(w, run)
            run = try await Self.next(w, run.id)
        }
        #expect(waits.seen.withLock { $0 } == [5, 10, 20, 40])
        try Self.exits(w, run)
        try await Self.expectOver(w, run.id)
        #expect(await R.notes(w, run.id).contains("restarted too often"))
    }

    /// The daemon stopped during the wait: the run comes back at its next start.
    @Test func aRunThatWaitedComesBackWithTheNextDaemon() async throws {
        let w = Self.world()
        let old = try R.leave(w, try await R.template(R.world()), vm: 901) {
            $0.state = .completed
            $0.endedAt = 2
            $0.exitCode = 0
            $0.restartRule = "always"
            $0.vmDiskKept = true
        }
        try await R.boot(w)
        #expect(R.live(w).map(\.resumeOf) == [old.id.rawValue])
        try await R.end(w)
    }

    // MARK: No conversation to continue

    /// `after-restart`: a run that came back and found nothing to continue starts fresh, once.
    @Test func aContinueThatEndsAtOnceStartsFreshOnce() async throws {
        let w = Self.world(rule: "after-restart")
        let old = try R.leave(w, try await R.template(w), vm: 901)
        try await R.boot(w)
        let second = try Self.disk(w, try #require(R.live(w).first).id)
        #expect(second.resumeOf == old.id.rawValue)
        #expect(try RunResumeTests.argv(w, second.id) == ["claude", "--continue"])
        try Self.exits(w, second, code: 1)
        let third = try await Self.next(w, second.id)
        #expect(try RunResumeTests.argv(w, third.id) == ["claude"])
        #expect(await R.notes(w, third.id).contains(RunCoordinator.freshResumeNote))
        try Self.exits(w, third, code: 1)
        try await Self.expectOver(w, third.id)
    }

    /// Another exit code, or a saved conversation, is another reason to end: the run stays ended.
    @Test(arguments: [true, false])
    func anotherReasonToEndIsNoFreshStart(_ conversation: Bool) async throws {
        let w = Self.world(rule: "after-restart")
        let template = try await R.template(w)
        if conversation {
            w.vms.script.withLock {
                $0.collectFrames = RunResumeTests.frames([
                    ".claude/projects/-work/\(RunResumeTests.session).jsonl"
                ])
            }
        }
        try R.leave(w, template, vm: 901)
        try await R.boot(w)
        let second = try Self.disk(w, try #require(R.live(w).first).id)
        try Self.exits(w, second, code: conversation ? 1 : 2)
        try await Self.expectOver(w, second.id)
    }

    // MARK: The permission mode

    @Test(arguments: [nil, "bypassPermissions", "default", "plan", KeptRunLimits.unknownMode])
    func aStricterLiveModeHolds(_ mode: String?) async throws {
        let w = Self.world()
        var config = R.config
        config.skipPermissions = true
        w.config.set(config)
        let old = try R.leave(w, try await R.template(w), vm: 901)
        if let mode { try await w.records.setLiveMode(old.id, mode) }
        try await R.boot(w)
        let argv = try RunResumeTests.argv(w, try #require(R.live(w).first).id)
        let skips = mode == nil || mode == "bypassPermissions"
        #expect(argv.contains("--dangerously-skip-permissions") == skips, "\(mode ?? "none")")
        try await R.end(w)
    }

    /// A policy that forces Allow all: the run stays ended rather than come back more open.
    @Test func aPolicyThatForcesAllowAllDoesNotOpenTheRun() async throws {
        let w = Self.world()
        var config = R.config
        config.skipPermissions = true
        w.config.set(config)
        w.config.forcesSkip.withLock { $0 = true }
        let old = try R.leave(w, try await R.template(w), vm: 901)
        try await w.records.setLiveMode(old.id, "default")
        try await R.boot(w)
        #expect(R.live(w).isEmpty)
        #expect(await R.notes(w, old.id).contains("run.agent.skipPermissions"))
    }

    /// The settings now say `agent-mcp`, which has no order against `allowlist`: the run stays
    /// ended, nothing of it is deleted, and the note says what to do. Doing it works.
    @Test func aRefusedReturnKeepsTheRunsDataAndSaysWhatToDo() async throws {
        let w = Self.world(rule: "after-restart")
        let old = try R.leave(w, try await R.template(w), vm: 901)
        let vm = try #require(old.vmId)
        var config = R.config
        config.networkMode = .agentMcp
        w.config.set(config)
        let before = w.records.runs.count
        try await R.boot(w)
        #expect(R.live(w).isEmpty && w.records.runs.count == before)
        let row = try #require(w.records.run(old.id))
        #expect(row.state == .interrupted && row.vmDiskKept && !row.keepRunning)
        #expect(row.networkMode == .allowlist && row.vmId == vm)
        #expect(w.vms.disks.withLock { $0.contains(vm) })
        let folder = w.root.appendingPathComponent("vms/\(vm.rawValue)")
        #expect(FileManager.default.fileExists(atPath: folder.path))
        let note = await R.notes(w, old.id)
        #expect(note.contains("run.network.mode"), "\(note)")
        #expect(note.contains("Nothing of the run was deleted"), "\(note)")
        #expect(note.contains("resume the run yourself"), "\(note)")

        var request = w.request(arguments: [])
        request.detached = true
        request.resumeOf = old.id.rawValue
        let new = try await w.coordinator.start(request).runId
        #expect(w.records.run(new)?.networkMode == .allowlist)
        #expect(w.vms.takeOvers.withLock { $0.last }??.run == old.id)
        try await R.end(w)
    }

    // MARK: Starts and disks

    /// One start hangs (its guest never answers): the next run has its turn after two minutes.
    @Test func aStartThatHangsDoesNotHoldUpTheNext() async throws {
        let box = Mutex<World?>(nil)
        let w = R.world(sleep: { time in
            guard time == RunCoordinator.restartStartWait else {
                return try await Task.sleep(for: time)
            }
            guard let w = box.withLock({ $0 }) else { return }
            // The template's VM and the one that hangs.
            try await R.until { w.vms.allVMs.count >= 2 }
            w.vms.script.withLock { $0.helloAtOnce = true }
        })
        let template = try await R.template(w)
        box.withLock { $0 = w }
        defer { box.withLock { $0 = nil } }
        let one = try R.leave(w, template, vm: 901)
        let two = try R.leave(w, template, vm: 902)
        try await w.coordinator.recover()
        w.vms.script.withLock { $0.helloAtOnce = false }
        await w.coordinator.restartKept()
        try await R.until { R.live(w).map(\.resumeOf) == [two.id.rawValue] }
        let hanging = try #require(w.records.runs.first { $0.resumeOf == one.id.rawValue })
        #expect(hanging.state == .starting)
        try await R.until { w.records.run(hanging.id)?.vmId != nil }
        w.vms.channels(try #require(w.records.run(hanging.id)?.vmId))?.sayHello()
        await w.coordinator.restartsEnded()
        #expect(R.live(w).count == 2)
        try await R.end(w)
    }

    /// The 24 hours are over: an ordinary resume, and the new run says so.
    @Test func aDiskThatIsGoneFallsBackToTheSavedState() async throws {
        let w = R.world()
        w.vms.script.withLock {
            $0.collectFrames = RunResumeTests.frames([
                ".claude/projects/-work/\(RunResumeTests.session).jsonl"
            ])
        }
        try R.leave(w, try await R.template(w), vm: 901, disk: false)
        try await R.boot(w)
        let new = try #require(R.live(w).first)
        #expect(w.vms.takeOvers.withLock { $0.allSatisfy { $0 == nil } })
        #expect(await R.notes(w, new.id).contains(RunCoordinator.diskGone))
        try await R.end(w)
    }

    // MARK: Standby

    /// A kept run never goes on standby by the clock; the mark takes effect at once both ways,
    /// and a Pause by hand works and stays.
    @Test func aKeptRunStaysAwakeUntilTheMarkGoes() async throws {
        let time = StandbyTestClock()
        let w = World(standbyClock: time)
        w.config.set(R.config)
        let id = try await w.startRunning().runId
        func idle(_ minutes: Int) async throws {
            for _ in 0..<minutes {
                try await R.until { time.sleeperCount == 1 }
                time.advance(by: .seconds(60))
            }
            try await R.until { time.sleeperCount == 1 }
        }
        try await idle(4)
        #expect(await !w.coordinator.isStandby(id) && !w.log.has("vms.pauseStandby"))
        #expect(await w.coordinator.parts.standby.clock(run: id)?.fireCount == 0)

        try await w.coordinator.pause(id)
        #expect(await w.coordinator.isStandby(id))
        try await w.coordinator.keepRunningChanged(id, on: true)
        #expect(await w.coordinator.isStandby(id), "a Pause by hand stays")
        _ = try await w.coordinator.attach(id)
        #expect(await !w.coordinator.isStandby(id))

        try await w.records.clearKept(id)
        try await w.coordinator.keepRunningChanged(id, on: false)
        try await idle(2)
        for _ in 0..<1000 where await !w.coordinator.isStandby(id) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await w.coordinator.isStandby(id), "the clock counts again")

        var row = try #require(w.records.run(id))
        row.keepRunning = true
        w.records.seed(row)
        try await w.coordinator.keepRunningChanged(id, on: true)
        #expect(await !w.coordinator.isStandby(id), "the mark wakes it")
        try await w.coordinator.stop(id)
    }
}
