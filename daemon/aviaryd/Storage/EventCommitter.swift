import Foundation

/// The time source of `EventCommitter`, so a test can drive batch timing by hand.
public protocol CommitClock: Sendable {
    /// Time since an origin the clock chooses.
    func now() -> Duration
    /// Returns when `now()` has reached `deadline`.
    func sleep(until deadline: Duration) async
}

/// The real clock. It does not run while the Mac sleeps (`SuspendingClock`), so a commit in
/// flight at sleep is not counted as a hang at the wake.
public struct SystemCommitClock: CommitClock {
    typealias Underlying = SuspendingClock
    private let clock = SuspendingClock()
    private let origin: SuspendingClock.Instant

    public init() { origin = SuspendingClock().now }

    public func now() -> Duration { origin.duration(to: clock.now) }

    public func sleep(until deadline: Duration) async {
        try? await clock.sleep(until: origin.advanced(by: deadline))
    }
}

/// How far a commit in flight has run past its limits.
public enum CommitStall: Sendable, Equatable {
    /// The commit passed `ceiling` and still runs: the log is slow.
    case slow
    /// The commit passed `stallLimit` and still runs: the write did not return.
    case stalled
    /// A commit reported `stalled` has now returned with success.
    case returned
}

/// Watches one commit in flight with the committer's clock. Each limit is reported at most
/// once, never after `finish`, and `finish` ends the watcher's task.
private final class CommitWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var task: Task<Void, Never>?
    private var stalled = false
    private let report: @Sendable (CommitStall) -> Void

    init(
        clock: any CommitClock, started: Duration, ceiling: Duration, stallLimit: Duration,
        report: @escaping @Sendable (CommitStall) -> Void
    ) {
        self.report = report
        let task = Task { [self] in
            await clock.sleep(until: started + ceiling)
            guard fire(.slow, report) else { return }
            await clock.sleep(until: started + max(stallLimit, ceiling))
            _ = fire(.stalled, report)
        }
        lock.withLock { self.task = task }
    }

    /// Reports under the lock, so a report never follows `finish` and the commit's own time.
    private func fire(_ stall: CommitStall, _ report: (CommitStall) -> Void) -> Bool {
        lock.withLock {
            guard !done, !Task.isCancelled else { return false }
            if stall == .stalled { stalled = true }
            report(stall)
            return true
        }
    }

    func finish(succeeded: Bool) {
        let (task, stalled) = lock.withLock {
            done = true
            return (self.task, self.stalled)
        }
        task?.cancel()
        if stalled, succeeded { report(.returned) }
    }
}

/// What `append` hands back: the caller may wait for the commit of the item's batch.
public struct CommitTicket: Sendable {
    fileprivate let completion: CommitCompletion

    /// Returns when the item's batch has been committed; throws that batch's error.
    public func wait() async throws {
        try await completion.wait()
    }
}

private final class CommitCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, Error>?
    private var waiters: [CheckedContinuation<Void, Error>] = []

    func finish(_ outcome: Result<Void, Error>) {
        let parked: [CheckedContinuation<Void, Error>] = lock.withLock {
            guard result == nil else { return [] }
            result = outcome
            defer { waiters = [] }
            return waiters
        }
        for waiter in parked { waiter.resume(with: outcome) }
    }

    func wait() async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            let done: Result<Void, Error>? = lock.withLock {
                if let result { return result }
                waiters.append(continuation)
                return nil
            }
            if let done { continuation.resume(with: done) }
        }
    }
}

/// Groups items into batches and commits them one batch at a time, in order.
///
/// It knows nothing about what an item is. `append` never waits. When no commit runs, the next
/// batch starts at once if `floor` has passed since the last start, otherwise when it has, and
/// takes every pending item. A failed commit fails every ticket of its batch and no other.
/// `ceiling` is the longest a commit may take before the log counts as slow; the committer
/// keeps it for its owner and reports each commit's duration through `onCommitTime`.
public final class EventCommitter<Item: Sendable>: @unchecked Sendable {
    public let floor: Duration
    public let ceiling: Duration
    public let capacity: Int

    private let commit: @Sendable ([Item]) async throws -> Void
    private let onCommitTime: @Sendable (Duration) -> Void
    private let onCommitStalled: (@Sendable (CommitStall) -> Void)?
    /// The second limit of a commit in flight: ten seconds is far over any commit
    /// measured and short against a run.
    public let stallLimit: Duration
    private let clock: any CommitClock

