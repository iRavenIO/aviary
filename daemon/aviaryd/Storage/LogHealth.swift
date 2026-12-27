import AviaryKit
import Foundation
import Synchronization

/// The state of the log.
public enum LogHealthState: Sendable, Equatable {
    /// Commits finish under the ceiling.
    case healthy
    /// The last commit took longer than the ceiling. The next commit under it ends this.
    case slow
    /// A write or a flush failed, or free space reached the reserve. Only `resume` ends this.
    case failed(String)

    public var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

/// Watches the log and pauses every VM when it cannot be written.
///
/// `failed` is reached by a write or flush error (`writeFailed`) or by free space under the
/// reserve (`checkDisk`: the disk pause
/// at 2 GiB comes first and ends by itself). On it the health calls `pause` once with a
/// message for the person, removes the reserve file and writes the failure record in its space.
/// Nothing but `resume` leaves `failed`: not a fast commit, not freed space, not a wake. There is
/// one exception: a log failed only for a write that did not return heals once
/// that write returned with success and a test commit finishes within `healLimit` (`healing`).
/// Otherwise `resume` is called for the person's Resume only; it makes the reserve again, runs a test commit, and
/// only when that commit succeeds becomes `healthy` and calls `unpause`.
public final class LogHealth: Sendable {
    /// The message of the pause, for the person.
    public static func pauseMessage(_ reason: String) -> String {
        "Aviary cannot write its log (\(reason)), so every run is paused and nothing goes "
            + "unrecorded. Free some disk space if the disk is full, then choose Resume."
    }

    public let ceiling: Duration
    public let reserveBytes: UInt64

    private let folder: DataFolder
    private let freeSpace: @Sendable () throws -> UInt64
    private let pause: @Sendable (String) async -> Void
    private let unpause: @Sendable () async -> Void
    private let writeFailureRecord: @Sendable (String) async throws -> Void
    private let onChange: @Sendable (LogHealthState) -> Void
    private let report: @Sendable (String) -> Void
    private let clock: any CommitClock
    /// The write that shows the log works again. Nil: the log never heals by itself.
    private let testCommit: (@Sendable () async throws -> Void)?
    private let writeRecoveryRecord: @Sendable (Duration) async throws -> Void
    /// The limit of a commit in flight while an own long write is open.
    public static let longWriteLimit: Duration = .seconds(300)

    /// How long a commit that waited behind an own long write may still take once it ended.
    public static let stallAfterLongWrite: Duration = .seconds(10)
    private struct Current {
        var state = LogHealthState.healthy
        /// Counts every failure, also one while already `failed`, so a resume whose test commit
        /// raced with a new failure does not end it, and a resume's effects queued before a newer
        /// failure are dropped.
        var failures = 0
        /// The last effect queued. Every `pause` and `unpause` runs after the one before it, in
        /// the order the state changed under this lock; `onChange` is called under the lock
        /// itself, so it too follows that order.
        var lastEffect: Task<Void, Never>?
        /// The free space could not be read at the last look; reported once per streak.
        var freeSpaceUnknown = false
        /// Own long writes that are open, and the count of commits that returned, so
        /// a stall that was put off can tell whether the commit is still the same one.
        var longWrites = 0
        var commits = 0
        var deferredStall: Int?
        /// The only failures since the log was healthy are writes that did not return.
        var healable = false
        var stalledAt: Duration?
        var healedAt: Duration?
        var healTask: Task<Void, Never>?
    }

    /// A stall this soon after a healing by itself heals only after three good test writes.
    public static let healAgainAfter: Duration = .seconds(5 * 60)
    /// The wait between two test writes of a healing.
    public static let healInterval: Duration = .seconds(5)
    /// The longest a test write of a healing may take.
    public static let healLimit: Duration = .seconds(2)

    private let current = Mutex(Current())
    /// The resume that runs now.
    private let resuming = Mutex<Task<String?, Never>?>(nil)
    /// The last report of `reportStall`.
    private let reports = Mutex<Task<Void, Never>?>(nil)

