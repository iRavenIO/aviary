import AviaryImages
import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns
@testable import AviaryTelemetry

/// Waits until `condition` holds. No time limit: the test run's own limit ends a hang.
private func until(_ condition: @Sendable () async -> Bool) async {
    while !(await condition()) { try? await Task.sleep(for: .milliseconds(5)) }
}

/// Amendment C66, tier 2: the agent's live permission mode through the coordinator, the real
/// fan-out and the real standby gate (first test fixes plan, point 8, tasks P3 and P4).
@Suite struct RunLivePermissionTests {
    private func world(skip: Bool = false) -> (World, StandbyTestClock) {
        let time = StandbyTestClock()
        let w = World(
            standbyClock: time,
            context: AgentDefinition.Context(compactCommand: "/compact", clearCommand: "/clear"))
        w.config.set(FrozenRunConfig(skipPermissions: skip, configHash: "h"))
        w.relays.real.withLock { $0 = LiveRunRelays() }
        return (w, time)
    }

    private func sent(_ w: World) -> [TerminalFrame] {
        w.vms.firstChannels?.terminalFrames.withLock { $0 } ?? []
    }

    private func notices(_ w: World) -> [RunHostNotice] {
        w.records.hostNotices.withLock { $0 }
    }

    /// The guest reports `mode`; returns once the coordinator holds it.
    private func report(_ w: World, _ id: RunID, _ mode: AgentLiveMode) async {
        w.vms.firstChannels?.post(.permissionMode(mode))
        await until { await w.coordinator.livePermissionMode(id).reported == mode }
    }

    private func finish(_ w: World, _ id: RunID) async {
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    @Test func aReportIsKeptAndATurnOfTheRunIsNotEnded() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        await report(w, started.runId, .plan)
        #expect(notices(w) == [.permissionMode(.plan)])
        #expect(RunHostNotice.permissionMode(.plan).note == "permission-mode")
        // The report is not one of the run's events: the run is still Running.
        #expect(await w.coordinator.activeRuns.contains(started.runId))
        await finish(w, started.runId)
        #expect(await w.coordinator.livePermissionMode(started.runId).reported == nil)
    }

