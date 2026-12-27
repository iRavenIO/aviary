import AviaryKit
import AviaryStorage

/// The Sift sums of one live run that are not written yet. The
/// coordinator owns it, so it is used only on the coordinator's actor. Every number came from
/// the agent's side of the VM: the sums are bounded, rate-limited and written at most once per
/// `writeGap`, and at the run's end. They are display data, not events.
final class RunSiftSums {
    /// The least time between two writes of one run's sums.
    static let writeGap: EpochMicroseconds = 1_000_000
    /// The most reports one run passes on in one second. The guest sends at most 50 a second
    /// and its last sums at the end; a report over the bound is dropped.
    static let maxPerSecond = 200

    private(set) var pending: [String: SiftRuleSum] = [:]
    private var lastWrite: EpochMicroseconds?
    private var windowStart: EpochMicroseconds = 0
    private var inWindow = 0
    /// True once a dropped report was logged, so a flood writes one log line.
    var droppedNoted = false
    /// True once a failed write was logged.
    var failureNoted = false
    /// The run's one writer task while sums wait.
    var writer: Task<Void, Never>?

    /// The longest wait between two tries after writes that failed.
    static let maxGap: EpochMicroseconds = 60_000_000
    /// How many writes failed one after the other.
    private(set) var failures = 0

    /// The gap before the next write: it doubles with every failed write, up to `maxGap`.
    var gap: EpochMicroseconds { min(Self.writeGap << min(failures, 10), Self.maxGap) }

    /// Notes how a write ended.
    func wrote(_ ok: Bool) { failures = ok ? 0 : failures + 1 }

    /// The microseconds until the gap since the last write has passed; 0 when it has.
    func wait(now: EpochMicroseconds) -> EpochMicroseconds {
        guard let last = lastWrite, now >= last else { return 0 }
        return max(0, gap - (now - last))
    }

    /// Adds `sum` to the pending sums; false, and nothing added, when the run is over its rate.
    func add(_ sum: SiftRuleSum, now: EpochMicroseconds) -> Bool {
        if now - windowStart >= 1_000_000 || now < windowStart {
            windowStart = now
            inWindow = 0
        }
        guard inWindow < Self.maxPerSecond else { return false }
        inWindow += 1
        pending[sum.rule] = pending[sum.rule].map { $0.adding(sum) } ?? sum
        return true
    }

    /// The pending sums to write now, taken out; empty unless `force` or `writeGap` passed.
    func take(now: EpochMicroseconds, force: Bool) -> [SiftRuleSum] {
        guard !pending.isEmpty else { return [] }
        if !force, let last = lastWrite, now - last < Self.writeGap, now >= last { return [] }
        lastWrite = now
        let sums = pending.values.sorted { $0.rule < $1.rule }
        pending.removeAll()
        return sums
    }

    /// Puts back sums whose write failed, so the next write carries them.
    func restore(_ sums: [SiftRuleSum]) {
        for sum in sums {
            pending[sum.rule] = pending[sum.rule].map { $0.adding(sum) } ?? sum
        }
    }
}