    /// - Parameters:
    ///   - folder: the data folder that holds the reserve file.
    ///   - ceiling: a commit longer than this makes the log `slow`.
    ///   - freeSpace: the free bytes of the data folder's volume; tests pass a fake.
    ///   - pause: pauses every VM for the reason `log` with the message given.
    ///   - unpause: takes the reason `log` away from every VM.
    ///   - writeFailureRecord: writes the failure record and the end markers, in the reserve's
    ///     space.
    ///   - onChange: each new state, for the sink and the app.
    ///   - report: a line for the daemon log and the person, for a fault the health cannot act
    ///     on (the reserve or the failure record could not be handled, the free space is not
    ///     known). The default writes to standard error.
    public init(
        folder: DataFolder,
        ceiling: Duration = .milliseconds(250),
        reserveBytes: UInt64 = DataFolder.logReserveBytes,
        freeSpace: (@Sendable () throws -> UInt64)? = nil,
        pause: @escaping @Sendable (String) async -> Void,
        unpause: @escaping @Sendable () async -> Void,
        writeFailureRecord: @escaping @Sendable (String) async throws -> Void,
        onChange: @escaping @Sendable (LogHealthState) -> Void = { _ in },
        report: @escaping @Sendable (String) -> Void = LogHealth.standardError,
        clock: any CommitClock = SystemCommitClock(),
        testCommit: (@Sendable () async throws -> Void)? = nil,
        writeRecoveryRecord: @escaping @Sendable (Duration) async throws -> Void = { _ in }
    ) {
        self.testCommit = testCommit
        self.writeRecoveryRecord = writeRecoveryRecord
        self.clock = clock
        self.folder = folder
        self.ceiling = ceiling
        self.reserveBytes = reserveBytes
        let root = folder.root
        self.freeSpace = freeSpace ?? { try Self.volumeFreeBytes(at: root) }
        self.pause = pause
        self.unpause = unpause
        self.writeFailureRecord = writeFailureRecord
        self.onChange = onChange
        self.report = report
    }

    /// Writes `line` to standard error, the default of `report`.
    public static let standardError: @Sendable (String) -> Void = { line in
        FileHandle.standardError.write(Data("log: \(line)\n".utf8))
    }

    /// Queues `body` after every effect queued before it. Call only while holding `current`, so
    /// the effects run in the order of the state changes.
    private static func chain(
        _ c: inout Current, _ body: @escaping @Sendable () async -> Void
    ) -> Task<Void, Never> {
        let previous = c.lastEffect
        let task = Task {
            await previous?.value
            await body()
        }
        c.lastEffect = task
        return task
    }

    public var state: LogHealthState { current.withLock { $0.state } }

    /// Makes the reserve file at the daemon's start. A failure makes the log `failed`.
    public func start() async {
        do {
            try folder.makeLogReserve(bytes: reserveBytes)
        } catch {
            await fail("the log reserve could not be made: \(Self.text(error))")
            return
        }
        await checkDisk()
    }

    /// The duration of one commit (the committer's `onCommitTime`). Moves between `healthy`
    /// and `slow` only; it never ends `failed`.
    public func commitTime(_ duration: Duration) {
        current.withLock { c in
            c.commits += 1
            c.deferredStall = nil
            let next: LogHealthState
            switch c.state {
            case .failed: return
            case .healthy, .slow: next = duration > ceiling ? .slow : .healthy
            }
            guard next != c.state else { return }
            c.state = next
            // Under the lock, so a late `.slow` can never follow a failure's `.failed`.
            onChange(next)
        }
    }

