import AviaryKit
import Foundation
import GRDB
import Synchronization

// The marks (record contract): the newest sealed head of the
// installation log and of each live run, kept outside the data folder. Who can write the disk can
// take seals away and rewrite records; without a mark the daemon would then sign the new history.
//
// One item for each data folder holds all of its marks, so they change together. The daemon reads
// it once, off its start path, and keeps it in memory. A seal is checked against the memory inside
// the transaction; the Keychain is only ever written after the commit, on a queue of its own. So
// nothing that holds the database waits for the Keychain, and a mark is never ahead of the log.

/// Keeps the marks of one data folder, by its device id. The Keychain's store is
/// `KeychainSealMarkStore` in AviaryCredentials.
public protocol SealMarkStore: Sendable {
    /// The stored bytes, or nil when there are none.
    func read(device: String) throws -> Data?
    /// Stores the bytes and replaces what was there.
    func write(device: String, _ data: Data) throws
}

/// Why the marks cannot be used now. The text never holds stored bytes.
public enum SealMarkError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The Keychain is locked, refused, or would have asked the person, with the status code.
    case unavailable(Int32)
    /// A newer Aviary wrote them.
    case newer(String)

    public var description: String {
        switch self {
        case .unavailable(let status):
            "the Keychain did not give or take the marks of the sealed log (status \(status))"
        case .newer(let schema): "a newer Aviary wrote the marks of the sealed log (\(schema))"
        }
    }
}

/// A store in memory, for tests.
public final class InMemorySealMarkStore: SealMarkStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    private var fault: (any Error)?
    private var count = 0

    public init() {}

    public func read(device: String) throws -> Data? {
        try lock.withLock {
            if let fault { throw fault }
            return items[device]
        }
    }

    public func write(device: String, _ data: Data) throws {
        try lock.withLock {
            if let fault { throw fault }
            items[device] = data
            count += 1
        }
    }

    /// Every call fails with `error` until it is set to nil.
    public func fail(_ error: (any Error)?) { lock.withLock { fault = error } }
    /// The stored bytes, past any fault. Setting them stands for a use of the Keychain by others.
    public subscript(device: String) -> Data? {
        get { lock.withLock { items[device] } }
        set { lock.withLock { items[device] = newValue } }
    }
    /// How many writes were made.
    public var writes: Int { lock.withLock { count } }
}

/// What the store holds for one data folder.
public struct SealMarkBook: Sendable, Equatable, Codable {
    public static let schemaPrefix = "aviary-marks/"
    public static let schemaName = "aviary-marks/v1"
    /// The most live runs that have a mark. A run above it is not sealed.
    public static let maxRuns = 512
    public static let maxBytes = 131_072

    public var schema = schemaName
    public var deviceId: String
    public var install: SealHead
    /// Where the check of the whole installation log starts. Nil: at its first entry. It is set
    /// when the log had an older fault at the time of the first mark or of a restore.
    public var from: SealHead?
    /// The live runs, by id.
    public var runs: [String: SealHead] = [:]

    enum CodingKeys: String, CodingKey {
        case schema, install, from, runs
        case deviceId = "device_id"
    }

    public init(deviceId: String, install: SealHead, from: SealHead? = nil) {
        self.deviceId = deviceId
        self.install = install
        self.from = from
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// Nil for bytes that are not the marks of `device`. Throws for those of a newer Aviary.
    static func read(_ data: Data, device: String) throws -> SealMarkBook? {
        struct Name: Decodable { let schema: String }
        guard data.count <= maxBytes else { return nil }
        if let name = try? JSONDecoder().decode(Name.self, from: data).schema,
            name != schemaName, name.hasPrefix(schemaPrefix), name.utf8.count < 32
        {
            throw SealMarkError.newer(name)
        }
        guard let book = try? JSONDecoder().decode(SealMarkBook.self, from: data),
            book.schema == schemaName, book.deviceId == device, book.runs.count <= maxRuns,
            ([book.install] + [book.from].compactMap { $0 } + book.runs.values)
                .allSatisfy({ $0.seq > 0 && $0.head.hasPrefix("sha384:") })
        else { return nil }
        return book
    }
}

/// A mark that the log does not hold. `runId` nil: the installation log.
public struct SealMarkRefusal: Sendable, Equatable {
    public let runId: String?
    /// The mark. Nil when the log says that marks were made and the Keychain has none.
    public let mark: SealHead?
    /// Where that chain ends now: the zero hash and 0 when it has no record.
    public let now: SealHead