    @Test func pressesMoveForwardInTheCycleAndWaitForTheReport() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        await report(w, started.runId, .default)
        let set = await w.coordinator.setLivePermissionMode(started.runId, .plan)
        #expect(set.asked == .plan && set.refusal == nil)
        #expect(sent(w) == [.data(AgentLiveMode.shiftTab), .data(AgentLiveMode.shiftTab)])
        // Nothing is claimed: the summary waits for the agent.
        var live = await w.coordinator.livePermissionMode(started.runId)
        #expect(live.reported == .default && live.asked == .plan)
        // The next report answers it, whatever it says.
        await report(w, started.runId, .acceptEdits)
        live = await w.coordinator.livePermissionMode(started.runId)
        #expect(live.reported == .acceptEdits && live.asked == nil)
        await finish(w, started.runId)
    }

    @Test func bypassIsInTheCycleOnlyWithTheSkipFlag() async throws {
        let (w, _) = world(skip: true)
        let started = try await w.startRunning()
        await report(w, started.runId, .default)
        let set = await w.coordinator.setLivePermissionMode(started.runId, .bypassPermissions)
        #expect(set.asked == .bypassPermissions)
        #expect(sent(w) == Array(repeating: .data(AgentLiveMode.shiftTab), count: 3))
        await finish(w, started.runId)
    }

    // MARK: Negative tests

    /// Security negative test: a flood of reports writes one event per change, not per report.
    @Test func aFloodOfReportsWritesOneEventPerChange() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        let channels = try #require(w.vms.firstChannels)
        for _ in 0..<200 { channels.post(.permissionMode(.plan)) }
        for _ in 0..<200 { channels.post(.permissionMode(.acceptEdits)) }
        // The pump reads in order: once the last value is held, every earlier one was read.
        await report(w, started.runId, .default)
        #expect(
            notices(w) == [
                .permissionMode(.plan), .permissionMode(.acceptEdits), .permissionMode(.default),
            ])
        #expect(await w.coordinator.activeRuns.contains(started.runId))
        await finish(w, started.runId)
    }

    /// Security negative test: a report of a run that is not live changes nothing.
    @Test func aReportOfAStoppedRunIsIgnored() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        await finish(w, started.runId)
        await w.coordinator.permissionModeReported(started.runId, .plan)
        #expect(notices(w).isEmpty)
        #expect(await w.coordinator.livePermissionMode(started.runId).reported == nil)
    }

    /// Security negative test: nothing is typed before the agent reported its mode.
    @Test func noPressesBeforeAReport() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        let set = await w.coordinator.setLivePermissionMode(started.runId, .plan)
        #expect(set.asked == nil)
        #expect(set.refusal?.contains("has not reported its mode") == true)
        #expect(sent(w).isEmpty)
        await finish(w, started.runId)
    }

    /// Security negative test: bypass without the skip flag is not in the cycle.
    @Test func bypassWithoutTheSkipFlagIsRefused() async throws {
        let (w, _) = world(skip: false)
        let started = try await w.startRunning()
        await report(w, started.runId, .default)
        let set = await w.coordinator.setLivePermissionMode(started.runId, .bypassPermissions)
        #expect(set.asked == nil)
        #expect(set.refusal?.contains("not in this session's shift+tab cycle") == true)
        #expect(sent(w).isEmpty)
        await finish(w, started.runId)
    }

    /// Security negative test: no key while a turn runs.
    @Test func noPressesWhileATurnRuns() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        await report(w, started.runId, .default)
        let gate = try #require(w.relays.context.withLock { $0 }?.standby)
        let clock = try #require((gate as? StandbyTerminalGate)?.clock)
        clock.turnBegan()
        let set = await w.coordinator.setLivePermissionMode(started.runId, .plan)
        #expect(set.asked == nil)
        #expect(set.refusal?.contains(StandbyClock.ClaimRefusal.turnOpen) == true)
        #expect(sent(w).isEmpty)
        await finish(w, started.runId)
    }

    /// Security negative test: every request types only `ESC [ Z`, at most three times, and
    /// a press opens no turn that blocks the next one.
    @Test func onlyShiftTabAndAtMostThreePresses() async throws {
        for skip in [false, true] {
            let cycle = AgentLiveMode.cycle(bypassInCycle: skip)
            for from in cycle {
                for to in cycle {
                    let (w, _) = world(skip: skip)
                    let started = try await w.startRunning()
                    await report(w, started.runId, from)
                    let set = await w.coordinator.setLivePermissionMode(started.runId, to)
                    #expect(set.refusal == nil, "\(from) to \(to): \(set.refusal ?? "")")
                    let frames = sent(w)
                    #expect(frames.count <= AgentLiveMode.maxPresses)
                    #expect(
                        frames.count
                            == (from == to
                                ? 0
                                : (cycle.firstIndex(of: to)! - cycle.firstIndex(of: from)!
                                    + cycle.count) % cycle.count))
                    #expect(frames.allSatisfy { $0 == .data([0x1B, 0x5B, 0x5A]) })
                    await finish(w, started.runId)
                }
            }
        }
    }

    // MARK: Review findings

    /// Security negative test (review point 1): a second live set before any report types
    /// nothing, so two sets never count presses from the same old mode.
    @Test func aSecondSetBeforeAReportTypesNothing() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        await report(w, started.runId, .default)
        let first = await w.coordinator.setLivePermissionMode(started.runId, .plan)
        #expect(first.asked == .plan)
        let typed = sent(w)
        #expect(typed.count == 2)
        let second = await w.coordinator.setLivePermissionMode(started.runId, .acceptEdits)
        #expect(second.asked == nil)
        #expect(second.refusal == RunCoordinator.permissionWaitRefusal)
        #expect(
            second.refusal?.contains("Waiting for the agent to confirm the last change") == true)
        #expect(sent(w) == typed)
        await finish(w, started.runId)
    }

    /// Review point 5: a report that repeats the old mode ends the wait and writes no event.
    @Test func aRepeatedReportEndsTheWaitWithoutAnEvent() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        await report(w, started.runId, .default)
        _ = await w.coordinator.setLivePermissionMode(started.runId, .plan)
        w.vms.firstChannels?.post(.permissionMode(.default))
        await until { await w.coordinator.livePermissionMode(started.runId).asked == nil }
        #expect(await w.coordinator.livePermissionMode(started.runId).reported == .default)
        #expect(notices(w) == [.permissionMode(.default)])
        await finish(w, started.runId)
    }

    /// Review point 5: the wait ends when the next turn ends, also with no report.
    @Test func theNextTurnEndEndsTheWait() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        await report(w, started.runId, .default)
        _ = await w.coordinator.setLivePermissionMode(started.runId, .plan)
        #expect(await w.coordinator.livePermissionMode(started.runId).asked == .plan)
        let gate = try #require(w.relays.context.withLock { $0 }?.standby)
        let clock = try #require((gate as? StandbyTerminalGate)?.clock)
        clock.turnBegan()
        clock.turnEnded()
        let live = await w.coordinator.livePermissionMode(started.runId)
        #expect(live.asked == nil && live.reported == .default)
        // A new set is taken again.
        let again = await w.coordinator.setLivePermissionMode(started.runId, .acceptEdits)
        #expect(again.asked == .acceptEdits)
        await finish(w, started.runId)
    }

    /// Security negative test (review point 3): a guest that alternates modes without end
    /// writes at most `maxPermissionModeEvents` events and one last notice; the live value
    /// still follows. The events are the agent's, not the host's.
    @Test func anAlternatingFloodIsCapped() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        let channels = try #require(w.vms.firstChannels)
        let limit = RunCoordinator.maxPermissionModeEvents
        for i in 0..<(limit * 3) { channels.post(.permissionMode(i % 2 == 0 ? .plan : .default)) }
        await report(w, started.runId, .acceptEdits)
        let written = notices(w)
        #expect(written.count == limit + 1)
        #expect(written.last == .permissionModeUnrecorded)
        #expect(
            written.dropLast().allSatisfy { if case .permissionMode = $0 { true } else { false } })
        #expect(await w.coordinator.livePermissionMode(started.runId).reported == .acceptEdits)
        for notice in written {
            #expect(notice.trust == .agent && notice.source == .agentHook)
        }
        #expect(RunHostNotice.signInEndsSoon.trust == .host)
        await finish(w, started.runId)
    }

    /// Security negative test: a report never reaches the project's settings or the next
    /// start. The coordinator resolves the configuration only at a start, and the next run
    /// starts with its own configuration, not the reported mode.
    @Test func aReportDoesNotChangeTheNextStart() async throws {
        let (w, _) = world(skip: false)
        let started = try await w.startRunning()
        let resolved = w.config.calls
        let logged = w.log.all
        await report(w, started.runId, .bypassPermissions)
        #expect(w.config.calls == resolved)
        #expect(w.log.all == logged)
        await finish(w, started.runId)
        let next = try await w.startRunning()
        #expect(await w.coordinator.livePermissionMode(next.runId).reported == nil)
        #expect(w.config.calls == resolved + 1)
        await finish(w, next.runId)
    }
}