    /// A commit in flight passed a limit. `slow` makes a healthy log slow while the
    /// commit still runs; `stalled` fails the log with the reason "a write did not return". A
    /// commit that returns later reports its time through `commitTime`, which never ends
    /// `failed`.
    public func commitStalled(_ stall: CommitStall) async {
        switch stall {
        case .slow:
            current.withLock { c in
                // An own long write holds the writer on purpose: it is not shown as slow.
                guard c.state == .healthy, c.longWrites == 0 else { return }
                c.state = .slow
                onChange(.slow)
            }
        case .returned:
            heal()
        case .stalled:
            // During an own long write the limit is longWriteLimit, not the committer's.
            let waiting: Int? = current.withLock { c in
                guard c.longWrites > 0 else { return nil }
                c.deferredStall = c.commits
                return c.commits
            }
            guard let waiting else {
                await fail(Self.stalledReason)
                return
            }
            let clock = clock
            Task { [self] in
                await clock.sleep(until: clock.now() + Self.longWriteLimit)
                let still = current.withLock {
                    $0.deferredStall == waiting && $0.commits == waiting
                }
                if still { await fail(Self.stalledReason) }
            }
        }
    }

    /// Opens a mark of an own long write (see `LongWriteMark`).
    public func beginLongWrite() {
        current.withLock { $0.longWrites += 1 }
    }

    /// Closes a mark. When the last one closes while a commit that stalled in the meantime has
    /// not returned, that commit gets `stallAfterLongWrite` from now: it could not start before
    /// the long write let go of the writer. The log fails when it has not returned by then and
    /// no other long write is open.
    public func endLongWrite() {
        let waiting: Int? = current.withLock { c in
            guard c.longWrites > 0 else { return nil }
            c.longWrites -= 1
            return c.longWrites == 0 && c.deferredStall == c.commits ? c.commits : nil
        }
        guard let waiting else { return }
        let clock = clock
        let deadline = clock.now() + Self.stallAfterLongWrite
        Task { [self] in
            await clock.sleep(until: deadline)
            let still = current.withLock {
                $0.longWrites == 0 && $0.deferredStall == waiting && $0.commits == waiting
            }
            if still { await fail(Self.stalledReason) }
        }
    }

    /// How the reason of a failure for a full disk begins.
    public static let diskFullReason = "the disk is nearly full"

    /// The reason of the failure of a write that did not return.
    public static let stalledReason = "a write did not return"

    /// A write or a flush of the log failed.
    public func writeFailed(_ reason: String) async {
        await fail(reason)
    }

    /// Fails the log when free space is under the reserve. More free space never
    /// ends `failed`.
    public func checkDisk() async {
        let free: UInt64
        do {
            free = try freeSpace()
        } catch {
            // Unknown is not plenty. Say so once per streak, so the gap is visible.
            let first = current.withLock { c in
                defer { c.freeSpaceUnknown = true }
                return !c.freeSpaceUnknown
            }
            if first {
                report(
                    "The free space of the data folder cannot be read (\(Self.text(error))); "
                        + "the log's disk reserve is not checked until it can be.")
            }
            return
        }
        current.withLock { $0.freeSpaceUnknown = false }
        if free < reserveBytes {
            await fail("\(Self.diskFullReason): \(free) bytes free")
        }
    }

    /// Whether the last look at the free space failed.
    public var freeSpaceUnknown: Bool { current.withLock { $0.freeSpaceUnknown } }

    /// Removes the reserve file, so the failure record has room. An error is reported; the
    /// record is still tried.
    public func releaseReserve() {
        do {
            try folder.releaseLogReserve()
        } catch {
            report("The log reserve could not be removed: \(Self.text(error)).")
        }
    }

    /// The person's Resume. Makes the reserve again and runs `testCommit`; only when
    /// both succeed is the log `healthy` and `unpause` called. Returns nil on success, else why
    /// the log stays `failed`. When the log is not `failed`, does nothing and returns nil.
    @discardableResult
    public func resume(
        testCommit: @escaping @Sendable () async throws -> Void
    ) async -> String? {
        let seen = current.withLock { $0.state.isFailed ? $0.failures : nil }
        guard let seen else { return nil }
        return await sharedResume(seen: seen, testCommit: testCommit)
    }