    public init(runId: String?, mark: SealHead?, now: SealHead) {
        self.runId = runId
        self.mark = mark
        self.now = now
    }

    /// Where a person confirms it. Part of every refusal.
    public static let wayOut =
        "Nothing is sealed until a person confirms the older log in the Aviary app, under Settings, Data"

    public var reason: String {
        guard let mark else {
            return
                "the Keychain has no mark of the sealed log, and the log says that one was made. "
                + "The Keychain was reset, or the data folder came from another Mac. " + Self.wayOut
        }
        let place =
            runId.map { "run \($0), record \(mark.seq)" } ?? "installation log, entry \(mark.seq)"
        return
            "the log does not hold the newest record that was sealed (\(place)). The data folder "
            + "was restored from an older copy, or the log was changed. " + Self.wayOut
    }
}

/// The marks of the open data folder. `SealKeys.marks` carries them, so every way to seal comes
/// here.
public final class SealMarks: Sendable {
    /// The runs that the installation log names, with their heads, from one walk of it.
    struct Claims {
        /// Nil for a run whose entry has no head.
        var heads: [String: SealHead?] = [:]
    }

    private struct State {
        /// Nil: the log says that marks were made, and the store has none.
        var book: SealMarkBook?
        /// What the store holds.
        var stored: SealMarkBook?
        var fault: String?
        var writing = false
    }

    public let deviceId: String
    private let store: any SealMarkStore
    private let retry: Duration
    private let onFault: @Sendable (String) -> Void
    private let state: Mutex<State>
    /// The store is only used here once the marks are loaded, one call at a time.
    private let queue = DispatchQueue(label: "aviary.seal-marks", qos: .utility)

    private init(
        deviceId: String, book: SealMarkBook?, store: any SealMarkStore, retry: Duration,
        onFault: @escaping @Sendable (String) -> Void
    ) {
        self.deviceId = deviceId
        self.store = store
        self.retry = retry
        self.onFault = onFault
        self.state = Mutex(State(book: book, stored: book))
    }

    // MARK: Loading, and the first mark

