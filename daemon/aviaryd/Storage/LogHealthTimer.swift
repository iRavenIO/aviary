import Foundation
import Synchronization

/// The timer of the log health. While at least one run lives it checks the free disk
/// every `interval`, whether or not any commit happens, and runs a small probe write on the
/// database. A probe that has not returned by the next tick is reported as `slow`, and one that
/// has not returned after `stallLimit` as `stalled`, once each. So a hung database is noticed
/// when the gateway is idle too. The timer stops when no run lives.
///
/// It uses the committer's clock, so a test moves time by hand. It starts no watcher task: a
/// probe in flight is looked at on the next tick.
public final class LogHealthTimer: Sendable {
    public static let defaultInterval: Duration = .seconds(5)

    private let clock: any CommitClock
    private let interval: Duration
    private let stallLimit: Duration
    private let liveRuns: @Sendable () async -> Int
    private let checkDisk: @Sendable () async -> Void
    private let probe: (@Sendable () async throws -> Void)?
    private let onStall: @Sendable (CommitStall) -> Void
    private let onProbeTime: @Sendable (Duration) -> Void

    private struct Probe {
        let id: Int
        let started: Duration
        var slowReported = false
        var stalledReported = false
    }

    private struct State {
        var loop: Task<Void, Never>?
        var generation = 0
        var probe: Probe?
        var probes = 0
        var stopped = false
        /// The number of the newest `evaluate`; an older one that finishes later is dropped.
        var evaluations = 0
    }

    private let state = Mutex(State())

    /// - liveRuns: how many runs (or VMs) live now.
    /// - checkDisk: the log health's disk check.
    /// - probe: a small write that goes through the same writer as the log; nil for none.
    /// - onStall: where a probe's `slow` and `stalled` go (the log health's `commitStalled`).
    /// - onProbeTime: the duration of each probe that returned (the log health's `commitTime`),
    ///   so `slow` ends on an idle gateway too.
    public init(
        clock: any CommitClock = SystemCommitClock(),
        interval: Duration = LogHealthTimer.defaultInterval, stallLimit: Duration = .seconds(10),
        liveRuns: @escaping @Sendable () async -> Int,
        checkDisk: @escaping @Sendable () async -> Void,
        probe: (@Sendable () async throws -> Void)? = nil,
        onStall: @escaping @Sendable (CommitStall) -> Void,
        onProbeTime: @escaping @Sendable (Duration) -> Void = { _ in }
    ) {
        self.onProbeTime = onProbeTime
        self.clock = clock
        self.interval = interval
        self.stallLimit = stallLimit
        self.liveRuns = liveRuns
        self.checkDisk = checkDisk
        self.probe = probe
        self.onStall = onStall
    }

    /// Whether the timer's loop runs.
    public var isRunning: Bool { state.withLock { $0.loop != nil } }

    /// Looks at the number of live runs: starts the loop when the first run lives, ends it when
    /// the last one is gone. Call it when a VM starts or stops.
    public func evaluate() async {
        let number = state.withLock { s -> Int in
            s.evaluations += 1
            return s.evaluations
        }
        let live = await liveRuns() > 0
        state.withLock { s in
            // A newer evaluation read the count later: this answer is stale.
            guard !s.stopped, s.evaluations == number else { return }
            if live, s.loop == nil {
                s.generation += 1
                let generation = s.generation
                s.loop = Task { [self] in await loop(generation) }
            } else if !live, let loop = s.loop {
                loop.cancel()
                s.loop = nil
            }
        }
    }

    /// Ends the timer for good (the daemon's stop).
    public func stop() {
        state.withLock { s in
            s.stopped = true
            s.loop?.cancel()
            s.loop = nil
        }
    }

    private func loop(_ generation: Int) async {
        while !Task.isCancelled {
            await clock.sleep(until: clock.now() + interval)
            guard !Task.isCancelled else { return }
            guard await liveRuns() > 0 else {
                state.withLock { s in
                    if s.generation == generation { s.loop = nil }
                }
                // A run may have started while the loop was ending, and its evaluation saw the
                // loop still running: look again.
                await evaluate()
                return
            }
            await tick()
        }
    }

    /// One tick: the disk, then the probe.
    func tick() async {
        await checkDisk()
        guard let probe else { return }
        let now = clock.now()
        let report: CommitStall? = state.withLock { s in
            guard var running = s.probe else { return nil }
            let age = now - running.started
            if age >= stallLimit, !running.stalledReported {
                running.stalledReported = true
                running.slowReported = true
                s.probe = running
                return .stalled
            }
            if !running.slowReported {
                running.slowReported = true
                s.probe = running
                return .slow
            }
            return nil
        }
        if let report { onStall(report) }
        // One probe at a time: a hung write is not piled up.
        let id: Int? = state.withLock { s in
            guard s.probe == nil else { return nil }
            s.probes += 1
            s.probe = Probe(id: s.probes, started: now)
            return s.probes
        }
        guard let id else { return }
        Task { [self] in
            // A failed probe is not a stall: the writers report their own failures.
            let answered = (try? await probe()) != nil
            if answered { onProbeTime(clock.now() - now) }
            let stalled = state.withLock { s in
                guard let probe = s.probe, probe.id == id else { return false }
                s.probe = nil
                return probe.stalledReported
            }
            if answered, stalled { onStall(.returned) }
        }
    }
}
