import AviaryKit
import AviaryStorage
import AviaryVM
import Foundation
import Synchronization
import Testing

@testable import AviaryImages

/// A build host whose memory is the real `MemoryBudget`, as the VM manager's is: a start
/// reserves the build VM's memory (waiting first in, first out) and the check reads the budget.
/// The VM itself is the fake one. No VM boots.
private final class BudgetedHost: BuildVMHost {
    let budget: MemoryBudget
    let inner: FakeBuildHost

    init(budget: MemoryBudget, inner: FakeBuildHost) {
        self.budget = budget
        self.inner = inner
    }

    func startBuildVM(_ request: VMStartRequest, sinks: VMSinks) async throws(AviaryError)
        -> any BuildVMSession
    {
        let memory = LinuxConfig.clampedMemorySize(request.memorySize)
        let available = await budget.availableBytes
        let waiting = sinks.waitingForMemory
        _ = try await budget.reserve(memory) { waiting?(memory, available) }
        return try await inner.startBuildVM(request, sinks: sinks)
    }

    func memoryCheck(_ memorySize: UInt64) async -> MemoryCheck {
        await budget.check(LinuxConfig.clampedMemorySize(memorySize))
    }
}

/// Review 1 of W11-DAEMON-1, M3: a base build beside active runs and the memory budget.
@Suite(.timeLimit(.minutes(1))) struct BaseBuildMemoryTests {
    /// A budget of 8 GB with 6 GB held by "runs": the Small build VM (4 GB) does not fit.
    private static func fullBudget() async throws -> (MemoryBudget, MemoryReservation) {
        let budget = MemoryBudget(totalBytes: 8 * gib)
        let runs = try await budget.reserve(6 * gib)
        return (budget, runs)
    }

    private static func harness(_ budget: MemoryBudget) async throws -> BaseHarness {
        try await BaseHarness(host: { folder in
            BudgetedHost(budget: budget, inner: FakeBuildHost(folder: folder, clock: TestClock()))
        })
    }

    @Test func aPersonsBuildThatDoesNotFitIsRefusedAtOnce() async throws {
        let (budget, _) = try await Self.fullBudget()
        let h = try await Self.harness(budget)
        var request = h.request()
        request.trigger = .manual
        request.memory = .refuse
        var refusal: AviaryError?
        do {
            _ = try await h.builder.build(request)
        } catch {
            refusal = error
        }
        let rows = try await h.builds()
        let waiting = await budget.waitingCount
        let calls = h.tool.calls
        await h.remove()
        #expect(refusal?.code == .capacity)
        #expect(
            refusal?.message
                == "Not enough free memory to build beside the active runs: the build VM needs "
                + "4.0 GB and 2.0 GB is free. Stop a run or try again later.")
        #expect(rows.isEmpty, "a refused build records nothing")
        #expect(!calls.contains("fetch"), "nothing is downloaded")
        #expect(waiting == 0, "the build never queues in front of run starts")
    }

    @Test func aPersonsBuildThatFitsIsBuilt() async throws {
        let budget = MemoryBudget(totalBytes: 8 * gib)
        let h = try await Self.harness(budget)
        let outcome = try await h.builder.build(h.request())
        await h.remove()
        #expect(h.request().memory == .refuse, "a manual build is refused, not queued")
        #expect(outcome.report.outcome == .built)
    }

    @Test func aRunStartsBuildWaitsOutsideTheQueueUntilMemoryIsFree() async throws {
        let (budget, runs) = try await Self.fullBudget()
        let h = try await Self.harness(budget)
        var request = BaseBuildRequest(
            agent: BaseHarness.agent, trigger: .guestUpdate, diskBytes: FakeImageBuilder.rawBytes)
        #expect(request.memory == .waitUpTo(BuildMemoryRule.runStartWait))
        request.memory = .waitUpTo(.seconds(10))
        let builder = h.builder
        let build = Task { try await builder.build(request) }
        // The build reaches its VM start and waits there; it holds no place in the budget's
        // queue, so a run that fits still starts.
        var running = false
        for _ in 0..<400 where !running {
            running = try await h.builds().first?.state == .running
            if !running { try await Task.sleep(for: .milliseconds(10)) }
        }
        try await Task.sleep(for: .milliseconds(200))
        let waitingWhileFull = await budget.waitingCount
        let aRunThatFits = await budget.check(1 * gib)
        await budget.release(runs)
        let outcome = try await build.value
        let rows = try await h.builds()
        await h.remove()
        #expect(running)
        #expect(waitingWhileFull == 0)
        #expect(aRunThatFits.fits)
        #expect(outcome.report.outcome == .built, "\(outcome.report.message ?? "")")
        #expect(rows.first?.trigger == .guestUpdate, "a run's build is not recorded as manual")
    }

    @Test func aRunStartsBuildThatWaitsTooLongFailsWithASentence() async throws {
        let (budget, _) = try await Self.fullBudget()
        let h = try await Self.harness(budget)
        var request = h.request()
        request.trigger = .base
        request.memory = .waitUpTo(.seconds(1))
        let outcome = try await h.builder.build(request)
        let waiting = await budget.waitingCount
        await h.remove()
        #expect(outcome.report.outcome == .failed)
        #expect(
            outcome.report.message
                == "The build waited 1 second for free memory beside the active runs and "
                + "stopped: the build VM needs 4.0 GB and 2.0 GB is free. Stop a run or try "
                + "again later.")
        #expect(waiting == 0)
    }

    @Test func theCheckIsReadOnlyAndRespectsTheQueue() async throws {
        let budget = MemoryBudget(totalBytes: 8 * gib)
        let held = try await budget.reserve(6 * gib)
        let small = MemoryCheck(bytes: 2 * gib, freeBytes: 2 * gib, fits: true)
        #expect(await budget.check(2 * gib) == small)
        #expect(await budget.check(4 * gib).fits == false)
        #expect(await budget.reservedBytes == 6 * gib, "a check reserves nothing")
        // A request that waits goes first: nothing fits beside it, even a small size.
        let waiter = Task { try await budget.reserve(4 * gib) }
        for _ in 0..<200 where await budget.waitingCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await budget.check(1 * gib).fits == false)
        await budget.release(held)
        let granted = try await waiter.value
        await budget.release(granted)
        #expect(await budget.check(4 * gib).fits)
    }
}
