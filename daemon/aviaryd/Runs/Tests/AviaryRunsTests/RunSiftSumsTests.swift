import AviaryImages
import AviaryKit
import AviaryStorage
import AviaryTestSupport
import Foundation
import Testing

@testable import AviaryRuns
@testable import AviaryTelemetry

/// Waits until `condition` holds. No time limit: the test run's own limit ends a hang.
private func until(_ condition: @Sendable () async -> Bool) async {
    while !(await condition()) { await steadyPause(.milliseconds(5)) }
}

/// The guest's Sift sums through the coordinator.
@Suite struct RunSiftSumsTests {
    private func report(_ rule: String, _ bytesIn: Int, _ bytesOut: Int) -> GuestSiftReport {
        GuestSiftReport(rule: rule, calls: 1, bytesIn: bytesIn, bytesOut: bytesOut, linesLeftOut: 2)
    }

    private func calls(_ sums: [SiftRuleSum]) -> Int { sums.reduce(0) { $0 + $1.calls } }

    private func written(_ w: World) -> [SiftRuleSum] {
        var byRule: [String: SiftRuleSum] = [:]
        for sum in w.records.siftWrites.withLock({ $0 }).joined() {
            byRule[sum.rule] = byRule[sum.rule].map { $0.adding(sum) } ?? sum
        }
        return byRule.values.sorted { $0.rule < $1.rule }
    }

    @Test func reportsAreSummedAndFlushedAtTheEnd() async throws {
        let w = World()
        let started = try await w.startRunning()
        let id = started.runId
        for _ in 0..<3 { w.vms.firstChannels?.post(.siftReport(report("go-test", 100, 10))) }
        w.vms.firstChannels?.post(.siftReport(report("ls", 50, 40)))
        await until { await self.calls((try? w.coordinator.siftSums(of: id)) ?? []) == 4 }
        let live = try await w.coordinator.siftSums(of: id)
        #expect(live.map(\.rule) == ["go-test", "ls"])
        // Display data: the run is still Running.
        #expect(await w.coordinator.activeRuns.contains(id))
        w.agentExits()
        _ = await w.coordinator.end(of: id)
        #expect(
            written(w) == [
                SiftRuleSum(rule: "go-test", calls: 3, bytesIn: 300, bytesOut: 30, linesLeftOut: 6),
                SiftRuleSum(rule: "ls", calls: 1, bytesIn: 50, bytesOut: 40, linesLeftOut: 2),
            ])
        #expect(try await w.coordinator.siftSums(of: id) == written(w).sorted { $0.rule < $1.rule })
    }

    /// Negative: a report for an ended run, or for a run the daemon does not know, writes
    /// nothing.
    @Test func aReportForAnEndedOrUnknownRunIsIgnored() async throws {
        let w = World()
        let started = try await w.startRunning()
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
        await w.coordinator.siftReported(started.runId, report("go-test", 1, 1))
        await w.coordinator.siftReported(RunID(generator: ULIDGenerator()), report("go-test", 1, 1))
        #expect(w.records.siftWrites.withLock { $0 }.isEmpty)
    }

    /// Negative: a failed write never stops the run; the sums are kept for the next write.
    @Test func aFailedWriteDoesNotStopTheRun() async throws {
        let w = World()
        w.records.failSift.withLock { $0 = true }
        let started = try await w.startRunning()
        let id = started.runId
        await w.coordinator.siftReported(id, report("tsc", 10, 1))
        await w.coordinator.siftReported(id, report("tsc", 10, 1))
        #expect(await w.coordinator.activeRuns.contains(id))
        #expect(calls(try await w.coordinator.siftSums(of: id)) == 2)
        w.agentExits()
        _ = await w.coordinator.end(of: id)
        #expect(w.records.siftWrites.withLock { $0 }.isEmpty)
    }

    /// Negative: a flood above the per-run rate is dropped, the sums inside it are kept, and
    /// writes are coalesced to one per gap.
    @Test func theTallyBoundsRateAndWrites() {
        let tally = RunSiftSums()
        let one = SiftRuleSum(rule: "rg", calls: 1, bytesIn: 4, bytesOut: 1, linesLeftOut: 1)
        var accepted = 0
        for _ in 0..<(RunSiftSums.maxPerSecond * 3) where tally.add(one, now: 1_000) {
            accepted += 1
        }
        #expect(accepted == RunSiftSums.maxPerSecond)
        #expect(tally.take(now: 1_000, force: false).first?.calls == RunSiftSums.maxPerSecond)
        // A new rate window, but the write gap since the last write has not passed.
        #expect(tally.add(one, now: 1_000_001))
        #expect(tally.take(now: 1_000_001, force: false).isEmpty)
        #expect(tally.take(now: 1_000_001, force: true).first?.calls == 1)
        #expect(tally.pending.isEmpty)
    }

    /// A lasting disk fault is tried less and less often, and a good write ends that.
    @Test func failedWritesBackOff() {
        let tally = RunSiftSums()
        _ = tally.add(
            SiftRuleSum(rule: "rg", calls: 1, bytesIn: 4, bytesOut: 1, linesLeftOut: 1), now: 1)
        _ = tally.take(now: 1, force: true)
        #expect(tally.wait(now: 1) == RunSiftSums.writeGap)
        tally.wrote(false)
        #expect(tally.wait(now: 1) == 2 * RunSiftSums.writeGap)
        for _ in 0..<100 { tally.wrote(false) }
        #expect(tally.wait(now: 1) == RunSiftSums.maxGap)
        tally.wrote(true)
        #expect(tally.wait(now: 1) == RunSiftSums.writeGap)
    }

    /// A slow write never holds the message pump; one write at most
    /// is in flight.
    @Test func aSlowWriteDoesNotHoldThePump() async throws {
        let w = World(context: AgentDefinition.Context())
        w.relays.real.withLock { $0 = LiveRunRelays() }
        w.records.siftBlock.withLock { $0 = true }
        let started = try await w.startRunning()
        let id = started.runId
        w.vms.firstChannels?.post(.siftReport(report("go-test", 100, 10)))
        await until { w.records.siftInFlight.withLock { $0 } == 1 }
        for _ in 0..<5 { w.vms.firstChannels?.post(.siftReport(report("go-test", 100, 10))) }
        w.vms.firstChannels?.post(.permissionMode(.plan))
        await until { await w.coordinator.livePermissionMode(id).reported == .plan }
        w.records.siftBlock.withLock { $0 = false }
        w.agentExits()
        _ = await w.coordinator.end(of: id)
        #expect(w.records.siftMostInFlight.withLock { $0 } == 1)
        #expect(calls(written(w)) == 6)
    }

    /// A report within the write gap is written by the writer once
    /// the gap has passed, with no later report and while the run goes on.
    @Test func aReportInsideTheGapIsWrittenLater() async throws {
        let w = World()
        let started = try await w.startRunning()
        let id = started.runId
        await w.coordinator.siftReported(id, report("ls", 10, 1))
        await until { self.calls(self.written(w)) == 1 }
        await w.coordinator.siftReported(id, report("ls", 10, 1))
        await until { self.calls(self.written(w)) == 2 }
        #expect(await w.coordinator.activeRuns.contains(id))
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }
}