    /// The write that did not return has returned: a test write is tried every `healInterval`
    /// until one is within `healLimit`, or three in a row soon after an earlier healing. The VMs
    /// stay paused all the while. Another failure ends it.
    private func healing(_ testCommit: @escaping @Sendable () async throws -> Void) async {
        // The stall is paused for and recorded first.
        await current.withLock { $0.lastEffect }?.value
        var good = 0
        var streak: Int?
        while true {
            let found: (seen: Int, since: Duration, needed: Int)? = current.withLock { c in
                guard c.state.isFailed, c.healable else { return nil }
                let soon = c.healedAt.map { clock.now() - $0 < Self.healAgainAfter } == true
                return (c.failures, c.stalledAt ?? clock.now(), soon ? 3 : 1)
            }
            guard let found else { return }
            if streak != found.seen { (streak, good) = (found.seen, 0) }
            // One write at a time: a slow one is waited for, never piled up.
            let started = clock.now()
            do {
                try await testCommit()
            } catch {
                current.withLock { $0.healable = false }
                report("The test write of the log failed (\(Self.text(error))); choose Resume.")
                return
            }
            good = clock.now() - started <= Self.healLimit ? good + 1 : 0
            // A failure that came during the write starts the count again.
            let same = current.withLock {
                $0.state.isFailed && $0.healable && $0.failures == found.seen
            }
            if good >= found.needed, same {
                if await sharedResume(seen: found.seen, testCommit: {}) == nil {
                    current.withLock { $0.healedAt = clock.now() }
                    do {
                        try await writeRecoveryRecord(clock.now() - found.since)
                    } catch {
                        report(
                            "The healing of the log could not be written down "
                                + "(\(Self.text(error))).")
                    }
                    return
                }
                // The reserve could not be made again: a full disk is a failure of its own.
                await checkDisk()
                good = 0
            }
            await clock.sleep(until: clock.now() + Self.healInterval)
        }
    }

    /// Starts the healing by itself, unless it runs already.
    private func heal() {
        guard let testCommit else { return }
        current.withLock { c in
            guard c.healTask == nil, c.state.isFailed, c.healable else { return }
            c.healTask = Task { [self] in
                await healing(testCommit)
                current.withLock { $0.healTask = nil }
            }
        }
    }

    /// Returns when no healing runs.
    func healingEnded() async {
        while let task = current.withLock({ $0.healTask }) { await task.value }
    }

    /// Passes a limit's report on, after every report passed on before it: `returned` never
    /// gets ahead of its `stalled`. Returns at once.
    public func reportStall(_ stall: CommitStall) {
        reports.withLock { tail in
            let previous = tail
            tail = Task { [self] in
                await previous?.value
                await commitStalled(stall)
            }
        }
    }

    /// Returns when every report passed on so far is handled.
    func reportsDelivered() async {
        await reports.withLock { $0 }?.value
    }

    /// One resume at a time: a second caller waits for the one that runs and gets its answer.
    private func sharedResume(
        seen: Int, testCommit: @escaping @Sendable () async throws -> Void
    ) async -> String? {
        let task = resuming.withLock { running in
            if let running { return running }
            let task = Task { [self] in
                let why = await apply(seen: seen, testCommit: testCommit)
                resuming.withLock { $0 = nil }
                return why
            }
            running = task
            return task
        }
        return await task.value
    }

    private func apply(
        seen: Int, testCommit: @Sendable () async throws -> Void
    ) async -> String? {
        do {
            let free = try freeSpace()
            // A resume needs room for the reserve and the same again above it, so
            // the new reserve does not put the log back under its mark at once.
            let (needed, overflow) = reserveBytes.multipliedReportingOverflow(by: 2)
            if overflow || free < needed { return "the disk is still nearly full" }
            try folder.makeLogReserve(bytes: reserveBytes)
            try await testCommit()
        } catch {
            return Self.text(error)
        }
        let applied = AppliedFlag()
        let left = current.withLock { c -> Task<Void, Never>?? in
            guard c.state.isFailed else { return .some(nil) }
            guard c.failures == seen else { return nil }
            c.state = .healthy
            onChange(.healthy)
            // The unpause runs in order with the pauses, and is dropped when a newer
            // failure came after this resume: a resume never undoes it.
            return Self.chain(&c) { [self] in
                guard current.withLock({ $0.failures == seen }) else { return }
                applied.set()
                await unpause()
            }
        }
        guard let left else { return "the log failed again during the resume" }
        guard let left else { return nil }
        await left.value
        guard applied.isSet else { return "the log failed again during the resume" }
        return nil
    }

