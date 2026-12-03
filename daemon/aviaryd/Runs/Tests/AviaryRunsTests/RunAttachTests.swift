import AviaryKit
import AviaryTelemetry
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// `attach` on the coordinator and the run's terminals (M2b task 6, plan rulings T3 and T4).
@Suite struct RunAttachTests {
    private func waitUntil(
        _ condition: @Sendable () async -> Bool, tries: Int = 200
    ) async throws -> Bool {
        for _ in 0..<tries {
            if await condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    @Test func aRunningRunGetsOneMoreTerminal() async throws {
        let w = World()
        let started = try await w.startRunning()
        _ = try await w.coordinator.attach(started.runId)
        #expect(w.log.has("relay.attach"))
        #expect(
            w.relays.context.withLock { $0 }
                == RunRelayContext(runId: started.runId, columns: 80, rows: 24))
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    // MARK: Negative tests: only a Running run can be attached

    @Test func aStartingRunIsRefusedWithInvalidState() async throws {
        let w = World()
        w.vms.script.withLock { $0.helloAtOnce = false }
        let task = Task { try await w.startRunning() }
        while !w.log.has("channels.waitForHello") { try await Task.sleep(for: .milliseconds(5)) }
        let run = try #require(w.onlyRun)
        do {
            _ = try await w.coordinator.attach(run.id)
            Issue.record("a Starting run was attached")
        } catch {
            #expect(error.code == .invalidState)
        }
        #expect(!w.log.has("relay.attach"))
        try await w.coordinator.stop(run.id)
        _ = try? await task.value
    }

    @Test func aQueuedRunIsRefusedWithInvalidState() async throws {
        let w = World()
        w.images.decide(.wait(startBuild: true, reason: "building the image"))
        w.images.blockBuild.withLock { $0 = true }
        let task = Task { try await w.startRunning() }
        while !w.log.has("images.build") { try await Task.sleep(for: .milliseconds(5)) }
        let run = try #require(w.onlyRun)
        do {
            _ = try await w.coordinator.attach(run.id)
            Issue.record("a Queued run was attached")
        } catch {
            #expect(error.code == .invalidState)
        }
        try await w.coordinator.stop(run.id)
        _ = try? await task.value
    }

    @Test func anEndingRunIsRefusedThoughItStillHasItsTerminal() async throws {
        let w = World()
        let started = try await w.startRunning()
        w.vms.holdStop.withLock { $0 = true }
        let stop = Task { try await w.coordinator.stop(started.runId) }
        while !w.log.has("vms.stop") { try await Task.sleep(for: .milliseconds(5)) }
        do {
            _ = try await w.coordinator.attach(started.runId)
            Issue.record("an Ending run was attached")
        } catch {
            #expect(error.code == .invalidState)
        }
        #expect(!w.log.has("relay.attach"))
        w.vms.holdStop.withLock { $0 = false }
        _ = try? await stop.value
        _ = await w.coordinator.end(of: started.runId)
    }

    @Test func anEndedRunIsRefusedWithInvalidStateAndAnUnknownOneWithNotFound() async throws {
        let w = World()
        let started = try await w.startRunning()
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
        do {
            _ = try await w.coordinator.attach(started.runId)
            Issue.record("an ended run was attached")
        } catch {
            #expect(error.code == .invalidState)
            #expect(error.message.contains("not Running"))
        }
        do {
            _ = try await w.coordinator.attach(RunID(generator: ULIDGenerator()))
            Issue.record("an unknown run was attached")
        } catch {
            #expect(error.code == .notFound)
        }
    }

    // MARK: Review B, B-7 (plan ruling T13): a Stop refuses attach, a pause does not

    @Test func aRunInItsStopGraceIsRefusedWithInvalidState() async throws {
        let w = World(stopGrace: .seconds(1))
        // The agent ignores TERM, so the run sits in the Stop grace.
        w.vms.script.withLock { $0.exitOnTerm = false }
        let started = try await w.startRunning()
        let stop = Task { try await w.coordinator.stop(started.runId) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await w.coordinator.activeRuns == [started.runId], "the grace has not ended")
        do {
            _ = try await w.coordinator.attach(started.runId)
            Issue.record("a run in its Stop grace was attached")
        } catch {
            #expect(error.code == .invalidState)
        }
        #expect(!w.log.has("relay.attach"))
        _ = try? await stop.value
        _ = await w.coordinator.end(of: started.runId)
    }

    @Test func aPausedRunMayBeAttached() async throws {
        let w = World()
        let started = try await w.startRunning()
        let vm = try #require(w.onlyRun?.vmId)
        await w.coordinator.vmPauseChanged(paused: [vm])
        #expect(w.onlyRun?.state == .paused)
        _ = try await w.coordinator.attach(started.runId)
        #expect(w.log.has("relay.attach"))
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    // MARK: Review B, B-10: the recorder and a failed launch

    /// A clock whose first reading takes `delay`, so the recorder's task opens its file late.
    private final class SlowFirstClock: TelemetryClock {
        let delay: Duration
        let first = Mutex(true)
        let base = ContinuousClock.now

        init(delay: Duration) { self.delay = delay }

        func now() -> Duration {
            if first.withLock({ value -> Bool in
                defer { value = false }
                return value
            }) {
                Thread.sleep(
                    forTimeInterval: Double(delay.components.seconds)
                        + Double(delay.components.attoseconds) / 1e18)
            }
            return ContinuousClock.now - base
        }

        func sleep(for duration: Duration) async throws { try await Task.sleep(for: duration) }
    }

    @Test func aFailedLaunchDeletesTheRunFolderOnlyAfterTheRecorderClosed() async throws {
        let w = World()
        let root = w.root
        w.relays.real.withLock {
            $0 = LiveRunRelays(
                runFolder: { root.appendingPathComponent("runs/\($0.rawValue)").path },
                clock: SlowFirstClock(delay: .milliseconds(400)))
        }
        // The launch fails after the relay was made: the guest refuses the configuration.
        w.vms.script.withLock { $0.answer = .status("refused") }
        let castAtDelete = Mutex<Bool?>(nil)
        w.workspaces.beforeDiscardRun.withLock {
            $0 = { folder in
                let cast = folder.appendingPathComponent(CastRecorder.fileName).path
                castAtDelete.withLock { $0 = FileManager.default.fileExists(atPath: cast) }
            }
        }
        do {
            _ = try await w.startRunning()
            Issue.record("the launch did not fail")
        } catch {}
        let run = try #require(w.onlyRun)
        _ = await w.coordinator.end(of: run.id)
        let fanOut = try #require(w.relays.made.withLock { $0 } as? TerminalFanOut)
        await fanOut.recordingClosed()
        #expect(
            castAtDelete.withLock { $0 } == true,
            "the run folder was deleted while the recorder could still create its file")
        #expect(
            !FileManager.default.fileExists(
                atPath: root.appendingPathComponent("runs/\(run.id.rawValue)").path))
    }

    // MARK: The real fan-out behind the coordinator

    @Test func theRunGoesOnWhenEveryTerminalCloses() async throws {
        let w = World()
        w.relays.real.withLock { $0 = LiveRunRelays() }
        var launch: RunLaunch? = try await w.startRunning()
        let runId = try #require(launch?.runId)
        let first = dup(try #require(launch?.terminal?.fileDescriptor))
        launch = nil
        var second: FileHandle? = try await w.coordinator.attach(runId)
        let secondCopy = dup(try #require(second?.fileDescriptor))
        second = nil

        close(first)
        close(secondCopy)
        // E77: with no terminal left the run is still Running and may be attached again.
        try await Task.sleep(for: .milliseconds(300))
        #expect(await w.coordinator.activeRuns == [runId])
        let third = try await w.coordinator.attach(runId)
        #expect(third.fileDescriptor >= 0)
        #expect(!w.vms.firstChannels!.sent.contains(.signal(.term)))

        // The agent's exit still ends it.
        w.agentExits()
        #expect(await w.coordinator.end(of: runId) == .completed(code: 0, signal: 0))
    }

    @Test func aStopStillEndsARunWithNoTerminal() async throws {
        let w = World()
        w.relays.real.withLock { $0 = LiveRunRelays() }
        let launch = try await w.startRunning()
        let runId = launch.runId
        let terminal = try #require(launch.terminal)
        close(dup(terminal.fileDescriptor))
        try? terminal.close()
        try await Task.sleep(for: .milliseconds(200))
        #expect(await w.coordinator.activeRuns == [runId])
        let stopping = Task { try await w.coordinator.stop(runId) }
        while w.vms.firstChannels?.sent.contains(.signal(.term)) != true {
            try await Task.sleep(for: .milliseconds(5))
        }
        w.agentExits(code: 143)
        try await stopping.value
        #expect(await w.coordinator.end(of: runId) == .interrupted(.stopped))
        #expect(await w.coordinator.activeRuns.isEmpty)
    }

    // MARK: A detached start (E77)

    @Test func aDetachedRunStartsWithNoTerminalAt120By40() async throws {
        let w = World()
        w.relays.real.withLock { $0 = LiveRunRelays() }
        var request = w.request()
        request.detached = true
        request.columns = 200
        request.rows = 7
        let launch = try await w.coordinator.start(request)
        // H2: a detached start has no terminal to send, not a null device handle.
        #expect(launch.terminal == nil)
        #expect(
            w.relays.context.withLock { $0 }
                == RunRelayContext(runId: launch.runId, columns: 120, rows: 40))
        guard
            case .startAgent(let agent)? = w.vms.firstChannels?.sent.first(where: {
                if case .startAgent = $0 { return true } else { return false }
            })
        else {
            Issue.record("no startAgent")
            return
        }
        #expect(agent.columns == 120 && agent.rows == 40)
        // No terminal is held: the run stays up, and a client attaches later.
        try await Task.sleep(for: .milliseconds(200))
        #expect(await w.coordinator.activeRuns == [launch.runId])
        let handle = try await w.coordinator.attach(launch.runId)
        #expect(handle.fileDescriptor >= 0)
        w.agentExits()
        #expect(await w.coordinator.end(of: launch.runId) == .completed(code: 0, signal: 0))
    }

    @Test func aRunThatIsNotDetachedKeepsItsSizeAndItsTerminal() async throws {
        let w = World()
        var request = w.request()
        request.columns = 100
        request.rows = 30
        let launch = try await w.coordinator.start(request)
        #expect(launch.terminal != nil)
        #expect(
            w.relays.context.withLock { $0 }
                == RunRelayContext(runId: launch.runId, columns: 100, rows: 30))
        w.agentExits()
        _ = await w.coordinator.end(of: launch.runId)
    }

    @Test func attachingAnUnknownRunIsRefused() async throws {
        let w = World()
        do {
            _ = try await w.coordinator.attach(RunID(generator: ULIDGenerator()))
            Issue.record("an unknown run was attached")
        } catch {
            #expect(error.code == .notFound)
        }
    }

    @Test func theFifthTerminalIsRefused() async throws {
        let w = World()
        w.relays.real.withLock { $0 = LiveRunRelays() }
        let started = try await w.startRunning()
        var extra: [FileHandle] = []
        for _ in 0..<(TerminalFanOut.terminalLimit - 1) {
            extra.append(try await w.coordinator.attach(started.runId))
        }
        do {
            _ = try await w.coordinator.attach(started.runId)
            Issue.record("a fifth terminal was attached")
        } catch {
            #expect(error.code == .capacity)
        }
        #expect(extra.count == 3)
        try await w.coordinator.stop(started.runId)
    }

    @Test func theTerminalIsRecordedInTheRunFolder() async throws {
        let w = World()
        let root = w.root
        w.relays.real.withLock {
            $0 = LiveRunRelays(runFolder: {
                root.appendingPathComponent("runs/\($0.rawValue)").path
            })
        }
        let started = try await w.startRunning()
        let fanOut = try #require(w.relays.made.withLock { $0 } as? TerminalFanOut)
        fanOut.receive(.data(Array("recorded output".utf8)))
        try await w.coordinator.stop(started.runId)
        await fanOut.recordingClosed()
        let file = root.appendingPathComponent(
            "runs/\(started.runId.rawValue)/\(CastRecorder.fileName)")
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.hasPrefix("{\"version\":2,\"width\":80,\"height\":24,"))
        #expect(text.contains("recorded output"))
    }
}