    /// Reads the marks. Without one the log decides:
    ///
    /// - It has an entry `mark-made` or `restore-accepted`: a mark was taken away. Nothing is
    ///   sealed until a person confirms it.
    /// - It has neither: these are the first marks. The log as it stands is checked and trusted
    ///   from here on. The mark is stored first and the entry `mark-made` follows, so a stop in
    ///   between is finished at the next load and never looks like a mark that was taken away.
    ///
    /// Throws when the store cannot be used. Then there are no seals.
    public static func load(
        store: any SealMarkStore, database: AviaryDatabase, retry: Duration = .seconds(60),
        ts: EpochMicroseconds = Date().epochMicroseconds,
        onFault: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> SealMarks {
        let device = try await database.read {
            try String.fetchOne($0, sql: "SELECT deviceId FROM installation")
        }
        guard let device else { throw SealWriteError.noDevice }
        let make = {
            SealMarks(deviceId: device, book: $0, store: store, retry: retry, onFault: onFault)
        }
        if let data = try store.read(device: device) {
            // Bytes that are no marks are as good as none: a person decides.
            guard let book = try SealMarkBook.read(data, device: device) else { return make(nil) }
            try await database.write { db in
                guard try !begun(in: db), try holds(book.install, runId: nil, in: db) else {
                    return
                }
                try noteBegun(book, ts: ts, in: db)
            }
            return make(book)
        }
        let first = try await database.read { db -> SealMarkBook? in
            guard try !begun(in: db) else { return nil }
            guard let head = try Seals.installHead(in: db) else { throw SealWriteError.noHead }
            return SealMarkBook(
                deviceId: device, install: head, from: try wholeFrom(in: db))
        }
        guard let first else { return make(nil) }
        try store.write(device: device, first.encoded())
        try await database.write { db in
            guard try !begun(in: db) else { return }
            try noteBegun(first, ts: ts, in: db)
        }
        return make(first)
    }

    /// True when the log says that this folder has marks.
    static func begun(in db: GRDB.Database) throws -> Bool {
        try Bool.fetchOne(
            db,
            sql: """
                SELECT EXISTS (SELECT 1 FROM install_log
                WHERE kind IN ('mark-made', 'restore-accepted'))
                """) ?? false
    }

    private static func noteBegun(
        _ book: SealMarkBook, ts: EpochMicroseconds, in db: GRDB.Database
    ) throws {
        try InstallLog.append(
            kind: .markMade, runId: nil,
            body: .object([
                "markHead": .string(book.install.head),
                "markSeq": .number(Double(book.install.seq)),
                "whole": .bool(book.from == nil),
            ]), ts: ts, in: db)
    }

    /// Checks the installation log as it stands. Nil when all of it holds. When only an older part
    /// has a fault, the newest sealed head from which it holds. Throws when that does not hold
    /// either: such a log was never sealed on.
    private static func wholeFrom(in db: GRDB.Database) throws -> SealHead? {
        do {
            try Seals.checkHistory(runId: nil, whole: true, in: db)
            return nil
        } catch is SealWriteError {
            try Seals.checkHistory(runId: nil, whole: false, in: db)
            return try Seals.lastSealed(runId: nil, in: db)
        }
    }

    // MARK: The check before a seal

    /// The record at the mark's place still has the mark's head, by its bytes.
    static func holds(_ mark: SealHead, runId: String?, in db: GRDB.Database) throws -> Bool {
        if let runId {
            let row = try Row.fetchOne(
                db, sql: "SELECT canonical, hash FROM events WHERE runId = ? AND id = ?",
                arguments: [runId, mark.seq])
            guard let row, let bytes: Data = row["canonical"] else { return false }
            return (row["hash"] as String?) == mark.head && CanonicalEvent.hash(bytes) == mark.head
        }
        let row = try Row.fetchOne(
            db, sql: "SELECT body, hash FROM install_log WHERE id = ?", arguments: [mark.seq])
        guard let row else { return false }
        return (row["hash"] as String) == mark.head
            && InstallLog.hash(of: row["body"]) == mark.head
    }

    /// Holds the installation log (`runId` nil) or a run against the marks. Returns the mark from
    /// which the caller has to check the chain, or nil when there is none for this run yet.
    /// Throws `SealWriteError.markRefused`, or `historyChanged` when the log is broken.
    func check(runId: String?, claims: Claims? = nil, in db: GRDB.Database) throws -> SealHead? {
        guard let book = state.withLock({ $0.book }) else {
            throw SealWriteError.markRefused(
                SealMarkRefusal(runId: nil, mark: nil, now: try Self.end(nil, in: db)))
        }
        // The runs' heads stand in the installation log, so nothing counts when that fails.
        guard try Self.holds(book.install, runId: nil, in: db) else {
            throw SealWriteError.markRefused(
                SealMarkRefusal(runId: nil, mark: book.install, now: try Self.end(nil, in: db)))
        }
        guard let runId else {
            for (run, mark) in book.runs where try Self.isGone(run, in: db) {
                throw SealWriteError.markRefused(
                    SealMarkRefusal(
                        runId: run, mark: mark, now: SealHead(head: InstallLog.genesis, seq: 0)))
            }
            return book.install
        }
        let mark = book.runs[runId]
        if let mark {
            guard try Self.holds(mark, runId: runId, in: db) else {
                throw SealWriteError.markRefused(
                    SealMarkRefusal(runId: runId, mark: mark, now: try Self.end(runId, in: db)))
            }
        } else if book.runs.count >= SealMarkBook.maxRuns, try !Self.isEnded(runId, in: db) {
            throw SealWriteError.historyChanged(
                "more than \(SealMarkBook.maxRuns) live runs, so this one has no mark")
        }
        try checkClaim(runId, hasMark: mark != nil, from: book.from, claims: claims, in: db)
        return mark
    }

    /// An ended run has no mark of its own: its `run-head` entry holds its head, and the mark of
    /// the installation log holds that entry. For that the log must hold from the entry on. A run
    /// with neither is new here, or its entry was taken out: then all of the log must hold.
    private func checkClaim(
        _ runId: String, hasMark: Bool, from: SealHead?, claims: Claims?, in db: GRDB.Database
    ) throws {
        let claim: SealHead?
        // A run named before `from` is not in the walk: its own check below refuses it.
        if let claims, from == nil || claims.heads[runId] != nil {
            claim = claims.heads[runId] ?? nil
        } else {
            let entry = try Row.fetchOne(
                db,
                sql: """
                    SELECT id, body FROM install_log WHERE kind = 'run-head' AND run_id = ?
                    ORDER BY id LIMIT 1
                    """, arguments: [runId])
            if let entry {
                let body: Data = entry["body"]
                let start = SealHead(head: InstallLog.hash(of: body), seq: entry["id"])
                if let fault = try InstallLog.verify(in: db, after: start) {
                    throw SealWriteError.historyChanged("installation log: \(fault)")
                }
                claim = Self.claim(body)
            } else {
                if !hasMark, let fault = try InstallLog.verify(in: db, after: from) {
                    throw SealWriteError.historyChanged("installation log: \(fault)")
                }
                claim = nil
            }
        }
        if let claim, try !Self.holds(claim, runId: runId, in: db) {
            throw SealWriteError.historyChanged(
                "record \(claim.seq) is not the one that the installation log names as its last")
        }
    }

    /// One walk of the installation log for a seal over every run (`Seals.resealAll`).
    func claims(in db: GRDB.Database) throws -> Claims {
        let from = state.withLock { $0.book?.from }
        if let fault = try InstallLog.verify(in: db, after: from) {
            throw SealWriteError.historyChanged("installation log: \(fault)")
        }
        var claims = Claims()
        let rows = try Row.fetchCursor(
            db,
            sql:
                "SELECT run_id, body FROM install_log WHERE kind = 'run-head' AND id > ? ORDER BY id",
            arguments: [from?.seq ?? 0])
        while let row = try rows.next() {
            guard let run: String = row["run_id"], claims.heads[run] == nil else { continue }
            claims.heads[run] = .some(Self.claim(row["body"]))
        }
        return claims
    }

    private static func claim(_ body: Data) -> SealHead? {
        guard case .object(let members)? = try? CanonicalJSON.parseStrict(body),
            case .string(let head)? = members["chainHead"],
            case .number(let seq)? = members["headSeq"], let seq = Int64(exactly: seq)
        else { return nil }
        return SealHead(head: head, seq: seq)
    }

    private static func isGone(_ run: String, in db: GRDB.Database) throws -> Bool {
        try Bool.fetchOne(
            db,
            sql: """
                SELECT NOT EXISTS (SELECT 1 FROM runs WHERE id = ?)
                AND NOT EXISTS (SELECT 1 FROM install_log WHERE kind = 'tombstone' AND run_id = ?)
                """, arguments: [run, run]) ?? true
    }

    private static func isEnded(_ run: String, in db: GRDB.Database) throws -> Bool {
        let state = try String.fetchOne(
            db, sql: "SELECT state FROM runs WHERE id = ?", arguments: [run])
        return state.flatMap(RunState.init(rawValue:))?.isEnded ?? false
    }

    /// Where a chain ends now, by its rows.
    private static func end(_ runId: String?, in db: GRDB.Database) throws -> SealHead {
        let row =
            if let runId {
                try Row.fetchOne(
                    db,
                    sql: """
                        SELECT id, hash FROM events WHERE runId = ? AND hash IS NOT NULL
                        ORDER BY id DESC LIMIT 1
                        """, arguments: [runId])
            } else {
                try Row.fetchOne(
                    db, sql: "SELECT id, hash FROM install_log ORDER BY id DESC LIMIT 1")
            }
        guard let row else { return SealHead(head: InstallLog.genesis, seq: 0) }
        return SealHead(head: row["hash"], seq: row["id"])
    }

    // MARK: After a seal

    /// Moves the mark to `seal` once its transaction is committed. An ended run gets none, and a
    /// seal of the installation log lets go of the runs that no longer need theirs.
    func sealed(_ seal: StoredSeal, in db: GRDB.Database) throws {
        let head = SealHead(head: seal.head, seq: seal.seq)
        var done: [String] = []
        if let run = seal.runId {
            guard try !Self.isEnded(run, in: db) else { return }
        } else {
            for (run, mark) in state.withLock({ $0.book?.runs ?? [:] }) {
                if try Self.isDone(run, mark, in: db) { done.append(run) }
            }
        }
        db.afterNextTransaction { [done] db in
            // A savepoint may have taken the seal back inside a transaction that was committed.
            let kept = try? Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM seals WHERE id = ? AND head = ?)",
                arguments: [seal.id, seal.head])
            guard kept == true else { return }
            self.state.withLock { state in
                guard state.book != nil else { return }
                if let run = seal.runId {
                    state.book?.runs[run] = head
                } else {
                    state.book?.install = head
                    for run in done { state.book?.runs[run] = nil }
                }
            }
            self.schedule()
        }
    }