    /// The first failure pauses, frees the reserve and writes the record; a later one only
    /// keeps the state.
    private func fail(_ reason: String) async {
        let effect = current.withLock { c -> Task<Void, Never>? in
            c.failures += 1
            let stall = reason == Self.stalledReason
            guard !c.state.isFailed else {
                if !stall { c.healable = false }
                return nil
            }
            c.healable = stall
            c.stalledAt = clock.now()
            c.state = .failed(reason)
            onChange(.failed(reason))
            return Self.chain(&c) { [self] in
                await pause(Self.pauseMessage(reason))
                // A resume that came while the pause ran made the reserve again: keep it.
                if state.isFailed { releaseReserve() }
                do {
                    try await writeFailureRecord(reason)
                } catch {
                    // The runs' traces carry no reason; say so in the log and to the person.
                    report(
                        "The failure of the log could not be written to the runs' traces "
                            + "(\(Self.text(error))). The log failed because: \(reason).")
                }
            }
        }
        await effect?.value
    }

    /// Whether a resume's queued effects ran.
    private final class AppliedFlag: Sendable {
        private let value = Atomic<Bool>(false)
        func set() { value.store(true, ordering: .sequentiallyConsistent) }
        var isSet: Bool { value.load(ordering: .sequentiallyConsistent) }
    }

    private static func text(_ error: Error) -> String {
        (error as? AviaryError)?.message ?? "\(error)"
    }

    private static func volumeFreeBytes(at root: URL) throws -> UInt64 {
        let values = try root.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey
        ])
        guard let free = values.volumeAvailableCapacityForImportantUsage else {
            throw AviaryError(.internal, message: "The free space of \(root.path) is not known.")
        }
        return UInt64(max(0, free))
    }
}

extension LogHealth {
    /// A real commit, made durable like every other: the same value written back.
    public static func testWrite(_ database: AviaryDatabase) async throws {
        try await database.write { db in
            let version = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            try db.execute(sql: "PRAGMA user_version = \(version)")
        }
    }

    /// Writes the healing by itself as a `system` event of every live run, beside the failure
    public static func writeRecoveryEvents(
        after stalled: Duration, to database: AviaryDatabase, at time: EpochMicroseconds
    ) async throws {
        try await database.write { db in
            for run in try db.activeRuns() {
                try db.appendEvent(
                    Event(
                        runId: run.id, id: 0, ts: time, kind: .system, source: .hostVM,
                        trust: .host,
                        summary: "The log of Aviary works again after "
                            + "\(stalled.components.seconds) seconds; the run goes on.",
                        status: .ok,
                        attrs: .object(["logHealed": .bool(true)])))
            }
        }
    }

    /// Writes the failure as a `system` event of every live run, so the trace of
    /// each run shows why it stopped. Called after the reserve is released, so the write has
    /// room. Returns the number of runs that got the event.
    @discardableResult
    public static func writeFailureEvents(
        _ reason: String, to database: AviaryDatabase, at time: EpochMicroseconds
    ) async throws -> Int {
        try await database.write { db in
            let runs = try db.activeRuns()
            for run in runs {
                try db.appendEvent(
                    Event(
                        runId: run.id, id: 0, ts: time, kind: .system, source: .hostVM,
                        trust: .host,
                        summary: "The log of Aviary failed: \(reason)", status: .error,
                        attrs: .object(["logFailed": .bool(true), "reason": .string(reason)])))
            }
            return runs.count
        }
    }
}
