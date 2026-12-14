import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// Waits until `condition` holds. No time limit: the test run's own limit ends a hang.
private func until(_ condition: @Sendable () async -> Bool) async {
    while !(await condition()) { try? await Task.sleep(for: .milliseconds(5)) }
}

private let idA = "aaaaaaaaaaaa"
private let idB = "bbbbbbbbbbbb"

private func row(_ id: String, _ state: GuestContainerState = .running) -> GuestContainerRow {
    GuestContainerRow(
        id: id, name: "web", image: "nginx:1", ports: "80/tcp", project: "app", state: state,
        exitCode: -1, startedAt: 5)
}

private func chunk(_ id: String, _ sequence: Int, _ text: String) -> GuestControlMessage {
    .containerLog(GuestContainerLog(id: id, sequence: sequence, data: Array(text.utf8)))
}

/// The container frames sent to the guest, in order.
private func containerFrames(_ w: World) -> [HostControlMessage] {
    (w.vms.firstChannels?.sent ?? []).filter {
        switch $0 {
        case .containerWatch, .containerLogWatch, .containerAction: true
        default: false
        }
    }
}

/// Next version plan, K5, and K4 review SF-3: the buffer of a run's container frames.
@Suite struct RunContainersBufferTests {
    @Test func otherMessagesAreNotTaken() {
        let buffer = RunContainers()
        #expect(!buffer.receive(.agentExited(AgentExited(code: 0, signal: 0)), at: 1))
        #expect(buffer.receive(.containers([row(idA)]), at: 7))
        #expect(buffer.list?.rows == [row(idA)])
        #expect(buffer.list?.at == 7)
    }

    @Test func aLogNotWatchedIsDropped() {
        let buffer = RunContainers()
        #expect(buffer.receive(chunk(idA, 0, "x"), at: 1))
        #expect(buffer.keptBytes(idA) == 0)
        buffer.setWatched([idA])
        _ = buffer.receive(chunk(idA, 0, "hello "), at: 1)
        _ = buffer.receive(chunk(idA, 1, "world"), at: 1)
        let read = buffer.read(idA, after: 0)
        #expect(String(decoding: read.data, as: UTF8.self) == "hello world")
        let again = buffer.read(idA, after: read.next)
        #expect(again.data.isEmpty)
        #expect(again.next == read.next)
        #expect(!again.missed)
    }

    @Test func theRingKeepsTheNewestBytesAndSaysWhatWasMissed() {
        let buffer = RunContainers(keptBytes: 10)
        buffer.setWatched([idA])
        for n in 0..<5 { _ = buffer.receive(chunk(idA, n, "abcd"), at: 1) }
        #expect(buffer.keptBytes(idA) == 8)
        let read = buffer.read(idA, after: 1)
        #expect(read.missed)
        #expect(read.data.count == 8)
        #expect(!buffer.read(idA, after: read.next - 1).missed)
    }

    @Test func aNewWatchStartsTheLogAgain() {
        let buffer = RunContainers()
        buffer.setWatched([idA])
        _ = buffer.receive(chunk(idA, 0, "one"), at: 1)
        let first = buffer.read(idA, after: 0)
        _ = buffer.receive(chunk(idA, 0, "two"), at: 1)
        let second = buffer.read(idA, after: first.next)
        #expect(second.missed)
        #expect(String(decoding: second.data, as: UTF8.self) == "two")
    }

    @Test func aReplyHoldsWholeChunksUpToTheLimit() {
        let buffer = RunContainers()
        buffer.setWatched([idA])
        for n in 0..<3 { _ = buffer.receive(chunk(idA, n, "abcd"), at: 1) }
        let read = buffer.read(idA, after: 0, limit: 9)
        #expect(read.data.count == 8)
        #expect(buffer.read(idA, after: read.next).data.count == 4)
    }

    @Test func theNumberOfLogsKeptIsCapped() {
        let buffer = RunContainers(maxLogs: 2)
        let ids = ["111111111111", "222222222222", "333333333333"]
        buffer.setWatched(Set(ids))
        for id in ids { _ = buffer.receive(chunk(id, 0, "x"), at: 1) }
        #expect(buffer.logCount == 2)
        #expect(buffer.keptBytes(ids[0]) == 0)
    }
}

/// The watch frames follow the clients' demand.
@Suite struct ContainerDemandTests {
    private let start = ContinuousClock.now