    /// The run is over and the installation log answers for it: with its `run-head`, or with its
    /// tombstone when it is deleted.
    private static func isDone(_ run: String, _ mark: SealHead, in db: GRDB.Database) throws -> Bool
    {
        guard
            try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM runs WHERE id = ?)", arguments: [run])
                == true
        else { return try !isGone(run, in: db) }
        guard try isEnded(run, in: db), try holds(mark, runId: run, in: db),
            let body = try Data.fetchOne(
                db, sql: "SELECT body FROM install_log WHERE kind = 'run-head' AND run_id = ?",
                arguments: [run]),
            let claim = claim(body)
        else { return false }
        return try claim.seq >= mark.seq && holds(claim, runId: run, in: db)
    }

    /// Writes the newest marks on the queue. While the store refuses, the marks in memory still
    /// hold every seal, and the write is tried again.
    private func schedule() {
        let start = state.withLock { state -> Bool in
            defer { state.writing = true }
            return !state.writing
        }
        if start { queue.async { self.drain() } }
    }

    private func drain() {
        while true {
            let next = state.withLock { state -> SealMarkBook? in
                guard let book = state.book, book != state.stored else {
                    state.writing = false
                    return nil
                }
                return book
            }
            guard let next else { return }
            do {
                try store.write(device: deviceId, next.encoded())
                state.withLock {
                    $0.stored = next
                    $0.fault = nil
                }
            } catch {
                let reason = "the mark of the newest seal could not be stored: \(error)"
                let isNew = state.withLock { state -> Bool in
                    defer { state.fault = reason }
                    return state.fault == nil
                }
                if isNew { onFault(reason) }
                let (seconds, rest) = retry.components
                let delay = Double(seconds) + Double(rest) / 1e18
                queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.drain() }
                return
            }
        }
    }

    /// Why the newest marks are not in the store, or nil.
    public var storeFault: String? { state.withLock { $0.fault } }

    /// The marks in memory. Nil when the store had none and should have.
    public var book: SealMarkBook? { state.withLock { $0.book } }

    /// Returns when every write that was asked for before was made or has failed.
    public func settle() async {
        await withCheckedContinuation { done in queue.async { done.resume() } }
    }

    // MARK: The way out after a restore

    /// The marks that the log does not hold now.
    public func refusals(in db: GRDB.Database) throws -> [SealMarkRefusal] {
        guard let book = state.withLock({ $0.book }) else {
            return [SealMarkRefusal(runId: nil, mark: nil, now: try Self.end(nil, in: db))]
        }
        var found: [SealMarkRefusal] = []
        if try !Self.holds(book.install, runId: nil, in: db) {
            found.append(
                SealMarkRefusal(runId: nil, mark: book.install, now: try Self.end(nil, in: db)))
        }
        for (run, mark) in book.runs.sorted(by: { $0.key < $1.key }) {
            if try Self.holds(mark, runId: run, in: db) { continue }
            let hasRow =
                try Bool.fetchOne(
                    db, sql: "SELECT EXISTS (SELECT 1 FROM runs WHERE id = ?)", arguments: [run])
                ?? false
            if try !hasRow && !Self.isGone(run, in: db) { continue }
            found.append(SealMarkRefusal(runId: run, mark: mark, now: try Self.end(run, in: db)))
        }
        return found
    }

    /// A person accepted the older state that `shown` names. Appends one `restore-accepted` for
    /// each mark that does not fit, seals the installation log, and replaces the marks only when
    /// that is committed and stored. After a stop or a refusal of the Keychain on the way the old
    /// marks still stand, and the person is asked again. The caller has checked that it was a
    /// person.
    public func accept(
        _ shown: [SealMarkRefusal], keys: SealKeys, ts: EpochMicroseconds, database: AviaryDatabase
    ) async throws {
        var plain = keys
        plain.marks = nil
        let (seal, from, accepted) = try await database.write { [plain] db in
            let present = try self.refusals(in: db)
            guard !present.isEmpty else { throw SealMarkAcceptError.nothingToAccept }
            // What the person saw: the same marks, and a log that still holds the ends shown.
            guard present.map(\.runId) == shown.map(\.runId),
                present.map(\.mark) == shown.map(\.mark),
                try shown.allSatisfy({ item in
                    if item.now.seq > 0 {
                        return try Self.holds(item.now, runId: item.runId, in: db)
                    }
                    return try Self.end(item.runId, in: db).seq == 0
                })
            else { throw SealMarkAcceptError.changedSinceShown }
            let from = try Self.wholeFrom(in: db)
            for item in present {
                var body: [String: JSONValue] = [
                    "newHead": .string(item.now.head), "newSeq": .number(Double(item.now.seq)),
                ]
                if let mark = item.mark {
                    body["markHead"] = .string(mark.head)
                    body["markSeq"] = .number(Double(mark.seq))
                }
                try InstallLog.append(
                    kind: .restoreAccepted, runId: item.runId, body: .object(body), ts: ts, in: db)
            }
            guard let seal = try Seals.sealInstall(keys: plain, ts: ts, in: db) else {
                throw SealWriteError.noHead
            }
            return (seal, from, present)
        }
        let head = SealHead(head: seal.head, seq: seal.seq)
        let edit: @Sendable (SealMarkBook?) -> SealMarkBook = { [deviceId] old in
            var book = old ?? SealMarkBook(deviceId: deviceId, install: head)
            if accepted.contains(where: { $0.runId == nil }) || book.install.seq < head.seq {
                book.install = head
            }
            book.from = from
            for item in accepted { if let run = item.runId { book.runs[run] = nil } }
            return book
        }
        try await withCheckedThrowingContinuation {
            (done: CheckedContinuation<Void, any Error>) in
            queue.async {
                do {
                    let next = edit(self.state.withLock { $0.book })
                    try self.store.write(device: self.deviceId, next.encoded())
                    self.state.withLock {
                        $0.book = edit($0.book)
                        $0.stored = next
                        $0.fault = nil
                    }
                    self.schedule()
                    done.resume()
                } catch { done.resume(throwing: error) }
            }
        }
    }
}

/// Why an accepted restore was not written.
public enum SealMarkAcceptError: Error, Equatable, Sendable {
    /// Every mark fits.
    case nothingToAccept
    /// The log or the marks are not the ones the person was shown.
    case changedSinceShown
}
