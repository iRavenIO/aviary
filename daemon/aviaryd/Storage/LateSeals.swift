import AviaryKit
import Foundation
import GRDB
import Synchronization

// A record that comes after a run's end (a loss of the gateway, an access request
// that expired, a change of a setting) is sealed in the transaction that writes it. Without it
// an honest run reads as one with an unsealed tail.
//
// `insertEvent` notes each run it writes to, with the first `seq` it wrote. Before the
// transaction ends, every noted run whose state is an end state gets one seal, however many
// records it got. A run that has not ended is left to its heartbeats and its end. The record and
// its seal are one transaction, so a crash leaves both or neither.
//
// Such a seal signs only what this transaction wrote: the newest valid seal must be
// directly below the first record of the write. When anything stands between, nobody here knows
// who wrote it. Then the record is stored, there is no seal, and the verifier goes on saying
// `unsealed-tail`. The person looks at the run and seals it with `aviary log reseal`.

/// The step that seals an ended run. The run store sets it, since it holds the keys. Without one
/// (a tool that opens the database, a test) nothing is sealed here.
public final class LateSealer: Sendable {
    private struct Source: Sendable {
        let keys: @Sendable () -> SealKeyState
        let now: @Sendable () -> EpochMicroseconds
    }

    /// Records of an ended run that this process wrote while it had no keys.
    private struct Waiting {
        /// The `seq` of the seal directly below them; nil for the end of a run, which is sealed
        /// as an end is, over everything since the newest seal.
        let below: Int64?
        /// The run's head after the last of them.
        var head: SealHead
    }

    private let source = Mutex<Source?>(nil)
    private let waiting = Mutex<[RunID: Waiting]>([:])

    public func set(
        keys: @escaping @Sendable () -> SealKeyState,
        now: @escaping @Sendable () -> EpochMicroseconds
    ) {
        source.withLock { $0 = Source(keys: keys, now: now) }
    }

    /// Seals the ended runs this transaction wrote to. It writes with `db` directly, never through
    /// `AviaryDatabase.write`, and takes the notes first, so it cannot start itself again.
    func sealEnded(in db: GRDB.Database) throws {
        let runs = db.takeWrittenRuns()
        guard !runs.isEmpty, let source = source.withLock({ $0 }) else { return }
        for (run, first) in runs {
            let state = try String.fetchOne(
                db, sql: "SELECT state FROM runs WHERE id = ?", arguments: [run.rawValue])
            guard let state, RunState(rawValue: state)?.isEnded == true else { continue }
            try seal(run, first: first, source, in: db)
        }
        // What the step itself wrote needs no second round.
        _ = db.takeWrittenRuns()
    }

    private func seal(_ run: RunID, first: Int64, _ source: Source, in db: GRDB.Database) throws {
        let reason: String
        switch source.keys() {
        case .ready(let keys):
            let fault = try Self.attempt(run, in: db) {
                try Seals.sealLate(
                    run.rawValue, first: first, keys: keys, ts: source.now(), in: db)
            }
            // It waits for the person who confirms the older log, as it waits for the keys.
            if fault?.isMarkRefusal == true { _ = try add(run, first: first, in: db) }
            return
        case .pending:
            reason = "the seal keys were still loading when a record came after the end of the run"
        case .unavailable(let why):
            reason = why
        }
        // Over a tail of somebody else no reason is noted: it would take the place of
        // `unsealed-tail` in the verdict.
        guard try add(run, first: first, in: db) else { return }
        try Self.attempt(run, in: db) {
            try Seals.noteUnavailable(
                runId: run.rawValue, event: false, reason: reason, ts: source.now(), in: db)
        }
    }

    /// The marks that a run is held against, when the keys are there.
    var marks: SealMarks? {
        guard let source = source.withLock({ $0 }), case .ready(let keys) = source.keys() else {
            return nil
        }
        return keys.marks
    }

    // MARK: Without the keys

    /// The end of `run` could not be sealed because there were no keys. It is when they come.
    public func waitForKeys(_ run: RunID, in db: GRDB.Database) throws {
        guard let head = try Self.head(run, in: db) else { return }
        waiting.withLock { $0[run] = Waiting(below: nil, head: head) }
    }

    /// Notes a late write that waits for the keys. False when the record below it is neither
    /// under the newest seal nor one that waits already.
    private func add(_ run: RunID, first: Int64, in db: GRDB.Database) throws -> Bool {
        guard let head = try Self.head(run, in: db), head.seq >= first else { return false }
        let below = try String.fetchOne(
            db, sql: "SELECT hash FROM events WHERE runId = ? AND id = ?",
            arguments: [run.rawValue, first - 1])
        let isSealed = try Seals.lastSealed(runId: run.rawValue, in: db)?.seq == first - 1
        return waiting.withLock { all in
            if let known = all[run], known.head.seq == first - 1, known.head.head == below {
                all[run]?.head = head
                return true
            }
            guard isSealed else { return false }
            all[run] = Waiting(below: first - 1, head: head)
            return true
        }
    }