    private struct Entry {
        let item: Item
        let completion: CommitCompletion
        /// The number `append` gave it: 1, 2, 3, ... in order.
        let sequence: UInt64
    }

    private let lock = NSLock()
    private var pending: [Entry] = []
    private var loopRunning = false
    private var lastStart: Duration?
    private var roomWaiters: [CheckedContinuation<Void, Never>] = []
    /// The number of the last item appended.
    private var appended: UInt64 = 0
    /// Every item up to this number has finished its commit (batches finish in order).
    private var finished: UInt64 = 0
    /// Each `drain` with the mark it waits for.
    private var drainWaiters: [(mark: UInt64, continuation: CheckedContinuation<Void, Never>)] = []

    public init(
        floor: Duration = .milliseconds(5),
        ceiling: Duration = .milliseconds(250),
        capacity: Int,
        clock: any CommitClock = SystemCommitClock(),
        commit: @escaping @Sendable ([Item]) async throws -> Void,
        onCommitTime: @escaping @Sendable (Duration) -> Void,
        stallLimit: Duration = .seconds(10),
        onCommitStalled: (@Sendable (CommitStall) -> Void)? = nil
    ) {
        self.stallLimit = stallLimit
        self.onCommitStalled = onCommitStalled
        precondition(capacity > 0, "capacity must be positive")
        self.floor = floor
        self.ceiling = ceiling
        self.capacity = capacity
        self.clock = clock
        self.commit = commit
        self.onCommitTime = onCommitTime
    }

    /// Items waiting for a batch.
    public var pendingCount: Int { lock.withLock { pending.count } }

    public var hasRoom: Bool { lock.withLock { pending.count < capacity } }

    /// Queues `item`. Never waits. Nil when `capacity` items are pending.
    public func append(_ item: Item) -> CommitTicket? {
        let completion = CommitCompletion()
        let start: Bool? = lock.withLock {
            guard pending.count < capacity else { return nil }
            appended += 1
            pending.append(Entry(item: item, completion: completion, sequence: appended))
            let start = !loopRunning
            loopRunning = true
            return start
        }
        guard let start else { return nil }
        if start { Task { await self.run() } }
        return CommitTicket(completion: completion)
    }

    /// Returns when there is room for another item.
    public func waitForRoom() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = lock.withLock {
                if pending.count < capacity { return true }
                roomWaiters.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }

    /// Returns when every item appended before the call has finished its commit. Items
    /// appended later do not hold it, so steady traffic of one caller never holds another's
    /// drain.
    public func drain() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let done = lock.withLock {
                if finished >= appended { return true }
                drainWaiters.append((appended, continuation))
                return false
            }
            if done { continuation.resume() }
        }
    }

    private func run() async {
        while true {
            // Look before sleeping: an idle committer must not wait out the floor.
            let idle: Bool = lock.withLock {
                guard pending.isEmpty else { return false }
                loopRunning = false
                return true
            }
            if idle { return }
            let due: Duration? = lock.withLock { lastStart.map { $0 + floor } }
            if let due, clock.now() < due { await clock.sleep(until: due) }

            // Nothing else takes items, so the batch is not empty here.
            let taken: (batch: [Entry], room: [CheckedContinuation<Void, Never>]) = lock.withLock {
                let batch = pending
                pending = []
                lastStart = clock.now()
                let room = roomWaiters
                roomWaiters = []
                return (batch, room)
            }
            for waiter in taken.room { waiter.resume() }

            let started = clock.now()
            // A commit that never returns is reported while it runs.
            let watch = onCommitStalled.map {
                CommitWatch(
                    clock: clock, started: started, ceiling: ceiling, stallLimit: stallLimit,
                    report: $0)
            }
            let outcome: Result<Void, Error>
            var succeeded = false
            do {
                try await commit(taken.batch.map(\.item))
                outcome = .success(())
                succeeded = true
            } catch {
                outcome = .failure(error)
            }
            watch?.finish(succeeded: succeeded)
            onCommitTime(clock.now() - started)
            for entry in taken.batch { entry.completion.finish(outcome) }
            let reached: [CheckedContinuation<Void, Never>] = lock.withLock {
                if let last = taken.batch.last { finished = last.sequence }
                let done = drainWaiters.filter { $0.mark <= finished }.map(\.continuation)
                drainWaiters.removeAll { $0.mark <= finished }
                return done
            }
            for waiter in reached { waiter.resume() }
        }
    }
}