    @Test func theListIsWatchedWhileAskedAndResentThenTurnedOff() {
        var demand = ContainerDemand()
        #expect(demand.idle)
        demand.askList(at: start)
        #expect(demand.due(at: start, listed: { _ in true }) == [.containerWatch(true)])
        #expect(demand.due(at: start + .seconds(1), listed: { _ in true }).isEmpty)
        #expect(
            demand.due(at: start + .seconds(2), listed: { _ in true }) == [.containerWatch(true)])
        #expect(
            demand.due(at: start + .seconds(10), listed: { _ in true }) == [.containerWatch(false)])
        #expect(demand.idle)
        #expect(demand.due(at: start + .seconds(12), listed: { _ in true }).isEmpty)
    }

    @Test func aLogIsWatchedOnlyOnceListedAndTurnedOffAfterTheWindow() {
        var demand = ContainerDemand()
        demand.askLog(idA, at: start)
        #expect(demand.due(at: start, listed: { _ in false }) == [.containerWatch(true)])
        #expect(demand.watchedLogs.isEmpty)
        let on = demand.due(at: start + .seconds(2), listed: { $0 == idA })
        #expect(on == [.containerWatch(true), .containerLogWatch(.init(id: idA, on: true))])
        #expect(demand.watchedLogs == [idA])
        let off = demand.due(at: start + .seconds(11), listed: { $0 == idA })
        #expect(off == [.containerWatch(false), .containerLogWatch(.init(id: idA, on: false))])
        #expect(demand.idle)
    }

    @Test func aLogThatLeavesTheListIsTurnedOff() {
        var demand = ContainerDemand()
        demand.askLog(idA, at: start)
        _ = demand.due(at: start, listed: { _ in true })
        let off = demand.due(at: start + .seconds(1), listed: { _ in false })
        #expect(off == [.containerLogWatch(.init(id: idA, on: false))])
    }

    @Test func atMostFourLogsAreAskedFor() {
        var demand = ContainerDemand()
        for n in 1...5 {
            demand.askLog(String(repeating: "\(n)", count: 12), at: start + .milliseconds(n))
        }
        _ = demand.due(at: start + .milliseconds(10), listed: { _ in true })
        #expect(demand.watchedLogs.count == ContainerLimits.logsWatched)
        #expect(!demand.watchedLogs.contains(String(repeating: "1", count: 12)))
    }
}

/// The coordinator's container calls with a fake guest.
@Suite struct RunContainerCallTests {
    private func world(protocolNumber: Int) -> World {
        let w = World()
        w.config.set(FrozenRunConfig(configHash: "h"))
        w.vms.onStart.withLock { slot in
            slot = { channels in channels.helloProtocol.withLock { $0 = protocolNumber } }
        }
        return w
    }

    private func listed(_ w: World, _ run: RunID) async throws {
        _ = try await w.coordinator.containers(runId: run)
        w.vms.firstChannels?.post(.containers([row(idA), row(idB, .exited)]))
        await until { (try? await w.coordinator.containers(runId: run).containers.count) == 2 }
    }

    @Test func aGuestBelowProtocol10IsNotSupported() async throws {
        let w = world(protocolNumber: 9)
        let run = try await w.startRunning().runId
        let list = try await w.coordinator.containers(runId: run)
        #expect(!list.supported)
        #expect(list.containers.isEmpty)
        let log = try await w.coordinator.containerLog(runId: run, container: idA, after: 0)
        #expect(!log.supported)
        await #expect(throws: AviaryError.self) {
            _ = try await w.coordinator.containerAction(
                runId: run, container: idA, action: .stop)
        }
        #expect(containerFrames(w).isEmpty)
        w.agentExits()
        _ = await w.coordinator.end(of: run)
    }

    @Test func aCallTurnsTheWatchOnAndTheListComesBack() async throws {
        let w = world(protocolNumber: 10)
        let run = try await w.startRunning().runId
        let first = try await w.coordinator.containers(runId: run)
        #expect(first.supported)
        #expect(first.listedAt == nil)
        await until { containerFrames(w).first == .containerWatch(true) }
        try await listed(w, run)
        let list = try await w.coordinator.containers(runId: run)
        #expect(list.containers.map(\.state) == [.running, .exited])
        #expect(list.listedAt != nil)
        w.agentExits()
        _ = await w.coordinator.end(of: run)
    }

    @Test func anActionGoesOnlyForAListedId() async throws {
        let w = world(protocolNumber: 10)
        let run = try await w.startRunning().runId
        await #expect(throws: AviaryError.self) {
            _ = try await w.coordinator.containerAction(runId: run, container: idA, action: .stop)
        }
        try await listed(w, run)
        let done = try await w.coordinator.containerAction(
            runId: run, container: idB, action: .remove)
        #expect(done.action == .remove)
        #expect(
            w.vms.firstChannels?.sent.contains(
                .containerAction(GuestContainerAction(id: idB, action: .remove))) == true)
        await #expect(throws: AviaryError.self) {
            _ = try await w.coordinator.containerAction(
                runId: run, container: "cccccccccccc", action: .stop)
        }
        w.agentExits()
        _ = await w.coordinator.end(of: run)
    }

    /// K4 review SF-3: a flood of log chunks stays in the buffer and never ends the run.
    @Test func aFloodOfLogFramesDoesNotEndTheRun() async throws {
        let w = world(protocolNumber: 10)
        let run = try await w.startRunning().runId
        try await listed(w, run)
        _ = try await w.coordinator.containerLog(runId: run, container: idA, after: 0)
        await until {
            containerFrames(w).contains(.containerLogWatch(.init(id: idA, on: true)))
        }
        let line = String(repeating: "x", count: 1023) + "\n"
        for n in 0..<10_000 { w.vms.firstChannels?.post(chunk(idA, n, line)) }
        // An unwatched id floods too; its chunks are dropped.
        for n in 0..<1000 { w.vms.firstChannels?.post(chunk(idB, n, line)) }
        // A message after the flood is handled, so every chunk before it was read.
        w.vms.firstChannels?.post(.containers([row(idA)]))
        await until { (try? await w.coordinator.containers(runId: run).containers.count) == 1 }
        #expect(await w.coordinator.activeRuns.contains(run))
        let log = try await w.coordinator.containerLog(runId: run, container: idA, after: 0)
        #expect(log.missed)
        #expect(log.data.count <= ContainerLimits.logReplyBytes)
        #expect(log.data.count == ContainerLimits.logKeptBytes)
        w.agentExits()
        _ = await w.coordinator.end(of: run)
    }
}