    /// Seals the runs that wait, once the keys are there. A run whose head is not the one this
    /// process left is passed by: somebody else wrote to it.
    func sealWaiting(in db: GRDB.Database) throws {
        guard let source = source.withLock({ $0 }), case .ready(let keys) = source.keys() else {
            return
        }
        let runs = waiting.withLock { $0 }
        guard !runs.isEmpty else { return }
        let ts = source.now()
        var refused = Set<RunID>()
        for (run, item) in runs {
            let fault = try Self.attempt(run, in: db) {
                guard try Seals.runHead(run.rawValue, in: db) == item.head else { return }
                if let below = item.below {
                    try Seals.sealLate(run.rawValue, first: below + 1, keys: keys, ts: ts, in: db)
                } else {
                    try Seals.sealRun(run.rawValue, keys: keys, ts: ts, in: db)
                }
            }
            if fault?.isMarkRefusal == true { refused.insert(run) }
        }
        // The `run-head` entries of the ends that waited.
        try Self.attempt(nil, in: db) { try Seals.sealInstall(keys: keys, ts: ts, in: db) }
        waiting.withLock { all in
            for (run, item) in runs where all[run]?.head == item.head && !refused.contains(run) {
                all[run] = nil
            }
        }
    }

    // MARK: Helpers

    /// `Seals.runHead`, or nil for a run whose head is not right.
    private static func head(_ run: RunID, in db: GRDB.Database) throws -> SealHead? {
        do { return try Seals.runHead(run.rawValue, in: db) } catch is SealWriteError { return nil }
    }

    /// Runs `body` in a savepoint. A fault of the storage is thrown; any other is logged, and the
    /// record that was written stays and the fault comes back.
    @discardableResult
    private static func attempt(
        _ run: RunID?, in db: GRDB.Database, _ body: () throws -> some Any
    ) throws -> SealWriteError? {
        do {
            try db.inSavepoint {
                _ = try body()
                return .commit
            }
            return nil
        } catch {
            if Seals.isStorageFault(error) { throw error }
            AviaryLog.logger("storage").error(
                "late seal of \(run?.rawValue ?? "the installation log", privacy: .public) not written: \(String(describing: error), privacy: .public)"
            )
            return error as? SealWriteError
        }
    }
}

private let writtenRuns = Mutex<[ObjectIdentifier: [(run: RunID, first: Int64)]]>([:])

extension GRDB.Database {
    /// Notes that this transaction wrote the event `seq` of `run`. The first one is kept: a part
    /// that is rolled back gives its numbers to the records after it.
    func noteWritten(_ run: RunID, seq: Int) {
        guard isInsideTransaction else { return }
        let key = ObjectIdentifier(self)
        let first = writtenRuns.withLock { all -> Bool in
            let first = all[key] == nil
            if all[key]?.contains(where: { $0.run == run }) != true {
                all[key, default: []].append((run, Int64(seq)))
            }
            return first
        }
        guard first else { return }
        // A writer that does not go through `AviaryDatabase.write` leaves no note behind.
        let forget: @Sendable (GRDB.Database) -> Void = { _ in
            writtenRuns.withLock { _ = $0.removeValue(forKey: key) }
        }
        afterNextTransaction(onCommit: forget, onRollback: forget)
    }

    fileprivate func takeWrittenRuns() -> [(run: RunID, first: Int64)] {
        let key = ObjectIdentifier(self)
        return writtenRuns.withLock { all in
            guard let runs = all[key] else { return [] }
            all[key] = []
            return runs
        }
    }

    /// Takes the note of `run` back: the caller deals with its seal.
    public func noteSealed(_ run: RunID) {
        let key = ObjectIdentifier(self)
        writtenRuns.withLock { $0[key]?.removeAll { $0.run == run } }
    }
}

extension AviaryDatabase {
    /// The one write transaction of the daemon's database. Everything that may append an event
    /// comes through here.
    nonisolated func writeSealing<T: Sendable>(
        _ body: @Sendable (GRDB.Database) throws -> T
    ) async throws -> T {
        let sealer = lateSealer
        return try await pool.write { db in
            let value = try body(db)
            try sealer.sealEnded(in: db)
            return value
        }
    }

    /// Seals what was written while there were no keys. The daemon calls it when they arrive.
    public nonisolated func sealWaiting() async throws {
        let sealer = lateSealer
        try await pool.write { try sealer.sealWaiting(in: $0) }
    }
}
